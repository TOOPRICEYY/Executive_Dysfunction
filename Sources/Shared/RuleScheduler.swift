import DeviceActivity
import Foundation
import ManagedSettings

struct RuleScheduler {
    static let maximumConcurrentActivities = 20
    private let center = DeviceActivityCenter()

    func unmonitoredLockdowns(at now: Date) -> Set<UUID> {
        let registered = Set(center.activities)
        return Set(SharedConfiguration.loadTimedLockdowns().filter {
            $0.isActive(at: now) && !registered.contains(MonitorDescriptor.lockdown(sessionID: $0.id).activityName)
        }.map(\.id))
    }

    /// Register an independent expiry before applying any shields. The OS can
    /// reject capacity/intervals, so never report a commitment as active first.
    func startLockdown(_ session: TimedLockdownSession) throws {
        var sessions = SharedConfiguration.loadTimedLockdowns()
        guard Self.estimatedStoreCount(rules: SharedConfiguration.loadRules(),
                                      sessions: sessions + [session], at: session.startedAt) <= 50 else {
            throw NSError(domain: "Holdfast.Lockdown", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Screen Time's 50-store budget would be exceeded. Select fewer groups or combine time blocks before starting lockdown."
            ])
        }
        sessions.append(session)
        try SharedConfiguration.saveTimedLockdowns(sessions)
        do {
            // A lockdown longer than Screen Time's one-week limit registers
            // its first segment; the monitor extension chains the rest.
            guard let segment = session.monitorChain.registrationSegment(at: session.startedAt) else {
                throw NSError(domain: "Holdfast.Lockdown", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "This lockdown has already ended."
                ])
            }
            try center.startMonitoring(
                MonitorDescriptor.lockdown(sessionID: session.id).activityName,
                during: Self.lockdownSchedule(segment)
            )
            session.reconcile(at: session.startedAt)
        } catch {
            session.clear()
            try? SharedConfiguration.saveTimedLockdowns(sessions.filter { $0.id != session.id })
            throw error
        }
    }

    /// Include saved schedule stores as well as both immutable and current
    /// target stores, so a large selection cannot silently exhaust Screen Time.
    static func estimatedStoreCount(rules: [BlockingRule], sessions: [TimedLockdownSession], at now: Date) -> Int {
        1 + rules.reduce(0) { $0 + $1.windows.count + ($1.usageLimitEnabled ? 1 : 0) }
            + sessions.filter { $0.isActive(at: now) }.reduce(0) { $0 + $1.rules.count * 2 }
    }

    /// Active lockdowns that already occupy Screen Time stores on this
    /// device: those with a registered monitor, and those still shielding
    /// after their monitor could not be re-registered (kept on the
    /// fail-closed path). Every one counts toward the store budget before any
    /// incoming lockdown is admitted, whatever order the sessions are in.
    static func lockdownsHoldingStores(
        _ sessions: [TimedLockdownSession], at now: Date,
        isRegistered: (TimedLockdownSession) -> Bool,
        holdsShields: (TimedLockdownSession) -> Bool
    ) -> [TimedLockdownSession] {
        sessions.filter { $0.isActive(at: now) && (isRegistered($0) || holdsShields($0)) }
    }

    func endLockdown(_ session: TimedLockdownSession) throws {
        try SharedConfiguration.saveTimedLockdowns(SharedConfiguration.loadTimedLockdowns().filter { $0.id != session.id })
        center.stopMonitoring([MonitorDescriptor.lockdown(sessionID: session.id).activityName])
        session.clear()
    }

    /// One non-repeating segment of a lockdown's monitor chain, in absolute
    /// components. Also used by the monitor extension to continue the chain.
    static func lockdownSchedule(_ segment: DateInterval) -> DeviceActivitySchedule {
        DeviceActivitySchedule(
            intervalStart: absoluteComponents(segment.start),
            intervalEnd: absoluteComponents(segment.end),
            repeats: false
        )
    }

    /// An instant as schedule components that carry their time zone, so a
    /// later time-zone change cannot move it. Without `timeZone` Screen Time
    /// reads the components in whatever zone is current when it evaluates
    /// them, which stretches a pause or shifts a lockdown's end. Recurring
    /// time blocks are deliberately local and do not use this.
    static func absoluteComponents(_ date: Date, timeZone: TimeZone = .current) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        components.calendar = calendar
        components.timeZone = timeZone
        return components
    }

    static func requiredActivityCount(for rules: [BlockingRule]) -> Int {
        let enabled = rules.filter(\.isEnabled)
        let enabledIDs = Set(enabled.map(\.id))
        let now = Date()
        let windowCount = enabled.reduce(0) { $0 + $1.windows.count }
        let allowanceCount = SharedConfiguration.loadRuleTimeAllowances().values.filter { allowance in
            allowance.isActive(at: now) && enabledIDs.contains(allowance.ruleID)
        }.count
        return windowCount + (enabled.contains(where: \.usageLimitEnabled) ? 1 : 0) + allowanceCount
            // One monitor per running lockdown, however long: a chained
            // lockdown reuses its one name for every segment.
            + SharedConfiguration.loadTimedLockdowns().filter { $0.isActive(at: now) }.count
            + SharedConfiguration.runningLocalPasses(at: now).count
    }

    func rebuildMonitoring(for rules: [BlockingRule]) -> [String] {
        rebuildMonitoringReport(for: rules).errors
    }

    /// `unmonitoredRuleIDs`: enabled groups with at least one time block that
    /// has no Screen Time monitor (over budget, or refused by the system).
    /// Such a block is never shielded, so the group must not be shown as
    /// blocking.
    func rebuildMonitoringReport(
        for rules: [BlockingRule],
        appDefault: LockdownConfiguration = SharedConfiguration.loadLockdownConfiguration(),
        lockdownNow: Date = Date()
    ) -> (errors: [String], unmonitoredRuleIDs: Set<UUID>) {
        var errors: [String] = []
        let now = Date()
        let sessions = SharedConfiguration.loadTimedLockdowns()
        var preserved: Set<DeviceActivityName> = []
        let registeredLockdowns = Set(center.activities)
        var admittedSessions = Self.lockdownsHoldingStores(
            sessions, at: lockdownNow,
            isRegistered: { registeredLockdowns.contains(MonitorDescriptor.lockdown(sessionID: $0.id).activityName) },
            holdsShields: { $0.hasAppliedShields }
        )
        for session in sessions {
            let name = MonitorDescriptor.lockdown(sessionID: session.id).activityName
            if session.isActive(at: lockdownNow) {
                do {
                    if !registeredLockdowns.contains(name) {
                        // An oversized incoming session must not clear smaller
                        // lockdowns that this device is already enforcing. A
                        // session already holding shields here is counted
                        // already and is never dropped by this check.
                        let alreadyCounted = admittedSessions.contains { $0.id == session.id }
                        guard alreadyCounted
                            || Self.estimatedStoreCount(rules: rules, sessions: admittedSessions + [session], at: lockdownNow) <= 50 else {
                            throw NSError(domain: "Holdfast.Lockdown", code: 2, userInfo: [NSLocalizedDescriptionKey:
                                "A shared lockdown exceeds this device's Screen Time store budget. Existing monitored lockdowns remain active."])
                        }
                        // A missing segment (a broken chain, or a session
                        // that arrived by sync) is registered from now. A
                        // registered one is left alone: never shortened.
                        guard let segment = session.monitorChain.registrationSegment(at: lockdownNow) else { continue }
                        try center.startMonitoring(name, during: Self.lockdownSchedule(segment))
                        if !alreadyCounted { admittedSessions.append(session) }
                    }
                    preserved.insert(name)
                    session.reconcile(at: lockdownNow)
                } catch {
                    // Fail closed: a lockdown already shielding this device
                    // keeps its shields until trusted time passes its end
                    // (this reconciliation clears it then, or the next one
                    // registers the missing segment). One never admitted here
                    // applies nothing. Keep the persisted intent for a retry.
                    switch LockdownMonitorChain.onRegistrationFailure(shieldsApplied: session.hasAppliedShields) {
                    case .keepShields:
                        session.reconcile(at: lockdownNow)
                        errors.append("Lockdown stays in force, but Screen Time could not schedule its next check: \(error.localizedDescription)")
                    case .applyNothing:
                        session.clear()
                        errors.append("Lockdown could not be restored: \(error.localizedDescription)")
                    }
                }
            } else {
                session.clear()
            }
        }
        try? SharedConfiguration.saveTimedLockdowns(sessions.filter { $0.endsAt > lockdownNow })
        let registeredActivities = center.activities
        let existing = registeredActivities.filter {
            $0.rawValue.hasPrefix(SharedConfiguration.managedActivityPrefix) && !preserved.contains($0)
        }
        let occupiedActivityCount = registeredActivities.count - existing.count
        center.stopMonitoring(existing)
        existing.forEach { activity in
            EnforcementEngine.clear(storeNamed: ManagedSettingsStore.Name(activity.rawValue))
        }

        let enabledRules = rules.filter(\.isEnabled)
        let enabledRuleIDs = Set(enabledRules.map(\.id))
        let usageRules = enabledRules.filter(\.usageLimitEnabled)
        var storedAllowances = SharedConfiguration.loadRuleTimeAllowances()
        let allowances = storedAllowances.values.filter { allowance in
            allowance.isActive(at: now) && enabledRuleIDs.contains(allowance.ruleID)
        }.sorted {
            $0.expiresAt == $1.expiresAt
                ? $0.ruleID.uuidString < $1.ruleID.uuidString
                : $0.expiresAt < $1.expiresAt
        }
        let windowJobs = enabledRules.flatMap { rule in
            rule.windows.map { (rule: rule, window: $0) }
        }
        // A running hall pass or peek needs one monitor for its end, ahead of
        // allowances: it was only granted with a slot free.
        let localPasses = SharedConfiguration.runningLocalPasses(at: now)
        let capacity = ActivityMonitorCapacityPlan(
            maximumActivities: Self.maximumConcurrentActivities,
            occupiedActivities: occupiedActivityCount,
            allowanceCount: localPasses.count + allowances.count,
            needsUsageActivity: !usageRules.isEmpty,
            windowCount: windowJobs.count
        )
        let localPassSlots = min(localPasses.count, capacity.scheduledAllowanceCount)
        var admittedLocalPasses: [LocalPass] = []
        for (index, pass) in localPasses.enumerated() {
            do {
                guard index < localPassSlots else {
                    throw NSError(domain: "Holdfast.LocalPass", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "No Screen Time monitor slot is free for its end."])
                }
                let interval = Self.localPassMonitorInterval(for: pass, now: now)
                try center.startMonitoring(
                    MonitorDescriptor.localPass(kind: pass.kind, id: pass.id).activityName,
                    during: DeviceActivitySchedule(intervalStart: Self.absoluteComponents(interval.start),
                                                   intervalEnd: Self.absoluteComponents(interval.end), repeats: false)
                )
                admittedLocalPasses.append(pass)
            } catch {
                // Never leave shields off without the callback that restores
                // them: end the pass and put its usage shields back now.
                SharedConfiguration.localPassLedger(pass.kind).end(id: pass.id)
                for rule in enabledRules where rule.usageLimitEnabled && pass.restoreUsageRuleIDs.contains(rule.id) {
                    EnforcementEngine.apply(rule, to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: rule.id).storeName))
                }
                errors.append("The \(pass.kind.title.lowercased()) was ended because Screen Time could not schedule its end: \(error.localizedDescription)")
            }
        }
        let allowanceSlots = capacity.scheduledAllowanceCount - localPassSlots
        let scheduledAllowances = Array(allowances.prefix(allowanceSlots))
        let unscheduledAllowances = Array(allowances.dropFirst(allowanceSlots))

        if !unscheduledAllowances.isEmpty {
            for allowance in unscheduledAllowances {
                storedAllowances.removeValue(forKey: allowance.ruleID)
            }
            SharedConfiguration.saveRuleTimeAllowances(storedAllowances)
            for allowance in unscheduledAllowances where allowance.restoreUsageShield {
                if let rule = enabledRules.first(where: { $0.id == allowance.ruleID && $0.usageLimitEnabled }) {
                    EnforcementEngine.apply(
                        rule,
                        to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: rule.id).storeName)
                    )
                }
            }
            errors.append(
                "\(unscheduledAllowances.count) temporary pause(s) were cancelled because Screen Time could not reserve an expiry monitor. Protection was restored immediately."
            )
        }

        // Locked and Retreat groups first, by strictness; unlocked last. A
        // cheap unlocked group can no longer crowd a locked one out.
        let budgetJobs = windowJobs.map { job in
            MonitorBudget.Job(ruleID: job.rule.id, windowID: job.window.id,
                              priority: MonitorPriority(job.rule.lockdownPolicy.configuration(appDefault: appDefault)))
        }
        let allocation = MonitorBudget.allocate(budgetJobs, capacity: capacity.scheduledWindowCount)
        var unmonitoredRuleIDs = allocation.unmonitoredRuleIDs
        let scheduledJobs = allocation.scheduled.compactMap { slot in
            windowJobs.first { $0.rule.id == slot.ruleID && $0.window.id == slot.windowID }
        }
        var monitoredWindowIDs: Set<UUID> = []
        for job in scheduledJobs {
            let descriptor = MonitorDescriptor.window(
                ruleID: job.rule.id,
                windowID: job.window.id
            )
            do {
                try center.startMonitoring(
                    descriptor.activityName,
                    during: schedule(for: job.window)
                )
                monitoredWindowIDs.insert(job.window.id)
            } catch {
                unmonitoredRuleIDs.insert(job.rule.id)
                errors.append(monitoringError(for: job.rule.name, error: error))
            }
        }

        if capacity.skippedWindowCount > 0 {
            errors.append(
                "Screen Time allows at most \(Self.maximumConcurrentActivities) concurrent monitors. "
                + "The consolidated configuration needs \(windowJobs.count + allowances.count + (usageRules.isEmpty ? 0 : 1)); "
                + "\(capacity.skippedWindowCount) time block(s) could not be scheduled. Remove or combine time blocks."
            )
        }

        if capacity.schedulesUsage {
            do {
                try startUsageMonitor(for: usageRules)
            } catch {
                errors.append(monitoringError(for: "Daily usage limits", error: error))
            }
        } else if !usageRules.isEmpty {
            errors.append("Daily usage limits could not be scheduled because all Screen Time monitor slots are in use.")
        }


        let admittedAllowances = Self.registerAllowances(
            scheduledAllowances,
            startMonitoring: { allowance in
                let descriptor = MonitorDescriptor.allowance(ruleID: allowance.ruleID)
                try center.startMonitoring(
                    descriptor.activityName,
                    during: allowanceSchedule(for: allowance, now: now)
                )
            },
            cancel: { allowance, error in
                // Capacity is only an estimate; Screen Time can still reject
                // a short interval or fail at runtime. Do not suspend a rule
                // unless its expiry callback has actually been registered.
                var current = SharedConfiguration.loadRuleTimeAllowances()
                current.removeValue(forKey: allowance.ruleID)
                SharedConfiguration.saveRuleTimeAllowances(current)
                if allowance.restoreUsageShield,
                   let rule = enabledRules.first(where: { $0.id == allowance.ruleID && $0.usageLimitEnabled }) {
                    EnforcementEngine.apply(rule, to: ManagedSettingsStore(
                        named: MonitorDescriptor.usage(ruleID: rule.id).storeName
                    ))
                }
                let name = enabledRules.first(where: { $0.id == allowance.ruleID })?.name ?? "Time allowance"
                errors.append(monitoringError(for: name, error: error))
                errors.append("The temporary pause for \(name) was cancelled because its expiry could not be scheduled.")
            }
        )

        // Clear threshold shields from both the new shared monitor and legacy
        // one-monitor-per-rule builds before today's events are registered.
        for rule in rules {
            if !rule.usageLimitEnabled || !rule.isEnabled {
                EnforcementEngine.clear(storeNamed: MonitorDescriptor.usage(ruleID: rule.id).storeName)
            }
        }

        // Only an open grant lifts the shield here. A pending one keeps its
        // shields; its monitor's intervalDidStart lifts them at the opening.
        for allowance in admittedAllowances where allowance.isOpen(at: now) {
            if let rule = enabledRules.first(where: { $0.id == allowance.ruleID }) {
                EnforcementEngine.suspend(rule)
            }
        }
        // A hall pass or peek whose end is scheduled lifts its groups' time
        // block and usage shields (never a lockdown's own store).
        for rule in Self.localPassSuspensions(passes: admittedLocalPasses, rules: enabledRules, now: now) {
            EnforcementEngine.suspend(rule)
        }

        reconcileScheduledWindows(rules: rules, monitoredWindowIDs: monitoredWindowIDs)
        return (errors, unmonitoredRuleIDs)
    }

    /// Registration, not the capacity estimate, authorizes suspension. The
    /// callbacks make OS registration failures reproducible without Screen Time.
    static func registerAllowances(
        _ allowances: [RuleTimeAllowance],
        startMonitoring: (RuleTimeAllowance) throws -> Void,
        cancel: (RuleTimeAllowance, Error) -> Void
    ) -> [RuleTimeAllowance] {
        allowances.filter { allowance in
            do {
                try startMonitoring(allowance)
                return true
            } catch {
                cancel(allowance, error)
                return false
            }
        }
    }

    func reconcileScheduledWindows(
        rules: [BlockingRule],
        monitoredWindowIDs: Set<UUID>,
        now: Date = Date()
    ) {
        var shielded: Set<String> = []
        for rule in rules {
            let isSuspended = SharedConfiguration.activeTimeAllowance(for: rule.id, at: now) != nil
                || SharedConfiguration.isLocallyPaused(rule, at: now)
            for window in rule.windows {
                let descriptor = MonitorDescriptor.window(
                    ruleID: rule.id,
                    windowID: window.id
                )
                let store = ManagedSettingsStore(named: descriptor.storeName)
                if Self.shouldShieldWindow(
                    rule: rule,
                    window: window,
                    hasMonitor: monitoredWindowIDs.contains(window.id),
                    isSuspended: isSuspended,
                    now: now
                ) {
                    EnforcementEngine.apply(rule, to: store)
                    shielded.insert(descriptor.activityName.rawValue)
                } else {
                    store.clearAllSettings()
                }
            }
        }

        // Shields written under an earlier configuration keep their store even
        // after the window that justified them is gone, and no monitor remains
        // to lift them. Without this the block simply never releases.
        for orphan in SharedConfiguration.shieldedWindowStoreNames.subtracting(shielded) {
            EnforcementEngine.clear(storeNamed: ManagedSettingsStore.Name(orphan))
        }
        SharedConfiguration.shieldedWindowStoreNames = shielded
    }

    /// A time block is only shielded when Screen Time actually accepted a
    /// monitor for it. `intervalDidEnd` on that monitor is the only thing that
    /// lifts the shield, so shielding a window that exceeded the monitor budget
    /// would hold the block past its end time until the app was next opened --
    /// a block that outstays its schedule is worse than one that never starts.
    static func shouldShieldWindow(
        rule: BlockingRule,
        window: TimeWindow,
        hasMonitor: Bool,
        isSuspended: Bool,
        now: Date
    ) -> Bool {
        rule.isEnabled
            && hasMonitor
            && !isSuspended
            && window.isActive(at: now)
    }

    private func schedule(for window: TimeWindow) -> DeviceActivitySchedule {
        let start = Self.deviceActivityBoundary(
            minutes: window.startMinutes,
            isEnd: false
        )
        let end = Self.deviceActivityBoundary(
            minutes: window.endMinutes,
            isEnd: true
        )

        return DeviceActivitySchedule(intervalStart: start, intervalEnd: end, repeats: true)
    }

    /// Cloud schedules use 1440 to represent the portable end-of-day boundary.
    /// `DateComponents(hour: 24)` is not a valid DeviceActivity boundary and
    /// causes Screen Time to reject an otherwise valid all-day blocking group.
    /// Preserve the model boundary while mapping it to the final representable
    /// instant of the local day for the iOS monitoring API.
    static func deviceActivityBoundary(minutes: Int, isEnd: Bool) -> DateComponents {
        if isEnd, minutes >= 1_440 {
            return DateComponents(hour: 23, minute: 59, second: 59)
        }
        let normalized = max(0, min(1_439, minutes))
        return DateComponents(
            hour: normalized / 60,
            minute: normalized % 60,
            second: 0
        )
    }

    /// The allowance monitor runs from the grant's opening to its end, so
    /// Screen Time itself lifts the shield at the opening (intervalDidStart)
    /// and restores it at the end (intervalDidEnd) without the app.
    private func allowanceSchedule(for allowance: RuleTimeAllowance, now: Date) -> DeviceActivitySchedule {
        let interval = Self.allowanceInterval(for: allowance, now: now)
        return DeviceActivitySchedule(intervalStart: Self.absoluteComponents(interval.start),
                                      intervalEnd: Self.absoluteComponents(interval.end), repeats: false)
    }

    /// Why a new hall pass or peek cannot start for want of a Screen Time
    /// monitor for its end (each running pass, every peek included, holds
    /// one of iOS's 20), or nil when one is free. `required` counts what is
    /// already scheduled, running passes included.
    static func localPassSlotRefusal(required: Int, kind: LocalPassKind, runningPeeks: Int) -> String? {
        guard required + 1 > maximumConcurrentActivities else { return nil }
        let limit = "iOS allows \(maximumConcurrentActivities) Screen Time monitors"
        if kind == .peek, runningPeeks > 0 {
            return "No Screen Time monitor is free for another peek's end (\(limit), and each running peek holds one). Wait for a running peek to end, or remove or combine a time block."
        }
        return "No Screen Time monitor slot is free for the \(kind.title.lowercased())'s end (\(limit)). Remove or combine a time block first."
    }

    /// The monitor for a hall pass's or peek's end. The end is exact; the
    /// start reaches back so the interval is never shorter than the 15
    /// minutes Screen Time is documented to require (a peek can be shorter).
    static let minimumMonitorInterval: TimeInterval = 15 * 60

    static func localPassMonitorInterval(for pass: LocalPass, now: Date) -> DateInterval {
        let end = max(now, pass.boundedEnd)
        return DateInterval(start: min(now, end.addingTimeInterval(-minimumMonitorInterval)), end: end)
    }

    /// The enabled rules a running pass suspends: in the pass, and still
    /// allowing hall passes and peeks.
    static func localPassSuspensions(passes: [LocalPass], rules: [BlockingRule], now: Date) -> [BlockingRule] {
        rules.filter { rule in
            rule.isEnabled && rule.lockdownPolicy.effectiveAllowsHallPasses
                && passes.contains { $0.isActive(at: now) && $0.ruleIDs.contains(rule.id) }
        }
    }

    /// What a pass's end puts back for one rule: the time blocks active now
    /// and, when its usage shield was up, the usage store. Pure, for tests.
    static func localPassRestoration(
        pass: LocalPass,
        rule: BlockingRule,
        now: Date
    ) -> (windowIDs: [UUID], usage: Bool) {
        guard rule.isEnabled, pass.ruleIDs.contains(rule.id) else { return ([], false) }
        return (rule.windows.filter { $0.isActive(at: now) }.map(\.id),
                rule.usageLimitEnabled && pass.restoreUsageRuleIDs.contains(rule.id))
    }

    /// Never starts before the grant opens. `opensAt` is already a whole
    /// second, so second-precision components cannot move it earlier.
    static func allowanceInterval(for allowance: RuleTimeAllowance, now: Date) -> DateInterval {
        let start = max(now, allowance.opensAt ?? now)
        return DateInterval(start: start, end: max(start, allowance.expiresAt))
    }

    private func startUsageMonitor(for rules: [BlockingRule]) throws {
        var start = DateComponents()
        start.hour = 0
        start.minute = 0
        var end = DateComponents()
        end.hour = 23
        end.minute = 59

        let schedule = DeviceActivitySchedule(intervalStart: start, intervalEnd: end, repeats: true)
        var events: [DeviceActivityEvent.Name: DeviceActivityEvent] = [:]
        for rule in rules {
            let selection = rule.selection
            events[.executiveDysfunctionThreshold(ruleID: rule.id)] = DeviceActivityEvent(
                applications: selection.applicationTokens,
                categories: selection.categoryTokens,
                webDomains: selection.webDomainTokens,
                threshold: DateComponents(minute: max(1, rule.dailyUsageLimitMinutes)),
                includesPastActivity: true
            )
        }
        try center.startMonitoring(
            MonitorDescriptor.usageBatch.activityName,
            during: schedule,
            events: events
        )
    }

    private func monitoringError(for label: String, error: Error) -> String {
        let description = error.localizedDescription
        if description.localizedCaseInsensitiveContains("excessive") {
            return "\(label): Screen Time's monitor limit was reached. Remove or combine time blocks, then sync again."
        }
        return "\(label): \(description)"
    }
}
