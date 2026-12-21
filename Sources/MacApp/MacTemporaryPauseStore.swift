import Foundation

/// The Mac's record of locally authorized temporary pauses.
///
/// Local enforcement replica of pauses authorized here or received via iCloud.
///
/// The escalation rules are shared with iOS through `TimeAllowancePolicy`, so
/// the second pause in a session costs the same doubled passage on both
/// platforms.
enum MacTemporaryPauseStore {
    static let defaultsKey = "desktop-enforcement.temporary-pauses.v1"

    enum GrantError: Error, Equatable {
        case notPermitted
        case exceedsSessionMaximum(maximumMinutes: Int)
        /// The new minutes' wait would end after the scheduled access does.
        case alreadyScheduled(endsAt: Date)
        /// A batch add-on that no longer fits (the anchor ended, or no time
        /// is left in the group's own session).
        case addOnUnavailable

        var message: String {
            switch self {
            case .notPermitted:
                "This Blocking Group's security policy does not allow temporary access."
            case let .exceedsSessionMaximum(maximumMinutes):
                "This pause would exceed the group's configured maximum of \(TimeAllowancePolicy.describeMaximum(minutes: maximumMinutes)) for the current session."
            case let .alreadyScheduled(endsAt):
                "Access is already scheduled. Request more after it ends at \(endsAt.formatted(date: .omitted, time: .shortened))."
            case .addOnUnavailable:
                "This group can no longer be added: the access it would join has ended, or no time is left in its own session."
            }
        }
    }

    static func load(defaults: any KeyValueLedger) -> [UUID: RuleTimeAllowance] {
        guard let data = defaults.data(forKey: defaultsKey),
              let stored = try? JSONDecoder().decode([UUID: RuleTimeAllowance].self, from: data)
        else { return [:] }
        return stored
    }

