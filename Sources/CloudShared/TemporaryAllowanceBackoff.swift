import Foundation

/// Per-device history, independent of the lifetime/cancellation of an
/// allowance. Grants made on a person's other devices are added by the caller
/// through `TemporaryAccessLedger`, so the escalation is shared even though
/// each device records only its own grants here.
enum TemporaryAllowanceBackoff {
    static let daysRange = 1...365
    static let maximumWords = 38_400 // Same upper bound as the legacy session policy.
    static let defaultsKey = "temporary-allowance.backoff.v1"

    struct History: Codable, Equatable {
        var startedAt: Date
        var grants: Int

        func count(at now: Date, resetDays: Int) -> Int {
            let end = startedAt.addingTimeInterval(Double(min(365, max(1, resetDays))) * 86_400)
            // A clock rollback must not create a free reset.
            return now < end ? min(TemporaryAllowanceBackoff.maximumWords, max(0, grants)) : 0
        }
    }

    static func wordCount(base: Int, history: History?, resetDays: Int, at now: Date, sessionWordCount: Int = 0) -> Int {
        let count = history?.count(at: now, resetDays: resetDays) ?? 0
        // Backoff adds cross-session friction; it must never replace a higher
        // requirement already imposed by the current contiguous session.
        return min(maximumWords, max(sessionWordCount, min(300, max(20, base)) * (count + 1)))
    }

    /// This device's grants still inside their window, plus other devices'
    /// grants, which the caller has already limited to the window. Other
    /// devices' grants must not lapse with this device's older first use.
    static func combined(local: History?, otherDeviceGrants: Int, resetDays: Int, at now: Date) -> History {
        History(startedAt: now, grants: (local?.count(at: now, resetDays: resetDays) ?? 0) + max(0, otherDeviceGrants))
    }

    static func history(for id: UUID, defaults: any KeyValueLedger) -> History? {
        load(defaults: defaults)[id]
    }

    static func recordGrant(for id: UUID, resetDays: Int, at now: Date, defaults: any KeyValueLedger) {
        var histories = load(defaults: defaults)
        let existing = histories[id]
        let count = existing?.count(at: now, resetDays: resetDays) ?? 0
        histories[id] = History(startedAt: count > 0 ? existing!.startedAt : now, grants: count + 1)
        defaults.set(try? JSONEncoder().encode(histories), forKey: defaultsKey)
    }

    /// A rolling record: each use restarts the window, so the count decays
    /// back to zero only after `resetDays` with no use at all. Used by the
    /// Mac's passage disable (see `DesktopDisablePassageGrowth`).
    static func recordRollingUse(for id: UUID, resetDays: Int, at now: Date, defaults: any KeyValueLedger) {
        var histories = load(defaults: defaults)
        let count = histories[id]?.count(at: now, resetDays: resetDays) ?? 0
        histories[id] = History(startedAt: max(now, histories[id]?.startedAt ?? now), grants: count + 1)
        defaults.set(try? JSONEncoder().encode(histories), forKey: defaultsKey)
    }

    private static func load(defaults: any KeyValueLedger) -> [UUID: History] {
        guard let data = defaults.data(forKey: defaultsKey),
              let values = try? JSONDecoder().decode([UUID: History].self, from: data) else { return [:] }
        return values
    }

    static func description(resetDays: Int?) -> String {
        guard let resetDays else { return "Each further pause in the same session doubles the passage." }
        return "Across pauses: 1×, 2×, 3×, 4×… Resets \(resetDays) day(s) after the first use. Extending an ongoing pause still uses session doubling if that requires more words. Counted per group across your devices. Maximum 38,400 words."
    }
}

// MARK: - Batch temporary access

