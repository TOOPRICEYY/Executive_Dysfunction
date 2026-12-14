import Foundation

/// A deliberately partial presentation DTO. Updates merge into the native
/// group, preserving budgets, categories, other-platform targets, and tokens.
struct SharedInterfaceGroup: Codable {
    struct Schedule: Codable { var mode: String; var slots: [CloudTimeWindow] }
    struct Change: Codable {
        var kind: String; var words: Int; var delayDays: Int
        // Optional so a host or screen that does not know them leaves them alone.
        var editWindowHours: Int? = nil; var confirmationWindowHours: Int? = nil
    }
    struct Budget: Codable { var dailyMinutes: Int?; var weeklyMinutes: Int? }
    struct DomainCategory: Codable { var domain: String; var category: String; var source: String }
    struct OtherTargets: Codable { var windowsPaths: [String]; var windowsPublishers: [String] }
    struct Temporary: Codable {
        var allowed: Bool; var words: Int; var maximumMinutes: Int; var resetDays: Int?
        /// Minutes access stays closed after the passage. Absent: unchanged.
        var waitMinutes: Int? = nil
    }
    var id: UUID
    var name: String
    var enabled: Bool
    var domains: [String]
    var applications: [String]
    var selectionToken: String? = nil
    var schedule: Schedule
    var changePolicy: Change
    var temporaryPolicy: Temporary
    /// "block" or "allowOnly" (the fortress allow-list). Absent: unchanged.
    var mode: String? = nil
    /// Website categories, from `BlockingTargetInput.categories`. Absent: unchanged.
    var categories: [String]? = nil
    /// Absent: unchanged. A nil member removes that limit.
    var budget: Budget? = nil
    /// Input only: categories found by on-device classification. Absent: unchanged.
    var domainCategories: [DomainCategory]? = nil
    /// Targets for another platform's enforcement (the Mac editor's cross-platform lists).
    var otherTargets: OtherTargets? = nil
    /// "Hall passes can pause this group". Absent: unchanged. Turning it on
    /// for a locked group is a loosening the caller's lock check refuses.
    var hallPassAllowed: Bool? = nil

    init(_ group: CloudBlockingGroup) {
        id = group.id; name = group.name; enabled = group.isEnabled
        domains = group.targets?.domains.map(\.domain) ?? []
        #if os(macOS)
        applications = (group.targets?.macApplicationIdentifiers ?? []).sorted()
        #else
        // Opaque Screen Time tokens never travel through JavaScript. The
        // system picker is the only authority for these selections.
        applications = []
        #endif
        schedule = .init(mode: group.timeWindow.paintMode.rawValue, slots: group.timeWindow.slots)
        let p = group.modificationPolicy
        let kind = ["none": "none", "passageOnly": "passage", "delayed": "delay", "repeatedConfirmations": "checkpoints"][p.severity] ?? "inherited"
        // Shown within the contract's ranges, as the retreat path does: one
        // stored value outside them (older data, another device) must not make
        // the shared screens reject the whole snapshot. `merging` keeps the
        // stored value when the screen sends the shown one back unchanged.
        changePolicy = .init(kind: kind, words: Self.clamp(p.passageWordCount, Self.wordRange),
                             delayDays: Self.clamp(p.unlockDelayDays, Self.delayRange),
                             editWindowHours: min(72, max(1, p.editWindowHours)),
                             confirmationWindowHours: min(48, max(1, p.confirmationWindowHours)))
        mode = group.enforcementMode == "fortressAllowList" ? "allowOnly" : "block"
        categories = (group.targets?.websiteCategories ?? []).filter(BlockingTargetInput.categories.contains).sorted()
        budget = .init(dailyMinutes: group.usageBudget.dailyLimitMinutes, weeklyMinutes: group.usageBudget.weeklyLimitMinutes)
        #if os(macOS)
        otherTargets = .init(windowsPaths: (group.targets?.windowsExecutablePaths ?? []).sorted(),
                             windowsPublishers: (group.targets?.windowsPublisherRules ?? []).sorted())
        #endif
        temporaryPolicy = .init(allowed: p.allowsTimeExtensions, words: p.effectiveTemporaryAccessPassageWordCount,
                                maximumMinutes: p.effectiveMaximumTemporaryAccessMinutes,
                                resetDays: p.temporaryAllowanceResetDays.map { Self.clamp($0, Self.resetRange) },
                                waitMinutes: p.effectiveTemporaryAccessWaitMinutes)
        hallPassAllowed = p.effectiveAllowsHallPasses
    }

