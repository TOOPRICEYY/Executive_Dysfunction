import Foundation

/// Hall passes: a small, per-device allowance (default two per rolling week)
/// that pauses chosen Blocking Groups on this device only, with no passage
/// and no wait, for up to eight hours, against a typed explanation.
///
/// Everything here is pure and Foundation-only, so the iPhone app, its
/// DeviceActivity monitor extension, the Mac app and the Mac web filter all
/// compile the same rules. Callers pass the clocks in: the apps use
/// `CloudTrustedTime` (the earlier of wall and trusted time) for anything
/// that comes back with time, and the later of the two for anything that
/// must end on time.
enum HallPass {
    static let minimumReasonCharacters = 20
    static let maximumReasonCharacters = 1_000
    /// The only durations a pass may have, in minutes.
    static let durations = [30, 60, 120, 240, 480]
    static let maximumMinutes = 480
    static let maximumDuration: TimeInterval = TimeInterval(maximumMinutes) * 60
    static let defaultPerWeek = 2
    static let perWeekRange = 0...7
    /// A used pass comes back exactly this long after it was used.
    static let returnInterval: TimeInterval = 7 * 86_400
    /// A raise of the weekly number applies this long after it was asked for.
    static let raiseDelay: TimeInterval = 7 * 86_400
    /// Most groups one pass may name.
    static let maximumGroups = 256

    /// The explanation as stored: trimmed of surrounding whitespace.
    static func trimmedReason(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Characters, not words and not UTF-16 units: one per user-perceived
    /// character (a Swift `Character`), after trimming.
    static func reasonLength(_ text: String) -> Int { trimmedReason(text).count }

    static func clampedPerWeek(_ value: Int) -> Int {
        min(perWeekRange.upperBound, max(perWeekRange.lowerBound, value))
    }

    static func describe(minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) minutes" }
        let hours = minutes / 60
        return hours == 1 ? "1 hour" : "\(hours) hours"
    }

    /// "Social", "Social and News", "Social, News and Video".
    static func joinedNames(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }
}

/// The two kinds of local pause. Both pause chosen Blocking Groups on this
/// device only, with no passage and no wait, and are never synced.
enum LocalPassKind: String, Codable, CaseIterable, Sendable {
    /// Up to eight hours against a typed explanation, a few per week.
    case hallPass
    /// A few minutes, one per interval, no explanation.
    case peek

    /// The hard cap every enforcer applies from the start, whatever was stored.
    var maximumDuration: TimeInterval {
        switch self {
        case .hallPass: HallPass.maximumDuration
        case .peek: TimeInterval(Peek.minutesRange.upperBound) * 60
        }
    }

    var title: String { self == .hallPass ? "Hall pass" : "Peek" }
}

/// This device's running hall pass or peek. Never synced.
struct LocalPass: Codable, Equatable, Sendable {
    var id: UUID
    var kind: LocalPassKind = .hallPass
    var ruleIDs: [UUID]
    var startedAt: Date
    var endsAt: Date
    /// The typed explanation (hall passes); empty for a peek.
    var reason: String
    /// iPhone: groups whose daily-usage shield was up when the pass lifted it
    /// (at the start, or a threshold reached during the pass), so its end
    /// restores them. Unused on the Mac.
    var restoreUsageRuleIDs: [UUID] = []

    init(id: UUID = UUID(), kind: LocalPassKind = .hallPass, ruleIDs: [UUID], startedAt: Date, endsAt: Date,
         reason: String = "", restoreUsageRuleIDs: [UUID] = []) {
        self.id = id
        self.kind = kind
        self.ruleIDs = ruleIDs
        self.startedAt = startedAt
        self.endsAt = endsAt
        self.reason = reason
        self.restoreUsageRuleIDs = restoreUsageRuleIDs
    }

    private enum CodingKeys: String, CodingKey { case id, kind, ruleIDs, startedAt, endsAt, reason, restoreUsageRuleIDs }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        kind = (try? values.decodeIfPresent(LocalPassKind.self, forKey: .kind)) ?? .hallPass
        ruleIDs = try values.decode([UUID].self, forKey: .ruleIDs)
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        endsAt = try values.decode(Date.self, forKey: .endsAt)
        reason = try values.decodeIfPresent(String.self, forKey: .reason) ?? ""
        restoreUsageRuleIDs = try values.decodeIfPresent([UUID].self, forKey: .restoreUsageRuleIDs) ?? []
    }

    /// The end every caller uses: never longer after the start than the kind
    /// allows (eight hours, thirty minutes), whatever was stored.
    var boundedEnd: Date { min(endsAt, startedAt.addingTimeInterval(kind.maximumDuration)) }

    /// Open only while every clock given agrees it is: neither moving the wall
    /// clock back (before the end) nor forward (past the start) keeps it open
    /// longer than its real span.
    func isActive(at wall: Date, trusted: Date? = nil) -> Bool {
        [wall, trusted ?? wall].allSatisfy { startedAt <= $0 && $0 < boundedEnd }
    }

    func covers(_ ruleID: UUID, at wall: Date, trusted: Date? = nil) -> Bool {
        ruleIDs.contains(ruleID) && isActive(at: wall, trusted: trusted)
    }
}

