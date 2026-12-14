import Foundation
import Combine
import AppKit

struct EnvironmentChanged: Error {}

protocol SessionBackend {
    func authorization(_ p: SessionPlan, binaries: URL) -> Process
    func rules(_ plan: SessionPlan) -> any RuleRuntime
    func healthy(_ plan: SessionPlan, network: NetworkSnapshot, interface: String?, dns: String?) async throws -> Bool
    func prepare(_ packages: [ChannelPackage], for next: RecoveryTarget, previous: SessionPlan?, base: URL, binaries: URL) async throws -> (SessionPlan, String, String)
}

struct MacSessionBackend: SessionBackend {
    func authorization(_ p: SessionPlan, binaries: URL) -> Process {
        let command = RuntimeIO.shellQuote(binaries.appendingPathComponent("underpass-helper").path) + " --session " + RuntimeIO.shellQuote(p.directory.path)
        let script = "with timeout of 2147483647 seconds\ndo shell script " + RuntimeIO.appleScriptString(command) + " with administrator privileges with prompt " + RuntimeIO.appleScriptString("暗渡需要为本次会话创建临时 TUN 并管理系统代理。关闭全部后结束授权助手。") + "\nend timeout"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        return process
    }
    func rules(_ plan: SessionPlan) -> any RuleRuntime { EngineClient(plan: plan) }
    func healthy(_ plan: SessionPlan, network: NetworkSnapshot, interface: String?, dns: String?) async throws -> Bool {
        try await Task.detached {
            try network.checkTunnel(allowing: interface)
            return dns == (network.dns ?? RuntimeIO.detectDNS()) && RuntimeIO.portOpen(plan.relayPort) && RuntimeIO.portOpen(plan.mixedPort)
        }.value
    }
    func prepare(_ packages: [ChannelPackage], for next: RecoveryTarget, previous: SessionPlan?, base: URL, binaries: URL) async throws -> (SessionPlan, String, String) {
        try await Task.detached(priority: .userInitiated) {
            guard NetworkSnapshot.current() == next.network else { throw EnvironmentChanged() }
            try next.network.checkTunnel()
            let fallback = try EngineConfiguration.fallback(v2Port: next.node.port)
            let dns = next.network.dns ?? RuntimeIO.detectDNS()
            var ports = Set<Int>()
            if let previous { ports = [previous.relayPort, previous.mixedPort, previous.apiPort] }
            while ports.count < 3 { ports.insert(try RuntimeIO.availablePort()) }
            let v = ports.sorted()
            let p = try EngineConfiguration.makePlan(base: base, relayPort: v[0], mixedPort: v[1], apiPort: v[2], dns: dns, packages: packages, fallback: fallback, reusing: previous)
            do {
                guard p.fingerprint == next.node.hash else { throw EnvironmentChanged() }
                try EngineConfiguration.validate(p, binaries: binaries)
            } catch {
                if previous == nil { try? RuntimeIO.fm.removeItem(at: p.directory) }
                else { for name in ["xray.json", "sing-box.json"] { try? RuntimeIO.fm.removeItem(at: p.directory.appendingPathComponent(name)) } }
                throw error
            }
            return (p, fallback, dns)
        }.value
    }
}

