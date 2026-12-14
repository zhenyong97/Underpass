import Foundation
import SystemConfiguration
import Darwin

private var stopping: sig_atomic_t = 0
private func handleSignal(_ signal: Int32) { stopping = 1 }

// Never truncate a symlink, device, hard link or a file owned by a different user.
private func outputFile(_ url: URL, append: Bool = false) throws -> FileHandle {
    let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (append ? O_APPEND : 0))
    var file = stat(), parent = stat()
    guard fd >= 0, fstat(fd, &file) == 0, lstat(url.deletingLastPathComponent().path, &parent) == 0,
          file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1, file.st_uid == parent.st_uid, file.st_uid != 0,
          append || ftruncate(fd, 0) == 0 else {
        if fd >= 0 { close(fd) }
        throw UnderpassError.message("无法安全写入运行状态。")
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

func safeWrite(_ text: String, to url: URL) throws {
    let handle = try outputFile(url)
    try handle.write(contentsOf: Data(text.utf8))
    try handle.close()
}

private enum Interrupted: Error { case changed }

final class ProxyLease {
    let preferences: SCPreferences
    let network: NetworkSnapshot
    let original: [String: Any]
    let port: Int
    var applied = false

    init(port: Int, session: URL, network: NetworkSnapshot) throws {
        guard let prefs = SCPreferencesCreate(nil, "Underpass" as CFString, nil),
              let service = SCNetworkServiceCopy(prefs, network.service as CFString),
              let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else {
            throw UnderpassError.message("无法识别当前网络服务，请检查网络。")
        }
        self.preferences = prefs; self.network = network; self.port = port
        original = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] ?? [:]
        let backup: [String: Any] = ["serviceID": network.service, "configuration": original, "port": port]
        let data = try JSONSerialization.data(withJSONObject: backup, options: [.sortedKeys])
        try safeWrite(String(decoding: data, as: UTF8.self), to: session.appendingPathComponent("original-proxy.json"))
    }
    private func read() -> (SCNetworkProtocol, [String: Any])? {
        SCPreferencesSynchronize(preferences)
        guard let service = SCNetworkServiceCopy(preferences, network.service as CFString),
              let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else { return nil }
        return (proto, SCNetworkProtocolGetConfiguration(proto) as? [String: Any] ?? [:])
    }
    func apply() throws {
        SCPreferencesSynchronize(preferences)
        guard SCPreferencesLock(preferences, false) else { throw UnderpassError.message("系统代理正在变更，请稍后重试。") }
        defer { SCPreferencesUnlock(preferences) }
        guard NetworkSnapshot.current() == network else { throw Interrupted.changed }
        guard let (proto, current) = read(), NSDictionary(dictionary: original).isEqual(to: current) else {
            throw UnderpassError.message("授权或恢复期间系统代理已变化。请检查后重试。")
        }
        let settings = ProxyRestoration.applied(original: original, port: port)
        applied = true
        guard SCNetworkProtocolSetConfiguration(proto, settings as CFDictionary),
              SCPreferencesCommitChanges(preferences), SCPreferencesApplyChanges(preferences),
              let (_, saved) = read(), ProxyRestoration.intact(current: saved, original: original, port: port) else {
            throw UnderpassError.message("系统代理切换失败，将恢复原设置。")
        }
    }
    func effective() -> Bool {
        guard let current = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
        return ProxyRestoration.intact(current: current, original: original, port: port)
    }
    func intact() -> Bool {
        guard let (_, current) = read() else { return false }
        return ProxyRestoration.intact(current: current, original: original, port: port)
    }
    func restore() -> Bool {
        guard applied else { return true }
        guard restorePreferences() else { return false }
        // configd can publish effective proxies later than the preferences commit.
        // Wait outside the lock, and only check the old service when still primary.
        for _ in 0..<25 {
            if NetworkSnapshot.current()?.service != network.service { return true }
            if let effective = SCDynamicStoreCopyProxies(nil) as? [String: Any],
               ProxyRestoration.restored(current: effective, original: original, port: port) == nil { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }
    private func restorePreferences() -> Bool {
        SCPreferencesSynchronize(preferences)
        var locked = false
        for _ in 0..<10 {
            if SCPreferencesLock(preferences, false) { locked = true; break }
            Thread.sleep(forTimeInterval: 0.1)
            SCPreferencesSynchronize(preferences)
        }
        guard locked else { return false }
        defer { SCPreferencesUnlock(preferences) }
        guard let (proto, current) = read() else { return false }
        if let restored = ProxyRestoration.restored(current: current, original: original, port: port) {
            guard SCNetworkProtocolSetConfiguration(proto, restored as CFDictionary),
                  SCPreferencesCommitChanges(preferences), SCPreferencesApplyChanges(preferences) else { return false }
        }
        guard let (_, saved) = read(), ProxyRestoration.restored(current: saved, original: original, port: port) == nil else { return false }
        applied = false
        return true
    }
}

func launchCore(_ binary: URL, args: [String], log: URL) throws -> Process {
    let handle = try outputFile(log, append: true)
    let process = Process()
    process.executableURL = binary; process.arguments = args
    process.standardOutput = handle; process.standardError = handle
    try process.run()
    try? handle.close()
    return process
}

func stopCore(_ process: Process?) {
    guard let process, process.isRunning else { return }
    process.terminate()
    for _ in 0..<30 { if !process.isRunning { return }; Thread.sleep(forTimeInterval: 0.1) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    process.waitUntilExit()
}

// The relay reads node-supplied configuration. Drop all privileges before exec,
// retaining the same supervised PID. It never receives a privileged config path.
private struct RelayLaunch: Codable {
    let parent: Int32
    let owner: UInt32
    let id: UUID
    let binary: String
}
private func runRelay(_ executable: URL) throws {
    let directory = executable.deletingLastPathComponent()
    var info = stat()
    guard getuid() == 0, lstat(directory.path, &info) == 0, info.st_uid == 0,
          info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0,
          let launch = RuntimeIO.read(RelayLaunch.self, from: directory.appendingPathComponent("relay.json")),
          directory.resolvingSymlinksInPath().path == URL(fileURLWithPath: "/private/var/run/underpass-" + launch.id.uuidString).resolvingSymlinksInPath().path,
          launch.parent == getppid(), launch.owner != 0, let account = getpwuid(launch.owner) else {
        throw UnderpassError.message("节点启动请求无效。")
    }
    var gid = account.pointee.pw_gid
    let home = String(cString: account.pointee.pw_dir)
    guard setgroups(1, &gid) == 0, setgid(gid) == 0, setuid(launch.owner) == 0,
          geteuid() == launch.owner, getuid() == launch.owner else {
        throw UnderpassError.message("无法以普通用户启动节点。")
    }
    setenv("HOME", home, 1)
    let config = home + "/Library/Application Support/Underpass/Sessions/" + launch.id.uuidString + "/xray.json"
    let argv = [launch.binary, "run", "-c", config].map { strdup($0) } + [nil]
    _ = execv(launch.binary, argv)
    throw UnderpassError.message("无法启动节点内核。")
}

func supervise(session: URL, binaries: URL) throws {
    guard getuid() == 0 else { throw UnderpassError.message("需要 macOS 管理员授权。") }
    func file(_ name: String) -> URL { session.appendingPathComponent(name) }
    let metadata = try RuntimeIO.object(file("session.json"))
    var info = stat()
    guard let owner = metadata["ownerUID"] as? UInt32, owner != 0, let account = getpwuid(owner),
          let parent = metadata["parentPID"] as? Int32, parent > 1,
          let mixed = metadata["mixedPort"] as? Int, let relay = metadata["relayPort"] as? Int,
          let api = metadata["apiPort"] as? Int, Set([mixed, relay, api]).count == 3,
          [mixed, relay, api].allSatisfy({ (1025...65535).contains($0) }),
          let id = metadata["sessionID"] as? String, id == session.lastPathComponent, let uuid = UUID(uuidString: id), uuid.uuidString == id,
          lstat(session.path, &info) == 0, info.st_uid == owner,
          info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
        throw UnderpassError.message("运行会话或目录权限无效。")
    }
    let home = URL(fileURLWithPath: String(cString: account.pointee.pw_dir))
    let source = home.appendingPathComponent("Library/Application Support/v2rayN/binConfigs/config.json")
    guard session.path == home.appendingPathComponent("Library/Application Support/Underpass/Sessions/" + id).path,
          metadata["sourcePath"] as? String == source.path else { throw UnderpassError.message("会话路径无效。") }
    let sessionFD = open(session.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    var verified = stat()
    guard sessionFD >= 0, fstat(sessionFD, &verified) == 0,
          verified.st_ino == info.st_ino, verified.st_dev == info.st_dev else { throw UnderpassError.message("会话目录已变更。") }
    defer {
        for name in ["xray.json", "sing-box.json"] { unlinkat(sessionFD, name, 0) }
        close(sessionFD)
    }
    let lockFD = open(session.deletingLastPathComponent().appendingPathComponent("supervisor.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw UnderpassError.message("暗渡已有运行会话。请先关闭其他会话。") }
    defer { flock(lockFD, LOCK_UN); close(lockFD) }

    let staging = URL(fileURLWithPath: "/private/var/run/underpass-" + id, isDirectory: true)
    guard mkdir(staging.path, 0o700) == 0 else { throw UnderpassError.message("无法创建助手临时目录。") }
    defer { try? RuntimeIO.fm.removeItem(at: staging) }
    let pinned = staging.appendingPathComponent("sing-box")
    let launcher = staging.appendingPathComponent("underpass-helper")
    let config = staging.appendingPathComponent("sing-box.json")
    var xray: Process?, tun: Process?, lease: ProxyLease?
    var failure: String?, generation: UUID?, dirty = false, interface: String?
    func publish(_ state: String, _ message: String) throws {
        var pids: [String: Int32] = [:]
        pids["xray"] = xray?.processIdentifier; pids["sing-box"] = tun?.processIdentifier
        var value: [String: Any] = ["state": state, "message": message, "helperPID": getpid(),
                                     "corePIDs": pids, "sessionID": id, "clean": state != "starting" && !dirty && lease == nil && tun == nil && xray == nil]
        value["generation"] = generation?.uuidString
        value["interface"] = interface
        let data = try JSONSerialization.data(withJSONObject: value)
        try safeWrite(String(decoding: data, as: UTF8.self), to: file("status.json"))
    }
    func cleanup() throws {
        // The old service is identified by its original ID, even after roaming.
        // Never acknowledge a park, or overwrite its backup, if restoration failed.
        if lease?.restore() == false { dirty = true }
        stopCore(tun); stopCore(xray)
        tun = nil; xray = nil; lease = nil; interface = nil
        try? RuntimeIO.fm.removeItem(at: config)
        if dirty { throw UnderpassError.message("原系统代理恢复未确认，已暂停。请使用“恢复残留设置”并检查系统网络设置。") }
    }
    signal(SIGTERM, handleSignal); signal(SIGINT, handleSignal); signal(SIGHUP, handleSignal)
    defer {
        do { try cleanup() } catch { failure = error.localizedDescription }
        try? publish(failure == nil ? "stopped" : "error", failure ?? "助手已退出，原代理已恢复。")
    }
    func alive() -> Heartbeat? {
        var current = stat()
        guard stopping == 0, !RuntimeIO.fm.fileExists(atPath: file("stop").path),
              lstat(session.path, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
              let pulse = RuntimeIO.read(Heartbeat.self, from: file("heartbeat")),
              pulse.valid(at: AwakeClock.now, parentAlive: kill(parent, 0) == 0) else { return nil }
        return pulse
    }
    func request() -> HelperCommand? { RuntimeIO.read(HelperCommand.self, from: file("command.json")) }
    func stillCurrent(_ cmd: HelperCommand) -> Bool {
        guard let port = cmd.nodePort, (1025...65535).contains(port), RuntimeIO.portOpen(port),
              NetworkSnapshot.current()?.fingerprint == cmd.network, let data = try? Data(contentsOf: source),
              RuntimeIO.hash(data) == cmd.sourceHash, (try? EngineConfiguration.sourceInfo(data: data).1) == port else { return false }
        return true
    }
    func requireCurrent(_ cmd: HelperCommand) throws {
        guard alive()?.awake == true, request()?.generation == cmd.generation, stillCurrent(cmd) else { throw Interrupted.changed }
    }
    do {
        guard alive() != nil else { return }
        // Snapshot executable bytes once. Never run a replacement from a writable app bundle on resume.
        for output in [pinned, launcher] {
            let data = try Data(contentsOf: binaries.appendingPathComponent(output.lastPathComponent))
            try data.write(to: output, options: .withoutOverwriting)
            guard chmod(output.path, 0o700) == 0 else { throw UnderpassError.message("助手内核准备失败。") }
        }
        let launch = RelayLaunch(parent: getpid(), owner: owner, id: uuid, binary: binaries.appendingPathComponent("xray").path)
        try RuntimeIO.write(launch, to: staging.appendingPathComponent("relay.json"))
        let initial = try RuntimeIO.object(file("sing-box.json"))
        guard let apiSettings = (initial["experimental"] as? [String: Any])?["clash_api"] as? [String: Any],
              let secret = apiSettings["secret"] as? String, secret.count == 72,
              let password = (initial["outbounds"] as? [[String: Any]])?.first?["password"] as? String,
              UUID(uuidString: password) != nil else { throw UnderpassError.message("会话凭据无效。") }
        func start(_ cmd: HelperCommand) throws {
            try requireCurrent(cmd)
            guard let network = NetworkSnapshot.current(), network.fingerprint == cmd.network,
                  let port = cmd.nodePort, let dns = cmd.dns, dns == (network.dns ?? RuntimeIO.detectDNS()),
                  let fallback = cmd.fallback else { throw Interrupted.changed }
            try network.checkTunnel()
            let next = try ProxyLease(port: mixed, session: session, network: network)
            lease = next
            guard try EngineConfiguration.fallback(settings: next.original, v2Port: port) == fallback,
                  try EngineConfiguration.fallback(v2Port: port) == fallback else {
                throw UnderpassError.message("原系统代理已改变，请检查后重试。")
            }
            guard ![mixed, relay, api].contains(where: RuntimeIO.portOpen) else {
                throw UnderpassError.message("本机会话端口已被占用，请关闭通道后重试。")
            }
            let sb = try EngineConfiguration.singBox(session: session, relayPort: relay, mixedPort: mixed,
                apiPort: api, nodePort: port, dns: dns, fallback: fallback, password: password, secret: secret)
            interface = (sb["inbounds"] as? [[String: Any]])?.first?["interface_name"] as? String
            try RuntimeIO.jsonWrite(sb, to: config)
            try requireCurrent(cmd)
            xray = try launchCore(launcher, args: ["--relay"], log: file("xray.log"))
            try publish("starting", "正在启动专用节点。")
            for _ in 0..<50 {
                if RuntimeIO.portOpen(relay) || xray?.isRunning != true { break }
                guard alive()?.awake == true, request()?.generation == cmd.generation else { throw Interrupted.changed }
                Thread.sleep(forTimeInterval: 0.1)
            }
            try requireCurrent(cmd)
            guard xray?.isRunning == true, RuntimeIO.portOpen(relay) else { throw UnderpassError.message("专用节点内核启动失败，请检查节点。") }
            tun = try launchCore(pinned, args: ["run", "-c", config.path], log: file("sing-box.log"))
            try publish("starting", "正在建立临时 TUN。")
            for _ in 0..<80 {
                if (RuntimeIO.portOpen(api) && RuntimeIO.portOpen(mixed)) || tun?.isRunning != true { break }
                guard alive()?.awake == true, request()?.generation == cmd.generation else { throw Interrupted.changed }
                Thread.sleep(forTimeInterval: 0.1)
            }
            try requireCurrent(cmd)
            guard RuntimeIO.portOpen(api), RuntimeIO.portOpen(mixed), tun?.isRunning == true, xray?.isRunning == true else {
                throw UnderpassError.message("内核或 TUN 启动失败，请检查其他 TUN/VPN 和本地日志。")
            }
            try next.apply()
            for _ in 0..<20 {
                if next.effective() { break }
                try requireCurrent(cmd)
                Thread.sleep(forTimeInterval: 0.1)
            }
            try requireCurrent(cmd)
            guard next.effective() else { throw UnderpassError.message("系统代理未生效，已暂停。请检查后重试。") }
            try publish("ready", "内核已就绪，等待规则确认。")
        }
        var lastFlush = "", ineffectiveSince: TimeInterval?
        while let pulse = alive() {
            if let cmd = request(), cmd.generation != generation {
                generation = cmd.generation; ineffectiveSince = nil
                try cleanup()
                if cmd.park || !pulse.awake {
                    try publish("parked", "已撤销旧通道，等待恢复。")
                } else {
                    try publish("starting", "正在建立共享会话。")
                    do { try start(cmd) }
                    catch Interrupted.changed {
                        try cleanup()
                        try publish("parked", "环境已变化，等待重新检查。")
                    }
                }
            } else if pulse.awake, let current = lease, let cmd = request(), cmd.generation == generation {
                if !stillCurrent(cmd) || current.network != NetworkSnapshot.current() {
                    try cleanup()
                    try publish("parked", "网络或节点已变化，原代理已恢复。")
                } else {
                    // v2rayN may release the system proxy just before its port disappears.
                    // Give the GUI one observation cycle to park. Never reapply over an edit.
                    if current.effective() && current.intact() { ineffectiveSince = nil }
                    else if ineffectiveSince == nil { ineffectiveSince = AwakeClock.now }
                    guard AwakeClock.now - (ineffectiveSince ?? AwakeClock.now) < 2 else { throw UnderpassError.message("系统代理被其他工具更改，已暂停。请检查后重试。") }
                    guard xray?.isRunning == true, tun?.isRunning == true else { throw UnderpassError.message("代理内核意外退出，请检查日志后重试。") }
                    let flush = file("dns-flush")
                    if let token = try? String(contentsOf: flush, encoding: .utf8), UUID(uuidString: token) != nil, token != lastFlush {
                        lastFlush = token
                        let cache = try? RuntimeIO.run(URL(fileURLWithPath: "/usr/bin/dscacheutil"), ["-flushcache"])
                        let responder = try? RuntimeIO.run(URL(fileURLWithPath: "/usr/bin/killall"), ["-HUP", "mDNSResponder"])
                        if cache?.0 == 0 && responder?.0 == 0 { try safeWrite(token, to: file("dns-flushed")) }
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
    } catch { failure = error.localizedDescription }
}
func recover(session: URL, binaries: URL) throws {
    guard getuid() == 0 else { throw UnderpassError.message("恢复需要管理员授权。") }
    let meta = try RuntimeIO.object(session.appendingPathComponent("session.json"))
    var info = stat()
    guard let owner = meta["ownerUID"] as? UInt32, owner != 0, let account = getpwuid(owner),
          let sessionID = meta["sessionID"] as? String, sessionID == session.lastPathComponent, UUID(uuidString: sessionID) != nil,
          session.path == String(cString: account.pointee.pw_dir) + "/Library/Application Support/Underpass/Sessions/" + sessionID,
          lstat(session.path, &info) == 0, info.st_uid == owner, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
        throw UnderpassError.message("恢复目录权限无效。")
    }
    let lockFD = open(session.deletingLastPathComponent().appendingPathComponent("supervisor.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw UnderpassError.message("另一个助手仍在运行，请稍后再恢复。") }
    defer { flock(lockFD, LOCK_UN); close(lockFD) }
    if let state = try? RuntimeIO.object(session.appendingPathComponent("status.json")), let pid = state["helperPID"] as? Int32, pid > 1, kill(pid, 0) == 0 { throw UnderpassError.message("助手仍在运行，请先关闭通道并等待自动恢复。") }
    let backup = try RuntimeIO.object(session.appendingPathComponent("original-proxy.json"))
    guard let id = backup["serviceID"] as? String, let original = backup["configuration"] as? [String: Any], let port = backup["port"] as? Int,
          let prefs = SCPreferencesCreate(nil, "Underpass Recovery" as CFString, nil), let service = SCNetworkServiceCopy(prefs, id as CFString), let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else { throw UnderpassError.message("没有可恢复的原代理快照。") }
    do {
        guard SCPreferencesLock(prefs, false) else { throw UnderpassError.message("代理设置正在被修改，请稍后再试。") }
        defer { SCPreferencesUnlock(prefs) }
        let current = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] ?? [:]
        if let restored = ProxyRestoration.restored(current: current, original: original, port: port) {
            guard SCNetworkProtocolSetConfiguration(proto, restored as CFDictionary), SCPreferencesCommitChanges(prefs),
                  SCPreferencesApplyChanges(prefs) else { throw UnderpassError.message("恢复系统代理失败，请在系统网络设置中检查。") }
            SCPreferencesSynchronize(prefs)
            guard let updated = SCNetworkServiceCopy(prefs, id as CFString),
                  let proxy = SCNetworkServiceCopyProtocol(updated, kSCNetworkProtocolTypeProxies),
                  ProxyRestoration.restored(current: SCNetworkProtocolGetConfiguration(proxy) as? [String: Any] ?? [:], original: original, port: port) == nil else {
                throw UnderpassError.message("系统代理恢复未确认。")
            }
        }
    }
    if let state = try? RuntimeIO.object(session.appendingPathComponent("status.json")), let pids = state["corePIDs"] as? [String: Int32] {
        for name in ["sing-box", "xray"] {
            guard let pid = pids[name], pid > 1 else { continue }
            let command = (try? RuntimeIO.run(URL(fileURLWithPath: "/bin/ps"), ["-p", String(pid), "-o", "command="]).1.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
            let pinned = URL(fileURLWithPath: "/private/var/run/underpass-" + session.lastPathComponent)
            let legacy = binaries.appendingPathComponent(name).path + " run -c " + session.appendingPathComponent(name == "xray" ? "xray.json" : "sing-box.json").path
            let temporary = pinned.appendingPathComponent("sing-box").path + " run -c " + pinned.appendingPathComponent("sing-box.json").path
            let expected = name == "sing-box" && command == temporary ? temporary : legacy
            if command == expected {
                kill(pid, SIGTERM)
                for _ in 0..<30 { if kill(pid, 0) != 0 { break }; Thread.sleep(forTimeInterval: 0.1) }
                let remaining = (try? RuntimeIO.run(URL(fileURLWithPath: "/bin/ps"), ["-p", String(pid), "-o", "command="]).1.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
                if remaining == expected { kill(pid, SIGKILL) }
            }
        }
    }
    if let uuid = UUID(uuidString: session.lastPathComponent) {
        let staging = URL(fileURLWithPath: "/private/var/run/underpass-" + uuid.uuidString)
        if let launch = RuntimeIO.read(RelayLaunch.self, from: staging.appendingPathComponent("relay.json")),
           launch.id == uuid, launch.owner == owner, kill(launch.parent, 0) != 0 {
            try? RuntimeIO.fm.removeItem(at: staging)
        }
    }
    try safeWrite("{\"state\":\"stopped\",\"message\":\"原代理快照已恢复。\"}", to: session.appendingPathComponent("status.json"))
    for name in ["xray.json", "sing-box.json"] { try? FileManager.default.removeItem(at: session.appendingPathComponent(name)) }
}

@main struct HelperMain {
    static func main() {
        do {
            let args = CommandLine.arguments
            if args.count == 2, args[1] == "--relay" {
                try runRelay(URL(fileURLWithPath: args[0])); return
            }
            guard args.count == 3, ["--session", "--recover"].contains(args[1]) else { throw UnderpassError.message("此程序由 Underpass 管理。") }
            let executable = URL(fileURLWithPath: args[0]).standardizedFileURL
            if args[1] == "--recover" { try recover(session: URL(fileURLWithPath: args[2]), binaries: executable.deletingLastPathComponent()) }
            else { try supervise(session: URL(fileURLWithPath: args[2]), binaries: executable.deletingLastPathComponent()) }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
