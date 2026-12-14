import AppKit

extension UnderpassModel {
    func refreshNode() {
        guard monitor?.interactive == true else { return }
        recovery.probeSoon(); lastIdleCheck = -10; observe()
    }
    func openV2ray() {
        guard monitor?.interactive == true else { return }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: RecoveryMonitor.bundleID),
              NSWorkspace.shared.open(url) else { error = "未能打开 v2rayN，请检查安装位置。"; return }
        dismissReminder(); recovery.probeSoon()
    }
    func dismissReminder() {
        dismissedReminder = recovery.reminder
        monitor?.clearNotifications()
    }
    func changeSelection(_ ids: Set<String>) {
        guard !quitting, ids != recovery.desiredIDs else { return }
        error = nil; notice = nil
        let wasEmpty = recovery.desiredIDs.isEmpty
        recovery.select(ids)
        if ids.isEmpty {
            monitor?.clearNotifications(); dismissedReminder = nil
            runtime.requestStop()
            if !runtime.hasSession { runtime.resetFailure() }
        } else {
            if wasEmpty { runtime.resetFailure(); interruptions = 0 }
            // A superseded startup must never finish with the old selection.
            if runtime.busy || recovery.phase == .network { parkRuntime() }
            observe()
        }
    }
    func closeAll() { changeSelection([]) }
    func quit() async {
        quitting = true; recovery.select([]); monitor?.invalidate()
        try? await runtime.stop()
    }
    func retry() {
        guard !quitting, !busy, !runtime.cleanupUnconfirmed else { return }
        error = nil; notice = nil; interruptions = 0; connectionFailures = 0
        runtime.resetFailure(); recovery.retry(); observe()
    }
    func pauseRecovery(_ message: String) {
        recovery.pause(message)
        monitor?.clearNotifications()
        runtime.requestStop()
    }
    private func parkRuntime() {
        do { try runtime.park() } catch { pauseRecovery(error.localizedDescription) }
    }
    func valid(_ token: UUID, _ target: RecoveryTarget) -> Bool {
        guard !quitting, recovery.accepts(token), let monitor, monitor.interactive,
              monitor.network == target.network, RecoveryMonitor.nodeState() == .ready(target.node) else { return false }
        return true
    }
    private func showNode(_ value: NodeState) {
        if node != value.label { node = value.label }
    }
    func observe() {
        guard !quitting, let monitor else { return }
        let now = AwakeClock.now
        guard monitor.interactive else {
            if !recovery.sleeping {
                recovery.sleep(); monitor.clearNotifications(); runtime.setAwake(false)
                if runtime.busy { parkRuntime() }
            }
            return
        }
        if recovery.sleeping {
            recovery.wake(now: now, preferences: preferences)
            runtime.setAwake(true)
        }
        let last = recovery.network
        recovery.observeNetwork(monitor.network, now: now, preferences: preferences)
        if last != recovery.network {
            monitor.clearNotifications()
            if runtime.hasSession { parkRuntime() }
        }
        guard !recovery.desiredIDs.isEmpty else {
            if now - lastIdleCheck > 5 { showNode(RecoveryMonitor.nodeState()); lastIdleCheck = now }
            return
        }
        if let failure = runtime.failure, recovery.phase != .paused { pauseRecovery(failure) }
        if recovery.phase == .paused {
            if runtime.hasSession && !runtime.stopping { runtime.requestStop() }
            return
        }
        guard recovery.shouldProbe(now: now) else {
            if recovery.network == nil && node != "待联网检测" { node = "待联网检测" }
            if recovery.network == nil || recovery.phase == .node { parkRuntime() }
            return
        }
        let nodeState = RecoveryMonitor.nodeState()
        showNode(nodeState)
        let before = recovery.reminder
        let action = recovery.evaluate(node: nodeState, now: now, preferences: preferences)
        if recovery.reminder != before {
            dismissedReminder = nil
            monitor.clearNotifications()
        }
        switch action {
        case .none: break
        case .park:
            if recovery.phase == .paused { runtime.requestStop() } else { parkRuntime() }
        case .remind(let kind):
            parkRuntime(); monitor.notify(kind)
        case .reconcile(let target):
            if let live = runtime.target, live != target { parkRuntime() }
            guard !busy, !reconciling, !runtime.stopping else { return }
            let token = recovery.generation
            let next = packages(catalog, ids: recovery.desiredIDs)
            guard !next.isEmpty else { closeAll(); return }
            reconciling = true
            Task {
                defer { reconciling = false }
                guard !busy, valid(token, target), next == packages(catalog, ids: recovery.desiredIDs) else { return }
                if recovery.phase == .confirmed, runtime.active == next, runtime.isReady(target) {
                    let healthy = await runtime.refreshConnections()
                    guard recovery.accepts(token) else { return }
                    connectionFailures = healthy ? 0 : connectionFailures + 1
                    if connectionFailures < 3 { return }
                    parkRuntime()
                }
                do {
                    recovery.rechecking()
                    try await runtime.apply(next, target: target) { self.valid(token, target) }
                    guard valid(token, target), runtime.active == next else { throw EnvironmentChanged() }
                    recovery.confirmed(token); interruptions = 0; connectionFailures = 0
                } catch {
                    guard recovery.accepts(token) else { return }
                    if let failure = runtime.failure { pauseRecovery(failure); return }
                    if error is EnvironmentChanged || !valid(token, target) {
                        if !monitor.interactive { return }
                        parkRuntime()
                        if monitor.network != target.network || RecoveryMonitor.nodeState() != .ready(target.node) { return }
                        interruptions += 1
                        if interruptions >= 3 { pauseRecovery("多次恢复未能完成，请检查网络和节点后重试。") }
                        return
                    }
                    pauseRecovery(error.localizedDescription)
                }
            }
        }
    }
}