/// Batch temporary access: one challenge opening several groups, and adding
/// weaker groups to an access that is already open. Pure rules; the apps
/// supply each group's numbers and do the granting through the same paths a
/// single request uses, so every group keeps its own budget, backoff, shared
/// ledger entry and history.
///
/// **Strength.** A group's requirement for a request is two numbers: the
/// passage it needs for that many minutes right now (base length, session
/// doubling, backoff multiplier and the long-request doubling all included)
/// and its wait. W is *weaker than or equal to* S when both of W's numbers
/// are no greater than S's. W is *strictly weaker* when, in addition, at
/// least one is smaller. A number that is missing or not positive (words) or
/// negative (wait) cannot be compared, and then W is not weaker. Everything
/// else a group's own request checks (temporary access on, no lockdown, no
/// running Retreat, time left in its session, timing) is a gate the apps
/// apply before this comparison; none of it is ever waived.
enum TemporaryAccessBatch {
    /// Most groups one batch request, or one add, may name.
    static let maximumGroups = 16
    static let defaultsKey = "temporary-access.batch-anchors.v1"

    struct Requirement: Equatable, Sendable {
        /// Passage words for the minutes asked for, now. Nil: not known.
        var words: Int?
        /// Minutes access stays closed after the passage. Nil: not known.
        var waitMinutes: Int?

        fileprivate var comparable: (words: Int, wait: Int)? {
            guard let words, let waitMinutes, words > 0, waitMinutes >= 0 else { return nil }
            return (words, waitMinutes)
        }
    }

    static func isWeakerOrEqual(_ candidate: Requirement, than anchor: Requirement) -> Bool {
        guard let c = candidate.comparable, let a = anchor.comparable else { return false }
        return c.words <= a.words && c.wait <= a.wait
    }

    static func isStrictlyWeaker(_ candidate: Requirement, than anchor: Requirement) -> Bool {
        guard isWeakerOrEqual(candidate, than: anchor),
              let c = candidate.comparable, let a = anchor.comparable else { return false }
        return c.words < a.words || c.wait < a.wait
    }

    /// Why `candidate` is not strictly weaker than the anchor, or nil when it is.
    static func notWeakerReason(_ candidate: Requirement, than anchor: Requirement, anchorName: String) -> String? {
        guard let c = candidate.comparable, let a = anchor.comparable else {
            return "Its requirement cannot be compared with \(anchorName)'s."
        }
        if c.words > a.words { return "Needs a \(c.words)-word passage; \(anchorName) took \(a.words)." }
        if c.wait > a.wait {
            return "Waits \(c.wait) min; \(anchorName) waited \(a.wait == 0 ? "none" : "\(a.wait) min")."
        }
        if c.words == a.words && c.wait == a.wait { return "Same requirement as \(anchorName). Only weaker groups can be added." }
        return nil
    }

    // MARK: Several at once

    struct Member: Equatable, Sendable {
        var id: UUID
        var requirement: Requirement
    }

    /// The one challenge that opens every member: the longest passage and the
    /// longest wait among them. Every group opens after that wait, also one
    /// whose own wait is shorter.
    struct Combined: Equatable, Sendable {
        var words: Int
        var waitMinutes: Int
        var wordsSetBy: UUID
        /// Nil when no member waits.
        var waitSetBy: UUID?
        /// The strongest member: most words, then longest wait, then first
        /// named. Later add-ons are judged against its own requirement, not
        /// against the combined one, which can only be stricter.
        var anchorID: UUID
        var anchorRequirement: Requirement
    }

    /// Nil for an empty list or when any member's requirement is not known.
    static func combined(_ members: [Member]) -> Combined? {
        var parts: [(id: UUID, words: Int, wait: Int)] = []
        for member in members {
            guard let value = member.requirement.comparable else { return nil }
            parts.append((member.id, value.words, value.wait))
        }
        guard let first = parts.first else { return nil }
        var words = first, wait = first, anchor = first
        for part in parts.dropFirst() {
            if part.words > words.words { words = part }
            if part.wait > wait.wait { wait = part }
            if (part.words, part.wait) > (anchor.words, anchor.wait) { anchor = part }
        }
        return Combined(words: words.words, waitMinutes: wait.wait, wordsSetBy: words.id,
                        waitSetBy: wait.wait > 0 ? wait.id : nil, anchorID: anchor.id,
                        anchorRequirement: Requirement(words: anchor.words, waitMinutes: anchor.wait))
    }

