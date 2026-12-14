import Foundation

struct RecoveryPreferences: Codable, Equatable {
    var network = true
    var wake = true
    var node = true
    var reminders = true
}

enum NodeState: Equatable {
    case absent, launching, configuration, port, tunnel, ready(NodeSnapshot)
    var label: String {
        switch self {
        case .absent: return "未运行"
        case .launching: return "正在启动"
        case .configuration: return "等待节点配置"
        case .port: return "等待节点端口"
        case .tunnel: return "TUN 冲突"
        case .ready(let info): return info.name
        }
    }
}

enum RecoveryPhase: String {
    case idle = "待开启", network = "等待网络", node = "等待 v2rayN", restoring = "正在恢复", confirmed = "已确认", paused = "需处理"
}
enum RecoveryReminder: Equatable { case launch, unavailable }
enum RecoveryAction: Equatable { case none, park, remind(RecoveryReminder), reconcile(RecoveryTarget) }

// Pure, driven by uptime and the latest observations. No saved channel preferences
// or asynchronous results can add to the user's current selection.
struct RecoveryPolicy {
    private(set) var desiredIDs: Set<String> = []
    private(set) var phase = RecoveryPhase.idle
    private(set) var generation = UUID()
    private(set) var sleeping = false
    private(set) var failure: String?
    private(set) var network: NetworkSnapshot?
    private(set) var reminder: RecoveryReminder?
    private(set) var nextProbe: TimeInterval = 0
    private var settleUntil: TimeInterval = 0
    private var lastNode: NodeSnapshot?
    private var waitingSince: TimeInterval?
    private var attempts = 0
    private var appWasAbsent = false
    private var reminded = Set<RecoveryReminder>()
    private var readyTarget: RecoveryTarget?

    mutating func select(_ ids: Set<String>) {
        guard desiredIDs != ids else { return }
        generation = UUID()
        desiredIDs = ids
        if ids.isEmpty {
            let suspended = sleeping
            self = RecoveryPolicy()
            sleeping = suspended
        } else if phase != .paused {
            nextProbe = 0
            if phase == .idle || phase == .confirmed { phase = network == nil ? .network : .restoring }
        }
    }
    mutating func retry() {
        guard !desiredIDs.isEmpty else { return }
        generation = UUID()
        failure = nil; phase = network == nil ? .network : .restoring; nextProbe = 0; attempts = 0
        lastNode = nil; readyTarget = nil
    }
    mutating func pause(_ message: String) {
        generation = UUID()
        failure = message; phase = .paused; reminder = nil; readyTarget = nil
    }
    mutating func sleep() {
        guard !sleeping else { return }
        sleeping = true; generation = UUID(); reminder = nil; readyTarget = nil
        if !desiredIDs.isEmpty, phase != .paused { phase = .network }
    }
    mutating func wake(now: TimeInterval, preferences: RecoveryPreferences) {
        guard sleeping else { return }
        sleeping = false
        guard !desiredIDs.isEmpty, phase != .paused else { return }
        if !preferences.wake { pause("唤醒自动恢复已关闭。可手动重试。"); return }
        settle(now)
    }
    private mutating func settle(_ now: TimeInterval) {
        generation = UUID()
        settleUntil = now + 3
        phase = .network; reminder = nil; readyTarget = nil
        nextProbe = 0; waitingSince = nil; attempts = 0
    }
    mutating func observeNetwork(_ value: NetworkSnapshot?, now: TimeInterval, preferences: RecoveryPreferences) {
        guard value != network else { return }
        let previous = network
        network = value
        guard !sleeping, !desiredIDs.isEmpty, phase != .paused else { return }
        if previous != nil, !preferences.network { pause("切换网络后的自动恢复已关闭。可手动重试。"); return }
        settle(now)
    }
    func shouldProbe(now: TimeInterval) -> Bool {
        !sleeping && phase != .paused && !desiredIDs.isEmpty && network != nil && now >= settleUntil && now >= nextProbe
    }
    mutating func evaluate(node: NodeState, now: TimeInterval, preferences: RecoveryPreferences) -> RecoveryAction {
        guard !sleeping, !desiredIDs.isEmpty else { return .none }
        guard phase != .paused, let network else { return .park }
        guard now >= settleUntil else { return .none }
        guard now >= nextProbe else { return .park }
        if node == .tunnel { pause("请关闭 v2rayN 的 TUN 模式后重试。"); return .park }
        guard case .ready(let snapshot) = node else {
            if lastNode != nil, !preferences.node { pause("节点已变化或离线，自动跟随已关闭。可手动重试。"); return .park }
            if phase != .node { generation = UUID() }
            phase = .node; readyTarget = nil
            if waitingSince == nil || appWasAbsent != (node == .absent) {
                waitingSince = now; attempts = 0; appWasAbsent = node == .absent
            }
            nextProbe = now + min(15, pow(2, Double(min(attempts, 4))))
            attempts += 1
            let kind: RecoveryReminder? = node == .absent ? .launch : now - (waitingSince ?? now) >= 30 ? .unavailable : nil
            reminder = preferences.reminders ? kind : nil
            if let reminder, reminded.insert(reminder).inserted { return .remind(reminder) }
            return .park
        }
        if let lastNode, lastNode != snapshot, !preferences.node {
            pause("节点发生变化，自动跟随已关闭。可手动重试。"); return .park
        }
        let target = RecoveryTarget(network: network, node: snapshot)
        if readyTarget != target {
            generation = UUID(); readyTarget = target; phase = .restoring
        }
        lastNode = snapshot
        nextProbe = 0; waitingSince = nil; attempts = 0; reminder = nil
        return .reconcile(target)
    }
    mutating func rechecking() {
        if phase == .confirmed { phase = .restoring }
    }
    mutating func probeSoon() { nextProbe = 0 }
    mutating func confirmed(_ token: UUID) {
        guard accepts(token), readyTarget != nil, phase == .restoring else { return }
        phase = .confirmed; reminded.removeAll(); reminder = nil
    }
    func accepts(_ token: UUID) -> Bool {
        generation == token && !sleeping && !desiredIDs.isEmpty && phase != .paused
    }
}

struct WakeGate {
    var asleep = false
    var screensOff = false
    func canWork(displayOn: Bool) -> Bool { !asleep && !screensOff && displayOn }
}