    static func save(_ pauses: [UUID: RuleTimeAllowance], defaults: any KeyValueLedger) {
        if pauses.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(try? JSONEncoder().encode(pauses), forKey: defaultsKey)
        }
    }

    /// The live record, pending or open. Bookkeeping only (spend, passage
    /// growth, extensions); enforcement and display use `open`.
    static func active(
        for ruleID: UUID,
        at now: Date,
        defaults: any KeyValueLedger
    ) -> RuleTimeAllowance? {
        guard let pause = load(defaults: defaults)[ruleID], pause.expiresAt > now else { return nil }
        return pause
    }

    /// The pause whose access is open now.
    static func open(for ruleID: UUID, at now: Date, defaults: any KeyValueLedger) -> RuleTimeAllowance? {
        guard let pause = active(for: ruleID, at: now, defaults: defaults), pause.isOpen(at: now) else { return nil }
        return pause
    }

    /// What the published policy stamps onto its rules as `pausedUntil`. Only
    /// open pauses: a pending one is published separately (see
    /// `pendingIntervals`) so an older filter cannot open it early. Expired
    /// records are dropped rather than published, so a stale entry can never
    /// release a block.
    static func activeExpirations(at now: Date, defaults: any KeyValueLedger) -> [UUID: Date] {
        load(defaults: defaults)
            .filter { $0.value.isOpen(at: now) }
            .mapValues(\.expiresAt)
    }

    /// Granted pauses still inside their wait, as opening → end.
    static func pendingIntervals(at now: Date, defaults: any KeyValueLedger) -> [UUID: DateInterval] {
        load(defaults: defaults).compactMapValues { pause in
            guard pause.isPending(at: now), let opens = pause.opensAt else { return nil }
            return DateInterval(start: opens, end: pause.expiresAt)
        }
    }

    /// Rules whose granted pause has reached its opening and must be published
    /// again so the filter opens it. Driven by this store, not only by the
    /// pending openings already in the published policy: a pending pause that
    /// publication did not carry (rejected by a bound, or skipped for any
    /// other reason) would otherwise never open. A store pause counts once it
    /// is open here and the published rule holds no pause open; republishing
    /// stamps it as `pausedUntil`, after which it is no longer due. It can
    /// only open late (at the next 5-second tick), never before its opening.
    static func openedPausesNeedingPublication(
        stored: [UUID: RuleTimeAllowance],
        published: [DesktopEnforcementRule],
        at now: Date
    ) -> Set<UUID> {
        var due = Set(published.filter { ($0.pendingPauseOpensAt.map { $0 <= now }) ?? false }.map(\.id))
        let byID = Dictionary(published.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, pause) in stored where pause.opensAt != nil && pause.isOpen(at: now) {
            // Only a rule that can carry a pause at all, so a pause the
            // policy will never publish does not republish every tick.
            guard let rule = byID[id], rule.lockdown.allowsTimeExtensions,
                  rule.lockdown.effectiveMaximumTemporaryAccessMinutes > 0,
                  rule.activePauseEnd(at: now) == nil else { continue }
            due.insert(id)
        }
        return due
    }

    static func activeAuthorizationIDs(at now: Date, defaults: any KeyValueLedger) -> [UUID: String] {
        load(defaults: defaults).filter { $0.value.isOpen(at: now) }.mapValues { pause in
            // Granting an extension adds the same duration to expiry and spend,
            // so this origin remains stable throughout a contiguous session.
            String(pause.expiresAt.timeIntervalSince1970 - Double(pause.totalMinutesGranted) * 60)
        }
    }

    /// Removes records that have run out, so the session maximum resets once a
    /// pause ends rather than counting against the user forever.
    @discardableResult
    static func pruneExpired(at now: Date, defaults: any KeyValueLedger) -> Int {
        let stored = load(defaults: defaults)
        let live = stored.filter { $0.value.expiresAt > now }
        guard live.count != stored.count else { return 0 }
        save(live, defaults: defaults)
        return stored.count - live.count
    }

    static func availableDurations(
        for rule: DesktopEnforcementRule,
        at now: Date,
        defaults: any KeyValueLedger,
        otherDeviceMinutes: Int = 0
    ) -> [TemporaryAccessDuration] {
        guard rule.lockdown.allowsTimeExtensions else { return [] }
        let spent = (active(for: rule.id, at: now, defaults: defaults)?.totalMinutesGranted ?? 0)
            + max(0, otherDeviceMinutes)
        return TimeAllowancePolicy.offeredDurations(
            afterMinutes: spent,
            maximumMinutes: rule.lockdown.effectiveMaximumTemporaryAccessMinutes)
    }

    /// The passage a pause of `duration` costs: the one-hour passage below,
    /// twice that for longer than an hour.
    static func passageWordCount(
        for rule: DesktopEnforcementRule,
        duration: TemporaryAccessDuration,
        at now: Date,
        defaults: any KeyValueLedger,
        otherDeviceGrants: Int = 0
    ) -> Int {
        TimeAllowancePolicy.passageWordCount(
            oneHour: passageWordCount(for: rule, at: now, defaults: defaults, otherDeviceGrants: otherDeviceGrants),
            for: duration)
    }

    /// The passage this pause costs. The first in a session uses the rule's own
    /// length; every consecutive one doubles it.
    static func passageWordCount(
        for rule: DesktopEnforcementRule,
        at now: Date,
        defaults: any KeyValueLedger,
        otherDeviceGrants: Int = 0
    ) -> Int {
        let sessionWords = TimeAllowancePolicy.passageWordCount(
            base: rule.lockdown.effectiveTemporaryAccessPassageWordCount,
            incrementsAlreadyGranted: active(for: rule.id, at: now, defaults: defaults)?.grantCount ?? 0
        )
        if let days = rule.lockdown.temporaryAllowanceResetDays {
            // A grant taken on another device still cost a passage, so it
            // lengthens the next one here too.
            let local = TemporaryAllowanceBackoff.history(for: rule.id, defaults: defaults)
            let combined = TemporaryAllowanceBackoff.combined(
                local: local, otherDeviceGrants: otherDeviceGrants, resetDays: days, at: now)
            return TemporaryAllowanceBackoff.wordCount(base: rule.lockdown.effectiveTemporaryAccessPassageWordCount,
                history: combined, resetDays: days, at: now,
                sessionWordCount: sessionWords)
        }
        return sessionWords
    }

    static func grant(
        _ duration: TemporaryAccessDuration,
        for rule: DesktopEnforcementRule,
        at now: Date,
        defaults: any KeyValueLedger,
        otherDeviceMinutes: Int = 0,
        // A batch request opens every group after the longest wait among
        // them. Only ever lengthens this group's own wait.
        minimumWaitMinutes: Int = 0
    ) -> Result<RuleTimeAllowance, GrantError> {
        guard rule.lockdown.allowsTimeExtensions else { return .failure(.notPermitted) }

        let existing = active(for: rule.id, at: now, defaults: defaults)
        let localSpent = existing?.totalMinutesGranted ?? 0
        let spent = localSpent + max(0, otherDeviceMinutes)
        guard TimeAllowancePolicy.canGrant(
            duration,
            afterMinutes: spent,
            maximumMinutes: rule.lockdown.effectiveMaximumTemporaryAccessMinutes
        ) else {
            return .failure(.exceedsSessionMaximum(
                maximumMinutes: rule.lockdown.effectiveMaximumTemporaryAccessMinutes
            ))
        }

        // Extending adds to the end of the current pause rather than restarting
        // it, so repeated grants cannot quietly stretch past the maximum. The
        // group's wait keeps a fresh grant closed until it has elapsed.
        let timing = TimeAllowancePolicy.timing(
            existing: existing, duration: duration,
            waitMinutes: max(rule.lockdown.effectiveTemporaryAccessWaitMinutes, minimumWaitMinutes), now: now)
        guard case let .scheduled(opensAt, expiresAt) = timing else {
            if case let .refused(endsAt) = timing { return .failure(.alreadyScheduled(endsAt: endsAt)) }
            return .failure(.notPermitted)
        }
        let granted = RuleTimeAllowance(
            ruleID: rule.id,
            expiresAt: expiresAt,
            totalMinutesGranted: spent + duration.minutes,
            grantCount: (existing?.grantCount ?? 0) + 1,
            restoreUsageShield: existing?.restoreUsageShield ?? false,
            opensAt: opensAt > now ? opensAt : existing?.opensAt
        )
        var stored = load(defaults: defaults)
        stored[rule.id] = granted
        save(stored, defaults: defaults)
        if let days = rule.lockdown.temporaryAllowanceResetDays {
            TemporaryAllowanceBackoff.recordGrant(for: rule.id, resetDays: days, at: now, defaults: defaults)
        }
        return .success(granted)
    }

    /// Time left in the group's session maximum, counting what this Mac and
    /// the other devices already hold.
    static func remainingMinutes(
        for rule: DesktopEnforcementRule, at now: Date, defaults: any KeyValueLedger, otherDeviceMinutes: Int = 0
    ) -> Int {
        guard rule.lockdown.allowsTimeExtensions else { return 0 }
        let spent = (active(for: rule.id, at: now, defaults: defaults)?.totalMinutesGranted ?? 0) + max(0, otherDeviceMinutes)
        return max(0, rule.lockdown.effectiveMaximumTemporaryAccessMinutes - spent)
    }

    /// A batch add-on: the group joins an access already open on another
    /// group, with no challenge of its own, and ends when that one does
    /// (`until`), or earlier when its own session has less left. It opens at
    /// once (the caller has checked its wait is no longer than the one
    /// performed) and is recorded exactly as a first grant of that many
    /// minutes would be: its own session spend, one grant, its own backoff.
    /// A group that already has a live pause is refused, never extended.
    static func grantAddOn(
        until: Date,
        for rule: DesktopEnforcementRule,
        at now: Date,
        defaults: any KeyValueLedger,
        otherDeviceMinutes: Int = 0
    ) -> Result<RuleTimeAllowance, GrantError> {
        guard rule.lockdown.allowsTimeExtensions else { return .failure(.notPermitted) }
        if let existing = active(for: rule.id, at: now, defaults: defaults) {
            return .failure(.alreadyScheduled(endsAt: existing.expiresAt))
        }
        let budget = remainingMinutes(for: rule, at: now, defaults: defaults, otherDeviceMinutes: otherDeviceMinutes)
        let minutes = min(TemporaryAccessBatch.remainingMinutes(until: until, now: now), budget)
        guard minutes >= 1 else { return .failure(.addOnUnavailable) }
        let granted = RuleTimeAllowance(
            ruleID: rule.id,
            expiresAt: min(until, now.addingTimeInterval(TimeInterval(minutes) * 60)),
            totalMinutesGranted: max(0, otherDeviceMinutes) + minutes,
            grantCount: 1,
            restoreUsageShield: false
        )
        var stored = load(defaults: defaults)
        stored[rule.id] = granted
        save(stored, defaults: defaults)
        if let days = rule.lockdown.temporaryAllowanceResetDays {
            TemporaryAllowanceBackoff.recordGrant(for: rule.id, resetDays: days, at: now, defaults: defaults)
        }
        return .success(granted)
    }

    /// "Resume blocking" for block-page pauses. The helper owns those records
    /// and the app cannot delete them, so the policy says which are void.
    static let browserVoidKey = "desktop-enforcement.browser-pauses-void-before.v1"

    static func voidBrowserPauses(ruleID: UUID, at now: Date, defaults: any KeyValueLedger) {
        var stored = browserPausesVoidBefore(at: now, defaults: defaults)
        stored[ruleID] = now
        defaults.set(try? JSONEncoder().encode(stored), forKey: browserVoidKey)
    }

    /// Entries older than a day are dropped: no block-page pause lasts that long.
    static func browserPausesVoidBefore(at now: Date, defaults: any KeyValueLedger) -> [UUID: Date] {
        let stored = defaults.data(forKey: browserVoidKey).flatMap { try? JSONDecoder().decode([UUID: Date].self, from: $0) } ?? [:]
        return stored.filter { now < $0.value.addingTimeInterval(86_400) }
    }

    @discardableResult
    static func cancel(ruleID: UUID, defaults: any KeyValueLedger) -> Bool {
        var stored = load(defaults: defaults)
        guard stored.removeValue(forKey: ruleID) != nil else { return false }
        save(stored, defaults: defaults)
        return true
    }
}