    /// iPhone: each newly opened group needs its own Screen Time monitor to
    /// close it again. Nil when `adding` more fit beside the `required` ones.
    static func monitorRefusal(required: Int, adding: Int, maximum: Int) -> String? {
        guard adding > 0, required + adding > maximum else { return nil }
        let free = max(0, maximum - required)
        return "Screen Time allows \(maximum) monitors and \(free == 0 ? "none is" : "only \(free) \(free == 1 ? "is" : "are")") free, so \(adding == 1 ? "this group" : "these \(adding) groups") cannot be opened now. Open fewer, or remove or combine a time block first."
    }

    // MARK: Adding to a running access

    /// Whole minutes from `now` to `end`, rounded up; 0 when it has passed.
    static func remainingMinutes(until end: Date, now: Date) -> Int {
        max(0, Int((end.timeIntervalSince(now) / 60).rounded(.up)))
    }

    struct AddOnOffer: Equatable, Sendable {
        var ok: Bool
        var reason: String?
        /// Minutes charged to the added group's own session.
        var minutes: Int
        /// When its access would end: never after the anchor's end, and
        /// earlier when its own session has less left.
        var until: Date
    }

    enum LiveAccess: Equatable, Sendable { case none, open, pending }

    /// Whether a group can be added to an open anchor, with no new challenge.
    /// - `gate`: any refusal from the group's own gates, said first.
    /// - `requirement`: what the group would need for the time left on the
    ///   anchor (`remainingMinutes`), now.
    /// - `remainingBudgetMinutes`: what its own session maximum leaves.
    /// - `alreadyAdded`: it has joined this anchor's passage before.
    static func addOnOffer(
        gate: String?,
        live: LiveAccess,
        alreadyAdded: Bool = false,
        requirement: Requirement,
        remainingBudgetMinutes: Int,
        anchorName: String,
        anchor: Requirement,
        anchorEndsAt: Date,
        now: Date
    ) -> AddOnOffer {
        let left = remainingMinutes(until: anchorEndsAt, now: now)
        let minutes = max(0, min(left, remainingBudgetMinutes))
        let until = min(anchorEndsAt, now.addingTimeInterval(TimeInterval(minutes) * 60))
        func refused(_ reason: String) -> AddOnOffer { AddOnOffer(ok: false, reason: reason, minutes: minutes, until: max(until, now)) }
        if let gate { return refused(gate) }
        switch live {
        case .open: return refused("Already open.")
        case .pending: return refused("Access is already scheduled.")
        case .none: break
        }
        if alreadyAdded { return refused("Already added to \(anchorName) once. Open it with its own passage.") }
        guard left >= 1 else { return refused("\(anchorName) is about to end.") }
        guard minutes >= 1 else { return refused("No time is left in this group's session.") }
        if let reason = notWeakerReason(requirement, than: anchor, anchorName: anchorName) { return refused(reason) }
        return AddOnOffer(ok: true, reason: nil, minutes: minutes, until: until)
    }

    // MARK: Anchors

    /// A group added to an anchor, and the end it was given.
    struct Added: Codable, Equatable, Sendable {
        var groupID: UUID
        var until: Date
    }

    /// The group whose challenge was actually performed on this device, and
    /// what that challenge was. Device-local, in protected storage, never
    /// synced. Added groups get no record of their own: nothing can be added
    /// on the strength of a group that was itself added (no chaining).
    struct Anchor: Codable, Equatable, Sendable {
        var groupID: UUID
        var words: Int
        var waitMinutes: Int
        /// The anchor's temporary-access policy when the challenge was
        /// performed. A change to it stops further adds.
        var policy: String
        /// The end of the access this record belongs to. It only counts while
        /// the live access still ends exactly then, so an access started or
        /// changed any other way (another device, a block page) is no anchor.
        var endsAt: Date
        var added: [Added] = []
        /// Every group added since this challenge was performed, also ones
        /// whose access has ended. Each can join once per passage: otherwise a
        /// group with a short maximum could be added again and again. Nil in
        /// records written before this was kept.
        var used: [UUID]?

