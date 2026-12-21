import DeviceActivity
import Foundation
import ManagedSettings

final class DeviceActivityMonitorExtension: DeviceActivityMonitor {
    override func intervalDidStart(for activity: DeviceActivityName) {
        super.intervalDidStart(for: activity)
        guard let descriptor = MonitorDescriptor.parse(activity) else { return }
        switch descriptor {
        case let .lockdown(sessionID):
            SharedConfiguration.loadTimedLockdowns().first { $0.id == sessionID }?.reconcile(at: trustedNow())
        case let .window(ruleID, windowID):
            guard let rule = enabledRule(id: ruleID),
                  let window = rule.windows.first(where: { $0.id == windowID }),
                  window.isActive(at: Date())
            else { return }
            EnforcementEngine.apply(rule, to: ManagedSettingsStore(named: descriptor.storeName))
            SharedConfiguration.recordShieldedWindowStore(descriptor)
        case let .allowance(ruleID):
            // The interval starts at the grant's opening. A callback that
            // arrives before it (or for a cancelled grant) changes nothing:
            // the shield stays until a later callback or the app finds the
            // grant open. Opening late is acceptable; opening early is not.
            guard SharedConfiguration.activeTimeAllowance(for: ruleID) != nil,
                  let rule = enabledRule(id: ruleID) else { return }
            // A usage threshold reached during the wait shielded the group;
            // suspending clears that store, so its end must restore it.
            if rule.usageLimitEnabled, EnforcementEngine.usageShieldIsConfigured(ruleID: ruleID) {
                SharedConfiguration.markUsageShieldForRestore(ruleID: ruleID)
            }
            EnforcementEngine.suspend(rule)
        case let .localPass(kind, id):
            // The interval may reach back before the pass started (Screen
            // Time's 15-minute minimum); only a running pass lifts anything.
            guard let pass = SharedConfiguration.localPassLedger(kind).active(id: id),
                  pass.isActive(at: Date()) else { return }
            for rule in RuleScheduler.localPassSuspensions(passes: [pass], rules: SharedConfiguration.loadRules()
                .filter { !SharedConfiguration.groupsOffThisDevice.contains($0.id) }, now: Date()) {
                if rule.usageLimitEnabled, EnforcementEngine.usageShieldIsConfigured(ruleID: rule.id) {
                    SharedConfiguration.markLocalPassUsageRestore(ruleID: rule.id)
                }
                EnforcementEngine.suspend(rule)
            }
        case .usage, .usageBatch:
            break
        }
    }

    override func intervalDidEnd(for activity: DeviceActivityName) {
        super.intervalDidEnd(for: activity)
        guard let descriptor = MonitorDescriptor.parse(activity) else { return }
        switch descriptor {
        case let .lockdown(sessionID):
            // Delayed callbacks from stopMonitoring — or an early end caused by
            // advancing the wall clock — must not release an active commitment.
            let now = trustedNow()
            if let session = SharedConfiguration.loadTimedLockdowns().first(where: { $0.id == sessionID }) {
                session.reconcile(at: now)
                if session.isActive(at: now) {
                    rescheduleLockdownMonitor(session, trustedNow: now)
                }
            }
        case .window, .usage:
            EnforcementEngine.clear(storeNamed: descriptor.storeName)
        case let .allowance(ruleID):
            endAllowance(ruleID: ruleID)
        case let .localPass(kind, id):
            endLocalPass(kind: kind, id: id)
        case .usageBatch:
            for rule in SharedConfiguration.loadRules() {
                EnforcementEngine.clear(storeNamed: MonitorDescriptor.usage(ruleID: rule.id).storeName)
            }
        }
    }

    /// Only sent for intervals padded to Screen Time's 15-minute minimum
    /// (`RuleScheduler.windowPadding`, `allowanceSchedule`): the real end.
    override func intervalWillEndWarning(for activity: DeviceActivityName) {
        super.intervalWillEndWarning(for: activity)
        guard let descriptor = MonitorDescriptor.parse(activity) else { return }
        switch descriptor {
        case let .allowance(ruleID):
            endAllowance(ruleID: ruleID)
        case let .window(ruleID, windowID):
            // An early callback must not lift a block still running; the
            // interval's own end then clears it.
            if let window = enabledRule(id: ruleID)?.windows.first(where: { $0.id == windowID }),
               window.isActive(at: Date()) { return }
            EnforcementEngine.clear(storeNamed: descriptor.storeName)
        default: break
        }
    }

