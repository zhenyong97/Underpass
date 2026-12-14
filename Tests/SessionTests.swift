import Foundation

private final class SimulatedBackend: SessionBackend {
    let root: URL, source: URL, script: URL
    let fake = FakeRuntime()
    var launches = 0, preparations = 0, healthChecks = 0
    var mode = "normal"
    init(root: URL, source: URL, project: URL) {
        self.root = root; self.source = source
        script = project.appendingPathComponent("Tests/SimulatedHelper.py")
    }
    func authorization(_ p: SessionPlan, binaries: URL) -> Process {
        launches += 1
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path, p.directory.path, mode]
        return process
    }
    func rules(_ plan: SessionPlan) -> any RuleRuntime { fake }
    func healthy(_ plan: SessionPlan, network: NetworkSnapshot, interface: String?, dns: String?) async throws -> Bool {
        healthChecks += 1
        return true
    }
    func prepare(_ packages: [ChannelPackage], for next: RecoveryTarget, previous: SessionPlan?, base: URL, binaries: URL) async throws -> (SessionPlan, String, String) {
        if let previous {
            guard let status = RuntimeIO.read(HelperStatus.self, from: previous.directory.appendingPathComponent("status.json")),
                  status.state == "parked", status.clean else { throw UnderpassError.message("mock old lease is still dirty") }
        }
        preparations += 1
        let dns = next.network.dns!
        let plan = try EngineConfiguration.makePlan(source: source, base: root, relayPort: 33001, mixedPort: 33002, apiPort: 33003, dns: dns, packages: packages, fallback: "direct", reusing: previous)
        return (plan, "direct", dns)
    }
}

extension CoreTests {
    @MainActor static func sessionTests(packages: [ChannelPackage], source: URL, root: URL, project: URL) async throws {
        let start = checks
        let node = NodeSnapshot(hash: "test", port: 10808, name: "VLESS")
        let wifi = RecoveryTarget(network: NetworkSnapshot(service: "wifi", fingerprint: "a", dns: "192.0.2.1", interface: "en0"), node: node)
        let cable = RecoveryTarget(network: NetworkSnapshot(service: "cable", fingerprint: "b", dns: "192.0.2.2", interface: "en1"), node: node)
        let backend = SimulatedBackend(root: root, source: source, project: project)
        let session = SessionController(monitor: false, backend: backend)
        try await session.apply(packages, target: wifi) { true }
        let initial = session.plan!
        try expect(session.active == packages && session.isReady(wifi) && backend.fake.confirmations == [initial.initialRevision], "first activation confirmed")
        try expect(!RuntimeIO.fm.fileExists(atPath: initial.directory.appendingPathComponent("xray.json").path), "temporary credentials removed after startup")
        session.setAwake(false)
        do { try await session.apply(packages, target: wifi) { true } } catch is EnvironmentChanged {}
        try expect(backend.healthChecks == 0 && backend.fake.confirmations.count == 1, "no core work in dark wake")
        session.setAwake(true)
        try await session.apply(packages, target: wifi) { true }
        try expect(backend.healthChecks == 1 && backend.preparations == 1 && backend.fake.confirmations.count == 2, "healthy wake reuses and reconfirms rules")
        try await session.apply([packages[0]], target: wifi) { true }
        try expect(session.active == [packages[0]] && backend.preparations == 1, "live selection hot reload")
        try session.park()
        try expect(session.active.isEmpty && session.hasSession, "parking drops live state while retaining authorization")
        try await session.apply([packages[1]], target: cable) { true }
        try expect(backend.preparations == 2 && backend.launches == 1 && session.plan?.id == initial.id, "roaming uses same assistant after park acknowledgement")
        try expect(session.active == [packages[1]] && session.isReady(cable) && !session.isReady(wifi), "only latest selection and network active")
        try await session.stop()
        try expect(session.active.isEmpty && !session.hasSession && session.failure == nil, "stop waits for wrapper exit")

        backend.mode = "late"
        let late = Task { try await session.apply(packages, target: wifi) { true } }
        func started() -> Bool {
            guard let plan = session.plan else { return false }
            return RuntimeIO.fm.fileExists(atPath: plan.directory.appendingPathComponent("started").path)
        }
        for _ in 0..<200 where !started() { try await Task.sleep(nanoseconds: 10_000_000) }
        try expect(session.hasSession && started(), "simulated startup is pending")
        session.requestStop()
        do { try await late.value } catch is EnvironmentChanged {}
        try await session.stop()
        try expect(!session.hasSession && session.active.isEmpty && !session.isReady(wifi), "late ready cannot reverse explicit stop")

        backend.mode = "cancel"
        do { try await session.apply(packages, target: wifi) { true } } catch {}
        let attempts = backend.launches
        do { try await session.apply(packages, target: wifi) { true } } catch {}
        try expect(backend.launches == attempts && session.failure?.contains("已取消") == true && session.active.isEmpty, "authorization refusal cannot retrigger automatically")
        session.resetFailure()
        backend.mode = "normal"
        try await session.apply(packages, target: wifi) { true }
        let before = backend.preparations
        try RuntimeIO.secureWrite(Data(), to: session.plan!.directory.appendingPathComponent("fail-cleanup"))
        do { try await session.apply(packages, target: cable) { true } } catch {}
        for _ in 0..<100 where session.hasSession { try await Task.sleep(nanoseconds: 10_000_000) }
        session.resetFailure()
        try expect(session.cleanupUnconfirmed && session.failure != nil && backend.preparations == before && session.active.isEmpty, "failed cleanup blocks even manual retry until repaired")
        print("PASS: \(checks - start) SessionController checks with an unprivileged simulated assistant")
    }
}