@MainActor final class SessionController: ObservableObject {
    @Published private(set) var active: [ChannelPackage] = []
    @Published private(set) var busy = false
    @Published private(set) var failure: String?
    @Published private(set) var connections: [EngineConnection] = []
    @Published private(set) var plan: SessionPlan?
    private(set) var target: RecoveryTarget?
    private var authorization: Process?
    private var revision: RuleRevision?
    private var command: HelperCommand?
    private var gate = SessionGate()
    private var timer: Timer?
    private var awake = true
    private(set) var stopping = false
    private(set) var cleanupUnconfirmed = false
    var binaries: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers") }
    var sessionsBase: URL { ChannelStore.defaultDirectory.appendingPathComponent("Sessions") }
    var hasSession: Bool { authorization != nil }
    private let backend: any SessionBackend
    init(monitor: Bool = true, backend: any SessionBackend = MacSessionBackend()) {
        self.backend = backend
        if monitor {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.heartbeat() } }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }
    func setAwake(_ value: Bool) {
        awake = value
        heartbeat()
    }
    private func heartbeat() {
        guard hasSession, !cleanupUnconfirmed, let plan, gate.accepts(plan.id) else { return }
        try? RuntimeIO.write(Heartbeat(time: AwakeClock.now, awake: awake), to: plan.directory.appendingPathComponent("heartbeat"))
    }
    private func status(_ p: SessionPlan) -> HelperStatus? {
        guard let value = RuntimeIO.read(HelperStatus.self, from: p.directory.appendingPathComponent("status.json")),
              value.sessionID == p.id else { return nil }
        return value
    }
    private func eraseCredentials(_ p: SessionPlan) {
        for name in ["xray.json", "sing-box.json"] { try? RuntimeIO.fm.removeItem(at: p.directory.appendingPathComponent(name)) }
    }
    private func clearActive() {
        if !active.isEmpty { active = [] }
        if !connections.isEmpty { connections = [] }
        revision = nil; target = nil
    }
    private func send(_ request: HelperCommand, to p: SessionPlan) throws {
        try RuntimeIO.write(request, to: p.directory.appendingPathComponent("command.json"))
        command = request
    }
    func park() throws {
        clearActive()
        guard let p = plan, hasSession, !stopping, command?.park != true else { return }
        try send(HelperCommand(), to: p)
    }
    func requestStop() {
        clearActive()
        guard let p = plan, hasSession, !stopping else { return }
        stopping = true
        do { try RuntimeIO.secureWrite(Data(), to: p.directory.appendingPathComponent("stop")) }
        catch { failure = "未能发送停止请求，请检查会话目录。"; cleanupUnconfirmed = true; try? RuntimeIO.fm.removeItem(at: p.directory.appendingPathComponent("heartbeat")) }
    }
    func stop() async throws {
        requestStop()
        for _ in 0..<180 {
            if !hasSession {
                if cleanupUnconfirmed { throw UnderpassError.message(failure ?? "原代理恢复未确认。") }
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        failure = "尚未确认助手退出。若授权窗口仍在等待，请取消授权。"
        throw UnderpassError.message(failure!)
    }
    func resetFailure(afterRepair: Bool = false) {
        if afterRepair { cleanupUnconfirmed = false }
        if !cleanupUnconfirmed { failure = nil }
    }
    private func authorize(_ p: SessionPlan) throws {
        let process = backend.authorization(p, binaries: binaries), pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        process.terminationHandler = { [weak self] proc in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let canceled = String(decoding: data, as: UTF8.self).contains("-128")
            Task { @MainActor in
                guard let self, self.authorization === proc, self.gate.accepts(p.id) else { return }
                let result = self.status(p)
                self.authorization = nil; self.gate.end(p.id); self.clearActive()
                self.eraseCredentials(p)
                if canceled {
                    self.failure = self.stopping ? nil : "已取消管理员授权。准备好后可手动重试。"
                } else if result?.state != "stopped" {
                    self.cleanupUnconfirmed = result?.clean != true && (result != nil || (try? Data(contentsOf: p.directory.appendingPathComponent("original-proxy.json")).isEmpty) != true)
                    self.failure = result?.state == "error" ? result?.message : "助手意外退出，请检查代理设置或使用“恢复残留设置”。"
                } else if !self.stopping { self.failure = "助手已退出，原代理已恢复。请检查后重试。" }
                else if !self.cleanupUnconfirmed { self.failure = nil }
                self.stopping = false
            }
        }
        gate.begin(p.id); authorization = process; stopping = false; heartbeat()
        do { try process.run() }
        catch { gate.end(p.id); authorization = nil; eraseCredentials(p); throw error }
    }
    private func waitFor(_ cmd: HelperCommand, _ p: SessionPlan, valid: () -> Bool) async throws {
        for _ in 0..<3000 {
            if let failure { throw UnderpassError.message(failure) }
            guard valid(), awake, !stopping, gate.accepts(p.id), command?.generation == cmd.generation else { throw EnvironmentChanged() }
            if let state = status(p) {
                if state.state == "error" { throw UnderpassError.message(state.message) }
                if state.confirms(cmd, session: p.id) { return }
                if state.generation == cmd.generation && state.state == "parked" { throw EnvironmentChanged() }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw UnderpassError.message("授权或助手响应超时，请检查后重试。")
    }
    func isReady(_ expected: RecoveryTarget) -> Bool {
        guard let plan, let command, !command.park, gate.accepts(plan.id), !stopping, target == expected,
              let status = status(plan) else { return false }
        return status.confirms(command, session: plan.id)
    }
    func refreshConnections() async -> Bool {
        guard let plan, let target, let cmd = command, !busy, isReady(target) else { return false }
        let result = try? await EngineClient(plan: plan).connections()
        guard command?.generation == cmd.generation, !busy, isReady(target) else { return false }
        if let result { connections = result }
        return result != nil
    }
    func apply(_ packages: [ChannelPackage], target next: RecoveryTarget, valid: () -> Bool) async throws {
        guard !busy, !stopping, !packages.isEmpty, awake, valid() else { throw EnvironmentChanged() }
        if let failure { throw UnderpassError.message(failure) }
        busy = true; defer { busy = false }
        if isReady(next), let plan, let old = revision, let cmd = command {
            let client = backend.rules(plan)
            let refreshed = packages == active ? old : try RuleRevision.make(packages)
            if packages == active {
                let interface = status(plan)?.interface
                guard try await backend.healthy(plan, network: next.network, interface: interface, dns: cmd.dns), valid() else {
                    try park(); throw EnvironmentChanged()
                }
                try await client.confirm(old.token)
            } else {
                let changed = active.filter { !packages.contains($0) } + packages.filter { !active.contains($0) }
                try await RuleTransaction.apply(refreshed, replacing: old, directory: plan.directory, runtime: client, affected: changed)
            }
            guard valid(), command?.generation == cmd.generation, isReady(next) else { throw EnvironmentChanged() }
            revision = refreshed; active = packages
            return
        }
        let previous = hasSession ? plan : nil
        if let previous {
            try park()
            guard let cmd = command, cmd.park else { throw EnvironmentChanged() }
            try await waitFor(cmd, previous, valid: valid)
        }
        guard valid(), awake, !stopping else { throw EnvironmentChanged() }
        let (prepared, fallback, dns) = try await backend.prepare(packages, for: next, previous: previous, base: sessionsBase, binaries: binaries)
        guard valid(), awake, !stopping, failure == nil, previous == nil || gate.accepts(prepared.id) else {
            eraseCredentials(prepared); throw EnvironmentChanged()
        }
        plan = prepared
        let cmd = HelperCommand(target: next, fallback: fallback, dns: dns)
        do {
            try send(cmd, to: prepared)
            if previous == nil { try authorize(prepared) }
            try await waitFor(cmd, prepared, valid: valid)
            let client = backend.rules(prepared)
            try await client.confirm(prepared.initialRevision)
            try await client.settle(affected: packages, flushSystemDNS: true)
            guard valid(), !stopping, gate.accepts(prepared.id), command?.generation == cmd.generation,
                  status(prepared)?.confirms(cmd, session: prepared.id) == true else { throw EnvironmentChanged() }
            revision = RuleRevision(token: prepared.initialRevision, route: try Data(contentsOf: prepared.directory.appendingPathComponent("active-route.json")), dns: try Data(contentsOf: prepared.directory.appendingPathComponent("active-dns.json")))
            active = packages; target = next
            eraseCredentials(prepared)
        } catch {
            if !hasSession { eraseCredentials(prepared) }
            throw error
        }
    }
}
