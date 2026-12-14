import AppKit
import Network
import IOKit
import UserNotifications
import Combine

@MainActor final class RecoveryMonitor: NSObject, UNUserNotificationCenterDelegate {
    static let bundleID = "2dust.v2rayN"
    private let path = NWPathMonitor()
    private var online = false
    private var power = WakeGate()
    private var observers = Set<AnyCancellable>()
    private var timer: Timer?
    private weak var model: UnderpassModel?
    private let center = UNUserNotificationCenter.current()
    private var posted: UUID?

    var interactive: Bool {
        let display = CGMainDisplayID()
        guard power.canWork(displayOn: CGDisplayIsActive(display) != 0 && CGDisplayIsAsleep(display) == 0) else { return false }
        // A built-in display may still report its old state during power transitions.
        guard CGDisplayIsBuiltin(display) != 0 else { return true }
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return true }
        defer { IOObjectRelease(root) }
        let closed = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, nil, 0)?.takeRetainedValue() as? Bool
        return closed != true
    }
    var network: NetworkSnapshot? { online ? NetworkSnapshot.current() : nil }

    static func nodeState() -> NodeState {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) else { return .absent }
        guard app.isFinishedLaunching else { return .launching }
        if let gui = try? RuntimeIO.object(RuntimeIO.v2Directory.appendingPathComponent("guiConfigs/guiNConfig.json")),
           let tun = gui["TunModeItem"] as? [String: Any], tun["EnableTun"] as? Bool == true { return .tunnel }
        guard let data = try? Data(contentsOf: RuntimeIO.sourceConfig),
              let info = try? EngineConfiguration.sourceInfo(data: data) else { return .configuration }
        guard RuntimeIO.portOpen(info.1) else { return .port }
        return .ready(NodeSnapshot(hash: RuntimeIO.hash(data), port: info.1, name: info.0))
    }
    func start(_ model: UnderpassModel) {
        self.model = model
        center.delegate = self
        let open = UNNotificationAction(identifier: "open", title: "打开 v2rayN", options: [.foreground])
        let later = UNNotificationAction(identifier: "later", title: "稍后处理")
        center.setNotificationCategories([UNNotificationCategory(identifier: "launch", actions: [open, later], intentIdentifiers: [])])
        clearNotifications()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspace.publisher(for: name).receive(on: DispatchQueue.main).sink { [weak self] event in
                guard let self else { return }
                switch event.name {
                case NSWorkspace.willSleepNotification: self.power.asleep = true
                case NSWorkspace.didWakeNotification: self.power.asleep = false
                case NSWorkspace.screensDidSleepNotification: self.power.screensOff = true
                case NSWorkspace.screensDidWakeNotification: self.power.screensOff = false
                default:
                    guard (event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == Self.bundleID else { return }
                    self.model?.recovery.probeSoon()
                }
                self.model?.observe()
            }.store(in: &observers)
        }
        path.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in
                self?.online = satisfied
                self?.model?.observe()
            }
        }
        path.start(queue: .main)
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.model?.observe() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        model.observe()
    }
    func invalidate() {
        timer?.invalidate(); observers.removeAll(); path.cancel(); clearNotifications()
    }
    func clearNotifications() {
        posted = nil
        center.removePendingNotificationRequests(withIdentifiers: ["underpass.recovery"])
        center.removeDeliveredNotifications(withIdentifiers: ["underpass.recovery"])
    }
    func notify(_ kind: RecoveryReminder) {
        let ticket = UUID()
        posted = ticket
        Task {
            guard canNotify(ticket, kind) else { return }
            let allowed = (try? await center.requestAuthorization(options: [.alert])) == true
            guard allowed, canNotify(ticket, kind) else { return }
            let content = UNMutableNotificationContent()
            content.title = "暗渡 · 等待 v2rayN"
            content.body = kind == .launch ? "打开 v2rayN 后，所选通道会自动恢复。" : "节点仍未就绪，请检查 v2rayN 的配置和端口。"
            if kind == .launch { content.categoryIdentifier = "launch" }
            content.userInfo = ["ticket": ticket.uuidString]
            try? await center.add(UNNotificationRequest(identifier: "underpass.recovery", content: content, trigger: nil))
            if (posted == ticket && !canNotify(ticket, kind)) || posted == nil { clearNotifications() }
        }
    }
    private func canNotify(_ ticket: UUID, _ kind: RecoveryReminder) -> Bool {
        guard posted == ticket, interactive, let model, model.preferences.reminders,
              !model.recovery.desiredIDs.isEmpty, model.recovery.reminder == kind,
              network != nil, network == model.recovery.network else { return false }
        switch Self.nodeState() {
        case .absent: return kind == .launch
        case .configuration, .port, .launching: return kind == .unavailable
        default: return false
        }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let ticket = notification.request.content.userInfo["ticket"] as? String
        return await MainActor.run {
            guard let posted, ticket == posted.uuidString, let kind = model?.recovery.reminder, canNotify(posted, kind) else { return [] }
            return [.banner]
        }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let ticket = response.notification.request.content.userInfo["ticket"] as? String
        await MainActor.run {
            guard let posted, ticket == posted.uuidString, interactive else { return }
            if action == "open", canNotify(posted, .launch) { model?.openV2ray() }
            if action == "later" { model?.dismissReminder() }
        }
    }
}