typealias HallPassActive = LocalPass

/// How many passes this device has left, from its own recorded uses.
struct HallPassAllowance: Equatable, Sendable {
    var perWeek: Int
    var left: Int
    /// While fewer than `perWeek` are left: when the next one comes back.
    var nextBackAt: Date?

    /// A use counts while `now < usedAt + 7 days`, so it comes back at exactly
    /// seven days. `now` should be the conservative (earlier) clock, so moving
    /// the wall clock forward cannot bring passes back early.
    static func evaluate(uses: [Date], perWeek rawPerWeek: Int, now: Date) -> HallPassAllowance {
        let perWeek = HallPass.clampedPerWeek(rawPerWeek)
        let inWindow = uses.filter { now < $0.addingTimeInterval(HallPass.returnInterval) }.sorted()
        let left = max(0, perWeek - inWindow.count)
        var nextBackAt: Date?
        if perWeek > 0, left < perWeek, !inWindow.isEmpty {
            // Enough of the oldest uses must return before one is free again.
            let index = min(inWindow.count - 1, max(0, inWindow.count - perWeek))
            nextBackAt = inWindow[index].addingTimeInterval(HallPass.returnInterval)
        }
        return HallPassAllowance(perWeek: perWeek, left: left, nextBackAt: nextBackAt)
    }
}

/// A synced setting where tightening applies at once and loosening only
/// `HallPass.raiseDelay` (seven days) after it was asked for.
protocol DelayedLooseningValue: Codable, Equatable, Sendable {
    /// What may apply at once when moving from `self` toward `requested`:
    /// every tightening in it, no loosening.
    func tightened(toward requested: Self) -> Self
}

/// "Hall passes per week": fewer is tighter.
struct HallPassCount: DelayedLooseningValue {
    var perWeek: Int
    init(perWeek: Int) { self.perWeek = HallPass.clampedPerWeek(perWeek) }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        perWeek = HallPass.clampedPerWeek(try values.decodeIfPresent(Int.self, forKey: .perWeek) ?? HallPass.defaultPerWeek)
    }
    private enum CodingKeys: String, CodingKey { case perWeek }
    func tightened(toward requested: HallPassCount) -> HallPassCount {
        HallPassCount(perWeek: min(perWeek, requested.perWeek))
    }
}

/// Peek length and the time between peeks: shorter peeks and longer gaps are tighter.
struct PeekTerms: DelayedLooseningValue {
    var minutes: Int
    var intervalHours: Int
    init(minutes: Int, intervalHours: Int) {
        self.minutes = Peek.clamp(minutes, Peek.minutesRange)
        self.intervalHours = Peek.clamp(intervalHours, Peek.intervalHoursRange)
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(minutes: try values.decodeIfPresent(Int.self, forKey: .minutes) ?? Peek.defaultMinutes,
                  intervalHours: try values.decodeIfPresent(Int.self, forKey: .intervalHours) ?? Peek.defaultIntervalHours)
    }
    private enum CodingKeys: String, CodingKey { case minutes, intervalHours }
    func tightened(toward requested: PeekTerms) -> PeekTerms {
        PeekTerms(minutes: min(minutes, requested.minutes), intervalHours: max(intervalHours, requested.intervalHours))
    }
    static let standard = PeekTerms(minutes: Peek.defaultMinutes, intervalHours: Peek.defaultIntervalHours)
}

/// The value in force, and a loosening waiting to apply. Optional in the
/// document, so a document without it encodes as before and a build without
/// hall passes or peeks ignores it.
struct DelayedLooseningSetting<Value: DelayedLooseningValue>: Codable, Equatable, Sendable {
    struct Pending: Codable, Equatable, Sendable {
        var value: Value
        var effectiveAt: Date
    }

    var current: Value
    var pending: Pending? = nil

    init(current: Value, pending: Pending? = nil) {
        self.current = current
        self.pending = pending
    }