    override func eventDidReachThreshold(
        _ event: DeviceActivityEvent.Name,
        activity: DeviceActivityName
    ) {
        super.eventDidReachThreshold(event, activity: activity)
        guard let descriptor = MonitorDescriptor.parse(activity) else { return }
        let ruleID = event.executiveDysfunctionRuleID ?? descriptor.ruleID
        guard let ruleID,
              let rule = enabledRule(id: ruleID),
              rule.usageLimitEnabled
        else { return }
        if SharedConfiguration.isLocallyPaused(rule) {
            SharedConfiguration.markLocalPassUsageRestore(ruleID: ruleID)
            // Temporary access open under the pass may outlast it.
            SharedConfiguration.markUsageShieldForRestore(ruleID: ruleID)
            EnforcementEngine.clear(storeNamed: MonitorDescriptor.usage(ruleID: ruleID).storeName)
            return
        }
        if SharedConfiguration.activeTimeAllowance(for: ruleID) != nil {
            SharedConfiguration.markUsageShieldForRestore(ruleID: ruleID)
            EnforcementEngine.clear(storeNamed: MonitorDescriptor.usage(ruleID: ruleID).storeName)
            return
        }
        EnforcementEngine.apply(
            rule,
            to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: ruleID).storeName)
        )
    }

    private func trustedNow() -> Date {
        let defaults = UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard
        ClockTamperGuard.shared.installIfNeeded(defaults: defaults)
        return ClockTamperGuard.shared.conservativeNow()
    }

    private func rescheduleLockdownMonitor(_ session: TimedLockdownSession, trustedNow: Date) {
        let wallNow = Date()
        let remaining = max(15 * 60, session.endsAt.timeIntervalSince(trustedNow))
        let calendar = Calendar.current
        let components: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        let schedule = DeviceActivitySchedule(
            intervalStart: calendar.dateComponents(components, from: wallNow),
            intervalEnd: calendar.dateComponents(components, from: wallNow.addingTimeInterval(remaining)),
            repeats: false
        )
        try? DeviceActivityCenter().startMonitoring(
            MonitorDescriptor.lockdown(sessionID: session.id).activityName,
            during: schedule
        )
    }

    /// A group left off this device is never shielded here, even by a callback
    /// queued before it was removed.
    private func enabledRule(id: UUID) -> BlockingRule? {
        guard !SharedConfiguration.groupsOffThisDevice.contains(id) else { return nil }
        return SharedConfiguration.loadRules().first { $0.id == id && $0.isEnabled }
    }

    /// A hall pass's or peek's end, with the app closed. A late or early
    /// callback (stopMonitoring during a rebuild) changes nothing unless this
    /// very pass is due: ending early would only block sooner, but a newer
    /// pass must never be cut short by an older pass's callback. Peeks on
    /// other groups keep running: each has its own monitor.
    private func endLocalPass(kind: LocalPassKind, id: UUID) {
        let ledger = SharedConfiguration.localPassLedger(kind)
        let now = Date()
        guard let pass = ledger.active(id: id),
              now.timeIntervalSince1970 >= pass.boundedEnd.timeIntervalSince1970.rounded(.down) else { return }
        ledger.end(id: id)
        for rule in SharedConfiguration.loadRules() where pass.ruleIDs.contains(rule.id) {
            // Another running pass (the hall pass, say) still pauses it.
            guard let enabled = enabledRule(id: rule.id), !SharedConfiguration.isLocallyPaused(enabled, at: now) else { continue }
            let restore = RuleScheduler.localPassRestoration(pass: pass, rule: enabled, now: now)
            for windowID in restore.windowIDs {
                let descriptor = MonitorDescriptor.window(ruleID: enabled.id, windowID: windowID)
                EnforcementEngine.apply(enabled, to: ManagedSettingsStore(named: descriptor.storeName))
                SharedConfiguration.recordShieldedWindowStore(descriptor)
            }
            if restore.usage {
                EnforcementEngine.apply(enabled, to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: enabled.id).storeName))
            }
        }
    }

    private func endAllowance(ruleID: UUID) {
        var allowances = SharedConfiguration.loadRuleTimeAllowances()
        // An older interval can finish after this rule's pause was extended.
        // Its delayed callback must not cancel the newer authorization.
        guard let allowance = allowances[ruleID], allowance.isDueForMonitorEnd(at: Date()) else { return }
        allowances.removeValue(forKey: ruleID)
        SharedConfiguration.saveRuleTimeAllowances(allowances)
        guard let rule = enabledRule(id: ruleID) else { return }

        for window in rule.windows where window.isActive(at: Date()) {
            let descriptor = MonitorDescriptor.window(ruleID: ruleID, windowID: window.id)
            EnforcementEngine.apply(rule, to: ManagedSettingsStore(named: descriptor.storeName))
            SharedConfiguration.recordShieldedWindowStore(descriptor)
        }
        if allowance.restoreUsageShield && rule.usageLimitEnabled {
            EnforcementEngine.apply(
                rule,
                to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: ruleID).storeName)
            )
        }
    }
}