    static let wordRange = 20...300, delayRange = 0...365, resetRange = 1...365
    static func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int {
        min(range.upperBound, max(range.lowerBound, value))
    }
    /// The value to store for a field the screens show clamped. When the
    /// stored value is outside `range` and the screen sent back exactly what it
    /// was shown, the stored value stays: showing a value never changes it,
    /// stronger or weaker. Anything else is the person's edit.
    static func keepingStored(_ sent: Int, stored: Int?, range: ClosedRange<Int>) -> Int {
        guard let stored, !range.contains(stored), sent == clamp(stored, range) else { return sent }
        return stored
    }

    func merging(into existing: CloudBlockingGroup?) throws -> CloudBlockingGroup {
        func check(_ valid: Bool, _ message: String) throws {
            if !valid { throw SharedInterfaceError(message) }
        }
        try check(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.count <= 120, "Enter a group name of at most 120 characters.")
        try check((20...300).contains(changePolicy.words) && (0...365).contains(changePolicy.delayDays), "Invalid change policy.")
        try check((20...300).contains(temporaryPolicy.words) && (1...480).contains(temporaryPolicy.maximumMinutes),
                  "Choose a temporary-access maximum between one minute and eight hours.")
        try check(temporaryPolicy.resetDays.map { (1...365).contains($0) } ?? true, "Invalid backoff reset interval.")
        try check(temporaryPolicy.waitMinutes.map { TemporaryAccessWait.range.contains($0) } ?? true,
                  "Choose a wait before access opens between 0 minutes and 24 hours.")
        try check(["block", "allow"].contains(schedule.mode) && schedule.slots.count <= 128, "Invalid schedule.")
        for slot in schedule.slots {
            try check(!slot.weekdays.isEmpty && slot.weekdays.allSatisfy { (1...7).contains($0) }
                && (0...1439).contains(slot.startMinutes) && (0...1440).contains(slot.endMinutes), "Invalid time window.")
        }
        try check(domains.count <= 1000 && applications.count <= 1000, "Too many targets.")
        try check(mode.map { ["block", "allowOnly"].contains($0) } ?? true, "Choose whether this group blocks or allows only its targets.")
        try check(categories.map { $0.count <= 64 && $0.allSatisfy(BlockingTargetInput.categories.contains) } ?? true, "Choose supported website categories.")
        try check(budget.map { b in (b.dailyMinutes.map { (1...1440).contains($0) } ?? true) && (b.weeklyMinutes.map { (1...10080).contains($0) } ?? true) } ?? true,
                  "Daily limits run from 1 to 1,440 minutes and weekly limits from 1 to 10,080.")
        try check(changePolicy.editWindowHours.map { (1...72).contains($0) } ?? true, "The edit window runs from 1 to 72 hours.")
        try check(domainCategories.map { $0.count <= 1000 && $0.allSatisfy { BlockingTargetInput.categories.contains($0.category) && ["appleIntelligence", "heuristic", "user"].contains($0.source) } } ?? true,
                  "Invalid website classification.")
        try check(otherTargets.map { t in (t.windowsPaths + t.windowsPublishers).allSatisfy { !$0.isEmpty && $0.count <= 1024 && !$0.contains("\0") }
            && t.windowsPaths.count <= 1000 && t.windowsPublishers.count <= 1000 } ?? true, "Invalid Windows target.")
        try check(changePolicy.confirmationWindowHours.map { (1...48).contains($0) } ?? true, "The confirmation window runs from 1 to 48 hours.")
        var group = existing ?? CloudBlockingGroup(id: id)
        try check(group.id == id, "Group identity changed.")
        try check(existing == nil || group.targets != nil, "Some imported targets have not synced yet. Wait for sync before editing this group.")
        var targets = group.targets ?? CloudBlockingTargets()
        var seen: Set<String> = []
        let known = Set(targets.domains.map(\.domain))
        targets.domains = try domains.compactMap { input in
            guard let domain = BlockingTargetInput.domain(from: input) else { throw SharedInterfaceError("Invalid website: \(input)") }
            guard seen.insert(domain).inserted else { return nil }
            return targets.domains.first { $0.domain == domain } ?? CloudDomainPreference(domain: domain, category: "other", source: "manual")
        }
        #if os(macOS)
        try check(applications.allSatisfy { !$0.isEmpty && $0.count <= 255 && !$0.contains("/") && !$0.contains("\0") }, "Choose installed applications using the app picker.")
        targets.macApplicationIdentifiers = Set(applications)
        #else
        try check(applications.isEmpty, "Screen Time selections must be changed using the system picker.")
        #endif
        if let categories { targets.websiteCategories = Set(categories) }
        if let domainCategories {
            for item in domainCategories {
                guard let domain = BlockingTargetInput.domain(from: item.domain),
                      let index = targets.domains.firstIndex(where: { $0.domain == domain }) else { continue }
                targets.domains[index] = CloudDomainPreference(domain: domain, category: item.category, source: item.source)
            }
        }
        // Classification updates metadata without undoing a category deselection.
        // Enable the category of each new website so the iPhone enforces it.
        for added in targets.domains where !known.contains(added.domain) {
            targets.websiteCategories.insert(added.category)
        }
        if let otherTargets {
            targets.windowsExecutablePaths = Set(otherTargets.windowsPaths)
            targets.windowsPublisherRules = Set(otherTargets.windowsPublishers)
        }
        group.targets = targets
        if let mode { group.enforcementMode = mode == "allowOnly" ? "fortressAllowList" : "blockList" }
        if let budget { group.usageBudget = CloudUsageBudget(dailyLimitMinutes: budget.dailyMinutes, weeklyLimitMinutes: budget.weeklyMinutes) }
        group.name = name.trimmingCharacters(in: .whitespacesAndNewlines); group.isEnabled = enabled
        group.timeWindow.paintMode = schedule.mode == "allow" ? .allow : .block
        group.timeWindow.slots = schedule.slots
        let severities = ["none": "none", "passage": "passageOnly", "delay": "delayed", "checkpoints": "repeatedConfirmations"]
        if changePolicy.kind == "inherited" {
            try check(existing?.modificationPolicy.severity == "appDefault", "Only an existing inherited policy can remain inherited.")
        } else {
            guard let severity = severities[changePolicy.kind] else { throw SharedInterfaceError("Invalid change policy.") }
            group.modificationPolicy.severity = severity
        }
        let stored = existing?.modificationPolicy
        group.modificationPolicy.passageWordCount = Self.keepingStored(changePolicy.words, stored: stored?.passageWordCount, range: Self.wordRange)
        group.modificationPolicy.unlockDelayDays = Self.keepingStored(changePolicy.delayDays, stored: stored?.unlockDelayDays, range: Self.delayRange)
        if let hours = changePolicy.editWindowHours { group.modificationPolicy.editWindowHours = hours }
        if let hours = changePolicy.confirmationWindowHours { group.modificationPolicy.confirmationWindowHours = hours }
        group.modificationPolicy.allowsTimeExtensions = temporaryPolicy.allowed
        group.modificationPolicy.setMaximumTemporaryAccess(minutes: temporaryPolicy.maximumMinutes)
        group.modificationPolicy.temporaryAllowanceResetDays = temporaryPolicy.resetDays.map {
            Self.keepingStored($0, stored: stored?.temporaryAllowanceResetDays, range: Self.resetRange)
        }
        if let wait = temporaryPolicy.waitMinutes { group.modificationPolicy.setTemporaryAccessWait(minutes: wait) }
        if let hallPassAllowed { group.modificationPolicy.setAllowsHallPasses(hallPassAllowed) }
        // Preserve inheritance when it has not actually changed. Re-encoding a
        // legacy policy is not a user request to pin a formerly inherited value.
        if temporaryPolicy.words != existing?.modificationPolicy.effectiveTemporaryAccessPassageWordCount || existing == nil {
            group.modificationPolicy.temporaryAccessPassageWordCount = temporaryPolicy.words
        }
        return group
    }
}