    private enum CodingKeys: String, CodingKey { case current, pending }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        current = try values.decode(Value.self, forKey: .current)
        // An unreadable pending change reads as none: the tighter value stays.
        pending = (try? values.decodeIfPresent(Pending.self, forKey: .pending)) ?? nil
    }

    /// The value in force at `now` (pass the conservative clock, so a
    /// loosening never applies early).
    func effective(at now: Date) -> Value { normalized(at: now).current }

    /// A loosening still waiting at `now`, if any.
    func waiting(at now: Date) -> Pending? { normalized(at: now).pending }

    /// Folds a change whose time has come into `current`, and drops a pending
    /// value that would loosen nothing.
    func normalized(at now: Date) -> Self {
        guard let pending else { return self }
        if now >= pending.effectiveAt { return Self(current: pending.value) }
        if current.tightened(toward: pending.value) == pending.value { return Self(current: pending.value) }
        return self
    }

    /// The person asked for `requested`. Every tightening applies at once;
    /// what loosens waits seven days from now. Asking again for the value
    /// already waiting keeps its date.
    func setting(_ requested: Value, at now: Date) -> Self {
        let base = normalized(at: now)
        let immediate = base.current.tightened(toward: requested)
        if immediate == requested { return Self(current: requested) }
        if let waiting = base.pending, waiting.value == requested {
            return Self(current: immediate, pending: waiting)
        }
        return Self(current: immediate, pending: Pending(value: requested, effectiveAt: now.addingTimeInterval(HallPass.raiseDelay)))
    }

    /// Drops a loosening that has not applied yet.
    func cancellingPending(at now: Date) -> Self { Self(current: normalized(at: now).current) }

    /// What a device carries, given the document's value and the last value it
    /// resolved. An older build re-saves the document without this field, so
    /// absence never erases the last known value (it would otherwise quietly
    /// put a tightened setting back to its default). A value that loosens what
    /// is in force without having waited (written by hand, or by a device that
    /// skipped the delay) becomes a change that waits from now; one already
    /// waiting here for at least as much keeps its date. Tightening and
    /// cancelling apply at once.
    static func resolve(incoming: Self?, lastKnown: Self?, at now: Date) -> Self? {
        guard let incoming else { return lastKnown?.normalized(at: now) }
        guard let lastKnown else { return incoming.normalized(at: now) }
        let known = lastKnown.normalized(at: now)
        let arriving = incoming.normalized(at: now)
        let immediate = known.current.tightened(toward: arriving.current)
        if immediate == arriving.current { return arriving }
        if let waiting = known.pending, waiting.value.tightened(toward: arriving.current) == arriving.current {
            return Self(current: immediate, pending: Pending(value: arriving.current, effectiveAt: waiting.effectiveAt))
        }
        return Self(current: immediate, pending: Pending(value: arriving.current, effectiveAt: now.addingTimeInterval(HallPass.raiseDelay)))
    }
}

typealias CloudHallPassSettings = DelayedLooseningSetting<HallPassCount>
typealias CloudPeekSettings = DelayedLooseningSetting<PeekTerms>

extension DelayedLooseningSetting where Value == HallPassCount {
    static var standard: Self { Self(current: HallPassCount(perWeek: HallPass.defaultPerWeek)) }
    func effectivePerWeek(at now: Date) -> Int { effective(at: now).perWeek }
}

extension DelayedLooseningSetting where Value == PeekTerms {
    static var standard: Self { Self(current: .standard) }
}

/// Keeps each device's last resolved hall-pass and peek settings (see
/// `DelayedLooseningSetting.resolve`). The Mac passes its protected ledger.
enum LocalPassSettingsRetention {
    static let hallPassKey = "holdfast.hall-pass-settings.last-known.v1"
    static let peekKey = "holdfast.peek-settings.last-known.v1"

    static func lastKnown<V>(_ key: String, in defaults: any KeyValueLedger) -> DelayedLooseningSetting<V>? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(DelayedLooseningSetting<V>.self, from: $0) }
    }

    static func resolver<V>(
        key: String,
        defaults: any KeyValueLedger,
        now: @escaping () -> Date = { Date() }
    ) -> (DelayedLooseningSetting<V>?) -> DelayedLooseningSetting<V>? {
        { incoming in
            let resolved = DelayedLooseningSetting<V>.resolve(incoming: incoming, lastKnown: lastKnown(key, in: defaults), at: now())
            if let resolved, let data = try? JSONEncoder().encode(resolved) {
                defaults.set(data, forKey: key)
            }
            return resolved
        }
    }
}