/// Temporary access granted from the browser's block page is made by the
/// helper and enforced by the filter; the app only learns of it from the
/// filter's status. Without this, those grants never reached the person's
/// other devices: the iPhone kept blocking a group the Mac had just opened.
enum BrowserPauseSharing {
    struct Share: Equatable {
        let ruleID: UUID
        let minutesGranted: Int
        let endsAt: Date
        let eventID: UUID
    }

    /// The block-page grants to publish now: still running, not already
    /// published, and not ending earlier than an app pause this Mac already
    /// shares for the same group (that record must stay the latest). Per group
    /// only the grant ending last is shared.
    static func sharesToPublish(
        events: [BypassEvent],
        alreadyShared: Set<UUID>,
        appPauseEnds: [UUID: Date],
        at now: Date
    ) -> [Share] {
        var latest: [UUID: BypassEvent] = [:]
        for event in events where event.source == .browser
            && event.groupID != BypassEvent.allWebBlocksGroupID
            && event.expiresAt > now
            && event.grantedAt <= now.addingTimeInterval(5)
            && event.grantedMinutes > 0
            && !alreadyShared.contains(event.id) {
            if let current = latest[event.groupID], current.expiresAt >= event.expiresAt { continue }
            latest[event.groupID] = event
        }
        return latest.values.compactMap { event in
            if let appEnd = appPauseEnds[event.groupID], appEnd >= event.expiresAt { return nil }
            return Share(ruleID: event.groupID, minutesGranted: event.grantedMinutes,
                         endsAt: event.expiresAt, eventID: event.id)
        }
        .sorted { $0.ruleID.uuidString < $1.ruleID.uuidString }
    }
}