/// The temporary access a request is accepted with right now, for the
/// shared contract's `temporaryPolicy.durations`.
enum SharedInterfaceTemporaryOffer {
    /// `base` is what the model's own check allows (remaining session budget,
    /// lockdown); a duration the timing rule refuses is left out too. With
    /// nothing left, why, in words the screen can show.
    static func accepted(
        base: [TemporaryAccessDuration],
        existing: RuleTimeAllowance?,
        waitMinutes: Int,
        lockdownUntil: Date?,
        now: Date
    ) -> (minutes: [Int], reason: String?) {
        var refusedUntil: Date?
        let accepted = base.filter { duration in
            if case let .refused(endsAt) = TimeAllowancePolicy.timing(existing: existing, duration: duration, waitMinutes: waitMinutes, now: now) {
                refusedUntil = endsAt; return false
            }
            return true
        }
        if !accepted.isEmpty { return (accepted.map(\.rawValue), nil) }
        if let refusedUntil {
            return ([], "Access is already scheduled. Request more after it ends \(GroupNowStatus.moment(refusedUntil, now: now, preposition: true)).")
        }
        if let lockdownUntil, lockdownUntil > now {
            return ([], "A lockdown holds this group until \(GroupNowStatus.moment(lockdownUntil, now: now)).")
        }
        if let existing, existing.isActive(at: now) {
            return ([], "This group's temporary-access maximum is used up. More can be requested after the current access ends \(GroupNowStatus.moment(existing.expiresAt, now: now, preposition: true)).")
        }
        return ([], nil)
    }
}