/// Peeks: one per rolling interval, a few minutes long.
enum Peek {
    static let minutesRange = 1...30
    static let intervalHoursRange = 1...24
    static let defaultMinutes = 8
    static let defaultIntervalHours = 8

    static func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int {
        min(range.upperBound, max(range.lowerBound, value))
    }

    /// When the next peek may start: `intervalHours` after the last one
    /// started, or nil when one may start now. `now` is the conservative clock.
    static func availableAt(lastStartedAt: Date?, intervalHours: Int, now: Date) -> Date? {
        guard let lastStartedAt else { return nil }
        let next = lastStartedAt.addingTimeInterval(TimeInterval(clamp(intervalHours, intervalHoursRange)) * 3_600)
        return now < next ? next : nil
    }

    static func unavailableReason(availableAt: Date?, active: LocalPass?, now: Date, format: (Date) -> String) -> String? {
        if let active, active.isActive(at: now) { return "A peek is running until \(format(active.boundedEnd))." }
        if let availableAt { return "Next peek at \(format(availableAt))." }
        return nil
    }

    /// The peek to start, or why not. The groups are checked by the caller's
    /// eligibility (which includes "blocking right now").
    static func validate(
        groupIDs: [UUID],
        terms: PeekTerms,
        lastStartedAt: Date?,
        active: LocalPass?,
        candidates: [HallPassRequest.Candidate],
        startedAt: Date,
        format: (Date) -> String = { "\($0)" }
    ) throws -> LocalPass {
        let next = availableAt(lastStartedAt: lastStartedAt, intervalHours: terms.intervalHours, now: startedAt)
        if let refusal = unavailableReason(availableAt: next, active: active, now: startedAt, format: format) {
            throw HallPassRequest.Refusal(message: refusal)
        }
        try HallPassRequest.checkGroups(groupIDs, candidates: candidates, noun: "peek")
        return LocalPass(kind: .peek, ruleIDs: groupIDs, startedAt: startedAt,
                         endsAt: startedAt.addingTimeInterval(TimeInterval(terms.minutes) * 60))
    }
}

/// Whether a hall pass may pause a group now. The host decides; the screens
/// only show the answer.
enum HallPassEligibility {
    struct Verdict: Equatable, Sendable {
        var ok: Bool
        var reason: String?
        static let eligible = Verdict(ok: true, reason: nil)
    }

    static func evaluate(
        isOnDevice: Bool,
        isEnabled: Bool,
        lockdownUntil: Date?,
        retreatName: String?,
        allowsHallPasses: Bool,
        deviceName: String,
        now: Date
    ) -> Verdict {
        if !isOnDevice { return Verdict(ok: false, reason: "Not on this \(deviceName).") }
        if !isEnabled { return Verdict(ok: false, reason: "This group is off.") }
        if let lockdownUntil, lockdownUntil > now { return Verdict(ok: false, reason: "Held by a lockdown.") }
        if let retreatName { return Verdict(ok: false, reason: "Held by the running Retreat “\(retreatName)”.") }
        if !allowsHallPasses { return Verdict(ok: false, reason: "Hall passes are turned off for this group.") }
        return .eligible
    }
}

/// Checks a request in full. Nothing a screen sends is trusted.
enum HallPassRequest {
    struct Candidate: Equatable, Sendable {
        var id: UUID
        var name: String
        var verdict: HallPassEligibility.Verdict
    }

    struct Refusal: Error, Equatable, LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// Why no pass can be used now, or nil when one can.
    static func unavailableReason(
        allowance: HallPassAllowance,
        active: HallPassActive?,
        now: Date,
        format: (Date) -> String
    ) -> String? {
        if let active, active.isActive(at: now) {
            return "A hall pass is running until \(format(active.boundedEnd)). End it to use another."
        }
        if allowance.perWeek == 0 { return "Hall passes are set to 0 per week." }
        if allowance.left == 0 {
            return "No hall passes left." + (allowance.nextBackAt.map { " The next one comes back \(format($0))." } ?? "")
        }
        return nil
    }

    static func checkGroups(_ groupIDs: [UUID], candidates: [Candidate], noun: String) throws {
        guard !groupIDs.isEmpty else { throw Refusal(message: "Choose at least one group.") }
        guard groupIDs.count <= HallPass.maximumGroups, Set(groupIDs).count == groupIDs.count else {
            throw Refusal(message: "The group list is not valid. Reopen the \(noun) and choose again.")
        }
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in groupIDs {
            guard let candidate = byID[id] else {
                throw Refusal(message: "A chosen group no longer exists. Reopen the \(noun) and choose again.")
            }
            guard candidate.verdict.ok else {
                throw Refusal(message: "\(candidate.name): \(candidate.verdict.reason ?? "a \(noun) cannot pause it now.")")
            }
        }
    }

