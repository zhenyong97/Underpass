import Foundation

extension CoreTests {
    static func recoveryTests(catalog: ChannelCatalog, source: URL, root: URL, binaries: URL) throws {
        let start = checks
        let defaults = RecoveryPreferences()
        let wifi = NetworkSnapshot(service: "wi-fi", fingerprint: "A", dns: "192.0.2.1", interface: "en0")
        let hotspot = NetworkSnapshot(service: "wi-fi", fingerprint: "B", dns: "192.0.2.2", interface: "en0")
        let cable = NetworkSnapshot(service: "ethernet", fingerprint: "C", dns: "192.0.2.3", interface: "en4")
        let node = NodeSnapshot(hash: "first", port: 10808, name: "VLESS")
        let other = NodeSnapshot(hash: "second", port: 10809, name: "VMESS")
        let qq = catalog.channels[0].id, bili = catalog.channels[1].id
        var policy = RecoveryPolicy()
        try expect(defaults.wake && defaults.network && defaults.node && defaults.reminders, "opt-out defaults")
        try expect(catalog.channels[0].enabledPreference && policy.desiredIDs.isEmpty, "cold launch ignores legacy enabledPreference")
        try expect(policy.evaluate(node: .absent, now: 0, preferences: defaults) == .none, "no reminder without intent")
        policy.select([qq, bili])
        try expect(policy.phase == .network && !policy.shouldProbe(now: 10), "offline selection waits quietly")
        policy.observeNetwork(wifi, now: 10, preferences: defaults)
        policy.observeNetwork(hotspot, now: 11, preferences: defaults)
        policy.observeNetwork(cable, now: 12, preferences: defaults)
        policy.observeNetwork(cable, now: 13, preferences: defaults)
        try expect(!policy.shouldProbe(now: 14.99) && policy.shouldProbe(now: 15), "3 seconds after last change, duplicate samples ignored")
        try expect(policy.evaluate(node: .ready(node), now: 15, preferences: defaults) == .reconcile(.init(network: cable, node: node)), "only latest service and DNS")
        let first = policy.generation
        policy.confirmed(first)
        try expect(policy.phase == .confirmed, "explicit confirmation required")
        let running = policy
        var gate = WakeGate()
        gate.screensOff = true
        try expect(!gate.canWork(displayOn: true), "screens asleep blocks work")
        gate.asleep = true; gate.screensOff = false
        try expect(!gate.canWork(displayOn: true), "display event alone cannot lift system sleep")
        gate.asleep = false
        try expect(!gate.canWork(displayOn: false) && gate.canWork(displayOn: true), "dark wake vs interactive display")
        policy.sleep()
        policy.observeNetwork(wifi, now: 16, preferences: defaults)
        try expect(!policy.accepts(first) && policy.evaluate(node: .absent, now: 90, preferences: defaults) == .none, "network first, silent during sleep")
        policy.wake(now: 100, preferences: defaults)
        try expect(!policy.shouldProbe(now: 102.9) && policy.shouldProbe(now: 103), "wake after network restarts debounce")
        try expect(policy.evaluate(node: .absent, now: 103, preferences: defaults) == .remind(.launch), "missing app reminder")
        try expect(policy.evaluate(node: .absent, now: 104, preferences: defaults) == .park && policy.nextProbe == 106, "one reminder and backoff")
        var lateLaunch = policy
        try expect(lateLaunch.evaluate(node: .launching, now: 400, preferences: defaults) == .park && lateLaunch.reminder == nil && lateLaunch.nextProbe == 401, "time before launch is excluded from startup grace period")
        policy.probeSoon()
        try expect(policy.evaluate(node: .launching, now: 104, preferences: defaults) == .park && policy.reminder == nil, "startup is not absence")
        policy.probeSoon()
        try expect(policy.evaluate(node: .configuration, now: 105, preferences: defaults) == .park, "incomplete configuration waits")
        policy.probeSoon()
        try expect(policy.evaluate(node: .port, now: 106, preferences: defaults) == .park, "port warmup waits")
        try expect(policy.evaluate(node: .port, now: 135, preferences: defaults) == .remind(.unavailable), "prolonged fault reminder")
        try expect(policy.evaluate(node: .port, now: 150, preferences: defaults) == .park && policy.nextProbe == 165, "long wait capped and silent")
        policy.select([bili])
        try expect(policy.desiredIDs == [bili], "cancel or delete one while waiting")
        try expect(policy.evaluate(node: .ready(node), now: 151, preferences: defaults) == .reconcile(.init(network: wifi, node: node)), "launch resumes remaining IDs automatically")
        let new = policy.generation
        policy.confirmed(first)
        try expect(policy.phase == .restoring, "late pre-sleep callback rejected")
        policy.select([]); policy.confirmed(new)
        try expect(policy.phase == .idle && policy.desiredIDs.isEmpty && !policy.accepts(new), "close all or quit fences all callbacks")

        policy = running
        policy.sleep(); policy.wake(now: 20, preferences: defaults)
        policy.observeNetwork(nil, now: 21, preferences: defaults)
        try expect(!policy.shouldProbe(now: 80) && policy.desiredIDs == [qq, bili], "wake first, sustained offline preserves both")
        policy.observeNetwork(wifi, now: 81, preferences: defaults)
        try expect(!policy.shouldProbe(now: 83) && policy.shouldProbe(now: 84), "late reconnect debounced")
        try expect(policy.evaluate(node: .ready(other), now: 84, preferences: defaults) == .reconcile(.init(network: wifi, node: other)), "follows node change")
        let oldGeneration = policy.generation
        policy.select([qq])
        policy.confirmed(oldGeneration)
        try expect(policy.phase == .restoring && policy.desiredIDs == [qq], "selection edit during recovery invalidates late confirmation")
        policy.pause("cancelled")
        policy.observeNetwork(cable, now: 90, preferences: defaults)
        try expect(!policy.shouldProbe(now: 999) && policy.failure == "cancelled", "authorization cancellation latched across roaming")
        policy.retry()
        try expect(policy.shouldProbe(now: 999) && policy.failure == nil, "manual retry")
        try expect(policy.evaluate(node: .tunnel, now: 999, preferences: defaults) == .park && policy.phase == .paused, "TUN conflicts pause")
        var optOut = defaults
        optOut.network = false; policy = running; policy.observeNetwork(wifi, now: 16, preferences: optOut)
        try expect(policy.phase == .paused, "network opt-out")
        optOut.wake = false; policy = running; policy.sleep(); policy.wake(now: 16, preferences: optOut)
        try expect(policy.phase == .paused, "wake opt-out")
        optOut.node = false; policy = running
        try expect(policy.evaluate(node: .ready(other), now: 16, preferences: optOut) == .park && policy.phase == .paused, "node opt-out")
        optOut = defaults; optOut.reminders = false; policy = running
        try expect(policy.evaluate(node: .absent, now: 16, preferences: optOut) == .park && policy.reminder == nil && policy.phase == .node, "silent missing app still waits")
        let sleep = Heartbeat(time: 10, awake: false), active = Heartbeat(time: 10, awake: true)
        try expect(sleep.valid(at: 700, parentAlive: true) && !sleep.valid(at: 700, parentAlive: false), "sleep does not disable parent death cleanup")
        try expect(active.valid(at: 11, parentAlive: true) && !active.valid(at: 23, parentAlive: true), "active watchdog uses uptime")
        let session = UUID(), park = HelperCommand(), resume = HelperCommand(target: .init(network: cable, node: node), fallback: "direct", dns: cable.dns)
        let clean = HelperStatus(sessionID: session, generation: park.generation, state: "parked", message: "", clean: true)
        let dirty = HelperStatus(sessionID: session, generation: park.generation, state: "parked", message: "", clean: false)
        try expect(clean.confirms(park, session: session) && !dirty.confirms(park, session: session), "cleanup barrier before reuse")
        try expect(!clean.confirms(park, session: UUID()) && !clean.confirms(resume, session: session), "stale acknowledgements rejected")
        let cmdURL = root.appendingPathComponent("command.json")
        try RuntimeIO.write(resume, to: cmdURL)
        let cmd = RuntimeIO.read(HelperCommand.self, from: cmdURL)
        try expect(cmd?.generation == resume.generation && cmd?.network == cable.fingerprint && cmd?.nodePort == node.port, "typed command roundtrip")
        let original: [String: Any] = ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 10808, "ExceptionsList": ["corp"]]
        var modified = ProxyRestoration.applied(original: original, port: 38888)
        try expect(ProxyRestoration.intact(current: modified, original: original, port: 38888) && modified["ProxyAutoConfigEnable"] == nil, "only enabled protocols are touched")
        modified["HTTPEnable"] = 0; modified["ProxyAutoConfigEnable"] = 1
        modified["SOCKSProxy"] = "127.0.0.1"; modified["SOCKSPort"] = 38888
        let preserved = ProxyRestoration.restored(current: modified, original: original, port: 38888)!
        try expect(!ProxyRestoration.intact(current: modified, original: original, port: 38888) && preserved["HTTPEnable"] as? Int == 0, "later disable preserved")
        try expect(preserved["ProxyAutoConfigEnable"] as? Int == 1 && preserved["SOCKSPort"] as? Int == 38888, "PAC and unowned same-port field preserved")
        try expect(ProxyRestoration.restored(current: preserved, original: original, port: 38888) == nil, "cleanup idempotent")
        let initial = try EngineConfiguration.makePlan(source: source, base: root, relayPort: 31301, mixedPort: 31302, apiPort: 31303, dns: "192.0.2.1", packages: [catalog.channels[0].local])
        try rejects("rebuild must keep authorized listening ports") {
            _ = try EngineConfiguration.makePlan(source: source, base: root, relayPort: 31304, mixedPort: 31302, apiPort: 31303, dns: "192.0.2.2", packages: [catalog.channels[0].local], reusing: initial)
        }
        let saved = initial.directory.appendingPathComponent("original-proxy.json")
        try RuntimeIO.secureWrite(Data("snapshot".utf8), to: saved)
        let second = try EngineConfiguration.makePlan(source: source, base: root, relayPort: 31301, mixedPort: 31302, apiPort: 31303, dns: "192.0.2.2", packages: [catalog.channels[1].local], fallback: "direct", reusing: initial)
        try EngineConfiguration.validate(second, binaries: binaries)
        try expect(initial.id == second.id && initial.secret == second.secret && initial.relayPassword == second.relayPassword && initial.initialRevision != second.initialRevision, "rebuild pins credentials and rotates rule token")
        try expect(try Data(contentsOf: saved) == Data("snapshot".utf8), "preparation cannot destroy previous proxy backup")
        let sb = try RuntimeIO.object(second.directory.appendingPathComponent("sing-box.json"))
        let servers = (sb["dns"] as! [String: Any])["servers"] as! [[String: Any]]
        try expect(servers[0]["server"] as? String == "192.0.2.2", "rebuilt plan uses new network DNS")
        print("PASS: \(checks - start) smart recovery checks (simulated clock, network, power, node, preferences, cancellation, helper protocol and proxy ownership)")
    }
}