struct SharedInterfaceError: LocalizedError, CustomNSError {
    let message: String
    /// The passage being submitted can never succeed now (expired, settings
    /// changed, or its action used something up): the reply says so, and the
    /// screen offers to request a new one instead of retrying.
    let endsChallenge: Bool
    init(_ message: String, endsChallenge: Bool = false) {
        self.message = message; self.endsChallenge = endsChallenge
    }
    var errorDescription: String? { message }
    static let challengeEndedKey = "HoldfastChallengeEnded"
    var errorUserInfo: [String: Any] {
        var info: [String: Any] = [NSLocalizedDescriptionKey: message]
        if endsChallenge { info[Self.challengeEndedKey] = true }
        return info
    }
}

/// The passages the shared screens have been shown. One is open at a time.
///
/// A passage is spent only by success. When its action fails after the
/// passage matched, the same passage (same id, text and expiry) stays open so
/// the person can fix the cause and submit again without retyping, unless the
/// action says it used something up or can never succeed
/// (`SharedInterfaceError.endsChallenge`). Expiry and the revision it was
/// issued on are checked on every submission, so nothing gets weaker.
@MainActor
final class SharedInterfaceChallengeStore {
    private struct Entry {
        let passage: String
        let revision: String
        let expiry: Date
        let strict: Bool
        let action: @MainActor (String) async throws -> Void
    }
    private var entries: [String: Entry] = [:]

    /// Issues a passage, replacing any other that was open.
    func issue(
        passage: String,
        revision: String,
        strict: Bool = false,
        now: Date = Date(),
        lifetime: TimeInterval = 30 * 60,
        expiresBy: Date? = nil,
        action: @escaping @MainActor (String) async throws -> Void
    ) -> (id: String, expiry: Date) {
        let id = UUID().uuidString, expiry = min(now.addingTimeInterval(lifetime), expiresBy ?? .distantFuture)
        entries = [id: Entry(passage: passage, revision: revision, expiry: expiry, strict: strict, action: action)]
        return (id, expiry)
    }
    func removeAll() { entries.removeAll() }
    func isOpen(_ id: String) -> Bool { entries[id] != nil }

    /// `strict`: typed exactly as shown (capitals, punctuation, spacing).
    /// Otherwise case and extra whitespace do not matter.
    nonisolated static func matches(_ typed: String, passage: String, strict: Bool) -> Bool {
        strict ? typed == passage : CommitmentPassage.matches(typed, passage: passage)
    }

    func submit(id: String, typed: String, revision: String, now: Date = Date()) async throws {
        guard typed.count <= 400_000 else { throw SharedInterfaceError("That passage is too long.") }
        guard let entry = entries[id], entry.expiry > now, entry.revision == revision else {
            entries.removeValue(forKey: id)
            throw SharedInterfaceError("This passage expired, or settings changed since it was shown. Request a new passage.", endsChallenge: true)
        }
        guard Self.matches(typed, passage: entry.passage, strict: entry.strict) else {
            throw SharedInterfaceError(entry.strict
                ? "The passage does not match. It must be typed exactly as shown, including capitals, punctuation and single spaces."
                : "The passage does not match.")
        }
        do {
            try await entry.action(typed)
        } catch let error as SharedInterfaceError where error.endsChallenge {
            entries.removeValue(forKey: id)
            throw error
        }
        // Any other failure propagated above and left the passage open.
        entries.removeValue(forKey: id)
    }
}