    /// The pass to start, or the reason it is refused. `startedAt` is the
    /// conservative clock; the end follows from it.
    static func validate(
        groupIDs: [UUID],
        minutes: Int,
        reason: String,
        allowance: HallPassAllowance,
        active: HallPassActive?,
        candidates: [Candidate],
        startedAt: Date,
        format: (Date) -> String = { "\($0)" }
    ) throws -> HallPassActive {
        if let refusal = unavailableReason(allowance: allowance, active: active, now: startedAt, format: format) {
            throw Refusal(message: refusal)
        }
        guard HallPass.durations.contains(minutes) else {
            throw Refusal(message: "Choose 30 minutes, 1, 2, 4 or 8 hours.")
        }
        try checkGroups(groupIDs, candidates: candidates, noun: "hall pass")
        let trimmed = HallPass.trimmedReason(reason)
        let length = trimmed.count
        guard length >= HallPass.minimumReasonCharacters else {
            throw Refusal(message: "Explain what you are doing and why in at least \(HallPass.minimumReasonCharacters) characters (\(length) so far).")
        }
        guard length <= HallPass.maximumReasonCharacters else {
            throw Refusal(message: "Keep the explanation under \(HallPass.maximumReasonCharacters) characters.")
        }
        return LocalPass(kind: .hallPass, ruleIDs: groupIDs, startedAt: startedAt,
                         endsAt: startedAt.addingTimeInterval(TimeInterval(minutes) * 60), reason: trimmed)
    }
}

/// This device's hall-pass or peek use and its running one, in protected
/// storage: the Keychain-backed `MacLockLedger` on the Mac, the app group on
/// the iPhone (out of the person's reach). Never written to any synced store,
/// and kept apart from the temporary-access ledger, budget and backoff.
struct LocalPassLedger {
    /// Uses older than this are dropped: a week plus the longest hall pass
    /// covers every rolling window either kind needs.
    static let retention: TimeInterval = HallPass.returnInterval + HallPass.maximumDuration
    static let maximumUses = 64

    let storage: any KeyValueLedger
    var kind: LocalPassKind = .hallPass

    var usesKey: String { kind == .hallPass ? "hall-pass.uses.v1" : "peek.uses.v1" }
    var activeKey: String { kind == .hallPass ? "hall-pass.active.v1" : "peek.active.v1" }

    func uses() -> [Date] {
        storage.data(forKey: usesKey).flatMap { try? JSONDecoder().decode([Date].self, from: $0) } ?? []
    }

    var lastStartedAt: Date? { uses().max() }

    func active() -> LocalPass? {
        storage.data(forKey: activeKey)
            .flatMap { try? JSONDecoder().decode(LocalPass.self, from: $0) }
            .flatMap { $0.kind == kind ? $0 : nil }
    }

    func allowance(perWeek: Int, now: Date) -> HallPassAllowance {
        HallPassAllowance.evaluate(uses: uses(), perWeek: perWeek, now: now)
    }

    /// Records the use (at the pass's start) and makes it the running one.
    func start(_ pass: LocalPass) {
        var all = uses().filter { pass.startedAt < $0.addingTimeInterval(Self.retention) }
        all.append(pass.startedAt)
        all = Array(all.sorted().suffix(Self.maximumUses))
        storage.set(try? JSONEncoder().encode(all), forKey: usesKey)
        save(pass)
    }

    func save(_ pass: LocalPass?) {
        if let pass, let data = try? JSONEncoder().encode(pass) {
            storage.set(data, forKey: activeKey)
        } else {
            storage.removeObject(forKey: activeKey)
        }
    }

    /// Ends the running one now. The use stays recorded: no refund.
    @discardableResult
    func end() -> LocalPass? {
        let pass = active()
        storage.removeObject(forKey: activeKey)
        return pass
    }

    /// The one in force now, clearing one that has finished.
    func current(at wall: Date, trusted: Date? = nil) -> LocalPass? {
        guard let pass = active() else { return nil }
        if pass.isActive(at: wall, trusted: trusted) { return pass }
        // Not yet started at one clock (it was moved back) keeps the record;
        // anything past its end is finished for good.
        if max(wall, trusted ?? wall) >= pass.boundedEnd { save(nil) }
        return nil
    }
}

typealias HallPassLedger = LocalPassLedger