        func hasUsed(_ id: UUID) -> Bool { used?.contains(id) == true || added.contains { $0.groupID == id } }

        mutating func recordAdd(_ id: UUID, until: Date) {
            used = (used ?? []).filter { $0 != id } + [id]
            added.removeAll { $0.groupID == id }
            added.append(Added(groupID: id, until: until))
        }

        var requirement: Requirement { Requirement(words: words, waitMinutes: waitMinutes) }
    }

    static func load(defaults: any KeyValueLedger) -> [UUID: Anchor] {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([UUID: Anchor].self, from: $0) } ?? [:]
    }

    static func save(_ anchors: [UUID: Anchor], defaults: any KeyValueLedger) {
        if anchors.isEmpty { defaults.removeObject(forKey: defaultsKey) }
        else { defaults.set(try? JSONEncoder().encode(anchors), forKey: defaultsKey) }
    }

    /// Records a performed challenge. `previousEndsAt` is the end the group's
    /// live access had just before this grant (nil: none was live). When that
    /// is the access an existing record belongs to, this is an extension of
    /// the same session: the record keeps the smaller words and wait of the
    /// two challenges and its added groups; a group whose added access has
    /// ended may join once more for the new passage. Otherwise it starts afresh.
    static func recordingChallenge(
        in anchors: [UUID: Anchor], groupID: UUID, requirement: Requirement, policy: String,
        previousEndsAt: Date?, endsAt: Date
    ) -> [UUID: Anchor] {
        guard let performed = requirement.comparable else { return anchors }
        var result = anchors
        // A group that performs its own challenge is no longer an add-on.
        for key in result.keys { result[key]?.added.removeAll { $0.groupID == groupID } }
        if let existing = result[groupID], let previousEndsAt, existing.endsAt == previousEndsAt {
            result[groupID] = Anchor(groupID: groupID, words: min(existing.words, performed.words),
                                     waitMinutes: min(existing.waitMinutes, performed.wait), policy: policy,
                                     endsAt: endsAt, added: existing.added)
        } else {
            result[groupID] = Anchor(groupID: groupID, words: performed.words, waitMinutes: performed.wait,
                                     policy: policy, endsAt: endsAt)
        }
        return result
    }

    enum AnchorState: Equatable, Sendable {
        /// The live access is the recorded one.
        case current
        /// Still live but ending later than recorded (extended some other
        /// way): no further adds; groups already added keep their own end.
        case extendedElsewhere
        /// Ended before its recorded end: its added groups end too.
        case endedEarly
        /// Ran to its recorded end.
        case finished
    }

    static func state(of anchor: Anchor, liveEndsAt: Date?, now: Date) -> AnchorState {
        guard now < anchor.endsAt else { return .finished }
        guard let liveEndsAt, liveEndsAt > now else { return .endedEarly }
        if liveEndsAt == anchor.endsAt { return .current }
        return liveEndsAt > anchor.endsAt ? .extendedElsewhere : .endedEarly
    }

    /// What to do with the stored anchors given each group's live access end
    /// (pending or open): which records to keep, and which added groups must
    /// be ended because their anchor ended early. An added group is ended
    /// only while it still holds exactly the access it was given.
    static func reconciled(
        _ anchors: [UUID: Anchor], liveEndsAt: (UUID) -> Date?, now: Date
    ) -> (anchors: [UUID: Anchor], end: [UUID]) {
        var kept: [UUID: Anchor] = [:]
        var end: [UUID] = []
        for (id, var anchor) in anchors {
            anchor.added.removeAll { $0.until <= now || liveEndsAt($0.groupID) != $0.until }
            switch state(of: anchor, liveEndsAt: liveEndsAt(id), now: now) {
            case .current, .extendedElsewhere: kept[id] = anchor
            case .endedEarly: end.append(contentsOf: anchor.added.map(\.groupID))
            case .finished: break
            }
        }
        return (kept, end.sorted { $0.uuidString < $1.uuidString })
    }
}