/// Dates cross the shared screen as ISO-8601 with whole seconds, while a
/// native retreat keeps `Date()` precision. A date sent back within a second
/// of the stored one is that stored date unchanged, so it must not read as a
/// shorter run (`weakensPlannedInterval`). Snapping only ever restores the
/// stored value, so it can never loosen anything.
enum SharedInterfaceInstant {
    static func keepingStored(_ proposed: Date, stored: Date?) -> Date {
        guard let stored, abs(proposed.timeIntervalSince(stored)) < 1 else { return proposed }
        return stored
    }
}

extension CloudRetreatChangePolicy {
    func lockdownConfiguration(endingNoLaterThan ceiling: Date?) -> LockdownConfiguration {
        var configuration = LockdownConfiguration()
        configuration.isEnabled = requiresAuthorization
        configuration.unlockDelayDays = unlockDelayDays
        configuration.repeatConfirmations = repeatConfirmations
        configuration.passageWordCount = passageWordCount
        configuration.confirmationWindowHours = confirmationWindowHours
        configuration.editWindowHours = editWindowHours
        configuration.unlockCeiling = ceiling
        return configuration
    }
}

extension UnlockPhase {
    /// A checkpoint passage must never restart an expired or cancelled wait.
    var acceptsRetreatPassage: Bool {
        switch self {
        case .idle, .cancelled, .confirmationDue: true
        case .waiting, .unlocked: false
        }
    }
}

extension CloudPreferencesDocument {
    /// Compare the full owned definition, including native-only fields and
    /// modification time. An absent group must still be absent on creation.
    func matchesGroupRevision(_ id: UUID, baseline expected: CloudBaseline,
                              appDefault: CloudRuleLockdownPreference) -> Bool {
        baseline.modificationPolicy == expected.modificationPolicy
            && effectiveAppDefault == appDefault
            && baseline.blockingGroups.first { $0.id == id } == expected.blockingGroups.first { $0.id == id }
    }
}

enum LockdownExitResult {
    case ended, recorded, failed

    static let pendingMessage = "Exit request recorded. The lockdown stays active until its delay and required confirmations are complete."
}

enum SharedInterfaceHistory {
    /// BypassHistoryStore keeps events in ascending grant order.
    static func rows(_ events: [BypassEvent], iso: (Date) -> String) -> [[String: String]] {
        events.suffix(1_000).map { event in
            var row = ["id": event.id.uuidString, "groupID": event.groupID.uuidString, "groupName": event.groupName,
                "startedAt": iso(event.startedAt), "endsAt": iso(event.expiresAt),
                "reason": event.intent == nil ? "unspecified" : event.intent == .consciousIntervention ? "conscious" : "edulgence"]
            switch event.source {
            case .hallPass:
                row["reason"] = "hallPass"
                if let explanation = event.reflection, !explanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    row["explanation"] = explanation
                }
            case .peek:
                row["reason"] = event.bonusCostMinutes == nil ? "peek" : "bonusPeek"
            default:
                if let reflection = event.reflection, !reflection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    row["reflection"] = reflection
                }
            }
            return row
        }
    }

    /// `rows` for the snapshot: a bonus peek row also carries its cost as a
    /// number (`bonusCostMinutes`), clamped to the peek length range.
    static func snapshotRows(_ events: [BypassEvent], iso: (Date) -> String) -> [[String: Any]] {
        zip(events.suffix(1_000), rows(events, iso: iso)).map { event, row in
            var value: [String: Any] = row
            if event.source == .peek, let cost = event.bonusCostMinutes {
                value["bonusCostMinutes"] = min(Peek.minutesRange.upperBound, max(1, cost))
            }
            return value
        }
    }

    /// Leave headroom under WebKit's 4 MiB limit even for large Unicode
    /// reflections. Never truncate a reflection or the persisted history.
    static func encodeReply(_ reply: [String: Any], budget: Int = 3_750_000) throws -> Data {
        var reply = reply
        var data = try JSONSerialization.data(withJSONObject: reply, options: .sortedKeys)
        while data.count > budget, var snapshot = reply["snapshot"] as? [String: Any],
              let events = snapshot["bypasses"] as? [[String: Any]], !events.isEmpty {
            snapshot["bypasses"] = Array(events.suffix(events.count / 2))
            reply["snapshot"] = snapshot
            data = try JSONSerialization.data(withJSONObject: reply, options: .sortedKeys)
        }
        return data
    }
}
