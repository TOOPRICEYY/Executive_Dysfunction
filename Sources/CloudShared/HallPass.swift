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
    /// A bonus peek: taken while the group's regular peek was used, it
    /// records no peek use and adds a synced `PeekPenalty` instead.
    var bonus: Bool = false

    init(id: UUID = UUID(), kind: LocalPassKind = .hallPass, ruleIDs: [UUID], startedAt: Date, endsAt: Date,
         reason: String = "", restoreUsageRuleIDs: [UUID] = [], bonus: Bool = false) {
        self.id = id
        self.kind = kind
        self.ruleIDs = ruleIDs
        self.startedAt = startedAt
        self.endsAt = endsAt
        self.reason = reason
        self.restoreUsageRuleIDs = restoreUsageRuleIDs
        self.bonus = bonus
    }

    private enum CodingKeys: String, CodingKey { case id, kind, ruleIDs, startedAt, endsAt, reason, restoreUsageRuleIDs, bonus }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        kind = (try? values.decodeIfPresent(LocalPassKind.self, forKey: .kind)) ?? .hallPass
        ruleIDs = try values.decode([UUID].self, forKey: .ruleIDs)
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        endsAt = try values.decode(Date.self, forKey: .endsAt)
        reason = try values.decodeIfPresent(String.self, forKey: .reason) ?? ""
        restoreUsageRuleIDs = try values.decodeIfPresent([UUID].self, forKey: .restoreUsageRuleIDs) ?? []
        bonus = (try? values.decodeIfPresent(Bool.self, forKey: .bonus)) ?? false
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
/// `looseningDelay` after it was asked for (seven days for hall passes, four
/// for peek settings).
protocol DelayedLooseningValue: Codable, Equatable, Sendable {
    /// How long a loosening of this setting waits before it applies.
    static var looseningDelay: TimeInterval { get }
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
    static var looseningDelay: TimeInterval { HallPass.raiseDelay }
    func tightened(toward requested: HallPassCount) -> HallPassCount {
        HallPassCount(perWeek: min(perWeek, requested.perWeek))
    }
}

/// Peek length, the time between peeks and how long a bonus peek's cost
/// lasts: shorter peeks, longer gaps and longer-lasting costs are tighter.
struct PeekTerms: DelayedLooseningValue {
    var minutes: Int
    var intervalHours: Int
    var bonusPenaltyDays: Int
    init(minutes: Int, intervalHours: Int, bonusPenaltyDays: Int = Peek.defaultBonusPenaltyDays) {
        self.minutes = Peek.clamp(minutes, Peek.minutesRange)
        self.intervalHours = Peek.clamp(intervalHours, Peek.intervalHoursRange)
        self.bonusPenaltyDays = Peek.clamp(bonusPenaltyDays, Peek.bonusPenaltyDaysRange)
    }
    /// A document from a build before bonus peeks has no days: the default.
    /// A device that knew a longer value keeps it for four days through
    /// `DelayedLooseningSetting.resolve`, as with any arriving loosening.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(minutes: try values.decodeIfPresent(Int.self, forKey: .minutes) ?? Peek.defaultMinutes,
                  intervalHours: try values.decodeIfPresent(Int.self, forKey: .intervalHours) ?? Peek.defaultIntervalHours,
                  bonusPenaltyDays: (try? values.decodeIfPresent(Int.self, forKey: .bonusPenaltyDays)) ?? Peek.defaultBonusPenaltyDays)
    }
    private enum CodingKeys: String, CodingKey { case minutes, intervalHours, bonusPenaltyDays }
    static var looseningDelay: TimeInterval { Peek.looseningDelay }
    func tightened(toward requested: PeekTerms) -> PeekTerms {
        PeekTerms(minutes: min(minutes, requested.minutes), intervalHours: max(intervalHours, requested.intervalHours),
                  bonusPenaltyDays: max(bonusPenaltyDays, requested.bonusPenaltyDays))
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
    /// what loosens waits `Value.looseningDelay` from now. Asking again for
    /// the value already waiting keeps its date, so a change recorded under an
    /// earlier, longer delay keeps the date it was given.
    func setting(_ requested: Value, at now: Date) -> Self {
        let base = normalized(at: now)
        let immediate = base.current.tightened(toward: requested)
        if immediate == requested { return Self(current: requested) }
        if let waiting = base.pending, waiting.value == requested {
            return Self(current: immediate, pending: waiting)
        }
        return Self(current: immediate, pending: Pending(value: requested, effectiveAt: now.addingTimeInterval(Value.looseningDelay)))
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
        return Self(current: immediate, pending: Pending(value: arriving.current, effectiveAt: now.addingTimeInterval(Value.looseningDelay)))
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
/// Peek settings go through `PeekIntervalCorrection.resolver`.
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

/// A one-off correction (build 128): the owner set "Time between peeks" to 23
/// hours by accident, before stricter peek settings asked for confirmation. A
/// time between peeks over 8 hours that was set before this correction becomes
/// 8 hours at once instead of waiting four days. Length, bonus cost days and
/// everything else stay as they are.
///
/// "Before the correction" is decided by who wrote the value, never by a clock:
/// - The synced document carries `peekIntervalCorrected` when a corrected
///   build wrote it. An older build drops the mark when it re-saves, so its
///   23 hours is recognised as old however late it arrives.
/// - A separate iCloud key (`recordKey`) holds the settings a corrected build
///   last wrote. Older builds never touch it. Once it exists, an unmarked long
///   interval is replaced by the interval recorded there, not by 8.
/// - Each device keeps its last value under a new protected key
///   (`correctedKey`). Only the old key's value is ever corrected, and only
///   until the new one exists.
///
/// So it cannot be used later to skip the delay: a longer interval chosen on a
/// corrected build is marked, recorded and kept locally. Re-saving it from an
/// older build gives the recorded interval back, reinstalling reads the record,
/// and no clock is involved. The price: an interval over 8 hours chosen on an
/// older build looks the same as the old mistake, so corrected builds ignore it.
/// Windows has its own (`CorrectPeekInterval` in Workspace.cpp).
enum PeekIntervalCorrection {
    /// Longer than this, and from before the correction, becomes this.
    static let hours = 8
    /// The protected per-device copy written only by corrected builds.
    static let correctedKey = "holdfast.peek-settings.corrected.v1"
    /// The iCloud key, beside the document, written only by corrected builds.
    static let recordKey = "holdfast.peek-settings.corrected-record.v1"

    /// `settings` from an older build, with every interval over 8 hours (in
    /// force or waiting) replaced by the recorded one, or 8 when there is no
    /// record. A waiting change that then changes nothing is dropped; any other
    /// keeps its date.
    static func correct(_ settings: CloudPeekSettings, record: CloudPeekSettings?, at now: Date) -> CloudPeekSettings {
        let replacement = record?.effective(at: now).intervalHours ?? hours
        func corrected(_ terms: PeekTerms) -> PeekTerms {
            guard terms.intervalHours > hours else { return terms }
            return PeekTerms(minutes: terms.minutes, intervalHours: replacement, bonusPenaltyDays: terms.bonusPenaltyDays)
        }
        let base = settings.normalized(at: now)
        return CloudPeekSettings(
            current: corrected(base.current),
            pending: base.pending.map { .init(value: corrected($0.value), effectiveAt: $0.effectiveAt) }
        ).normalized(at: now)
    }

    static func encoded(_ settings: CloudPeekSettings) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(settings)
    }

    static func decoded(_ data: Data?) -> CloudPeekSettings? {
        data.flatMap { try? JSONDecoder().decode(CloudPeekSettings.self, from: $0) }
    }

    /// Like `LocalPassSettingsRetention.resolver`, with the correction applied
    /// first to whatever an older build wrote. The usual rules then decide, so
    /// a loosening still waits four days.
    static func resolver(
        defaults: any KeyValueLedger,
        now: @escaping () -> Date = { Date() }
    ) -> (_ incoming: CloudPeekSettings?, _ isCorrected: Bool, _ record: CloudPeekSettings?) -> CloudPeekSettings? {
        { incoming, isCorrected, record in
            let now = now()
            let mine = decoded(defaults.data(forKey: correctedKey))
            let known = mine ?? decoded(defaults.data(forKey: LocalPassSettingsRetention.peekKey))
                .map { correct($0, record: record, at: now) }
            let arriving = isCorrected ? incoming : incoming.map { correct($0, record: record ?? mine, at: now) }
            let resolved = CloudPeekSettings.resolve(incoming: arriving, lastKnown: known, at: now)
            if let resolved, let data = encoded(resolved) {
                // The old key too, so going back to an older build starts from here.
                for key in [correctedKey, LocalPassSettingsRetention.peekKey] where defaults.data(forKey: key) != data {
                    defaults.set(data, forKey: key)
                }
            }
            return resolved
        }
    }
}

/// Peeks: each Blocking Group has its own, one per rolling interval on this
/// device, a few minutes long. Peeking one group never uses another's.
/// A one-off amnesty for the owner's own testing (build 127, moved in builds
/// 128 and 129; the last move covers peeks that were counted although the Mac
/// filter never received them and so never opened): peek uses and
/// bonus-peek costs that started before this fixed instant are treated as if
/// they never happened, on every device, and pruned wherever they are kept.
/// It is deliberately not a reset path: the cutoff is a fixed past instant, so
/// reinstalling, downgrading or moving the clock cannot repeat it, and every
/// use or cost from then on counts as always. Running peeks are untouched
/// (they are not uses), as are hall passes and temporary access. Windows has
/// the same cutoff (`kPeekAmnestyCutoff` in Workspace.cpp).
let peekAmnestyCutoff = Date(timeIntervalSince1970: 1_797_429_246) // 2026-12-16T13:54:06Z

enum Peek {
    static let minutesRange = 1...30
    static let intervalHoursRange = 1...24
    static let defaultMinutes = 8
    static let defaultIntervalHours = 8
    static let defaultBonusPenaltyDays = 4
    static let bonusPenaltyDaysRange = 1...14
    /// A longer peek, a shorter gap or a shorter-lasting bonus cost waits this
    /// long. A change already waiting keeps the date it was recorded with
    /// (changes asked for before this was four days waited seven).
    static let looseningDelay: TimeInterval = 4 * 86_400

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

    /// When `groupID`'s own peek comes back: `intervalHours` after the last
    /// use that covered it (a use from before peeks were per group covers
    /// every group), or nil when it may peek now.
    static func availableAt(for groupID: UUID, uses: [PeekUse], intervalHours: Int, now: Date) -> Date? {
        availableAt(lastStartedAt: uses.filter { $0.covers(groupID) }.map(\.startedAt).max(),
                    intervalHours: intervalHours, now: now)
    }

    /// Why `groupID`'s own peek cannot start now, or nil when it can.
    static func unavailableReason(for groupID: UUID, availableAt: Date?, active: [LocalPass], now: Date,
                                  format: (Date) -> String) -> String? {
        if let running = active.first(where: { $0.ruleIDs.contains(groupID) && $0.isActive(at: now) }) {
            return "A peek is running until \(format(running.boundedEnd))."
        }
        if let availableAt { return "Next peek at \(format(availableAt))." }
        return nil
    }

    /// The peek to start on one group, or why not. The group is checked by
    /// the caller's eligibility (which includes "blocking right now").
    static func validate(
        groupID: UUID,
        terms: PeekTerms,
        uses: [PeekUse],
        active: [LocalPass],
        candidates: [HallPassRequest.Candidate],
        startedAt: Date,
        penaltyMinutes: Int = 0,
        format: (Date) -> String = { "\($0)" }
    ) throws -> LocalPass {
        try HallPassRequest.checkGroups([groupID], candidates: candidates, noun: "peek")
        let next = availableAt(for: groupID, uses: uses, intervalHours: terms.intervalHours, now: startedAt)
        if let refusal = unavailableReason(for: groupID, availableAt: next, active: active, now: startedAt, format: format) {
            let name = candidates.first { $0.id == groupID }?.name
            throw HallPassRequest.Refusal(message: name.map { "\($0): \(refusal)" } ?? refusal)
        }
        let minutes = effectiveMinutes(configured: terms.minutes, penaltyMinutes: penaltyMinutes)
        return LocalPass(kind: .peek, ruleIDs: [groupID], startedAt: startedAt,
                         endsAt: startedAt.addingTimeInterval(TimeInterval(minutes) * 60))
    }

    // MARK: Bonus peeks

    /// The length every peek has now: the setting less every unexpired bonus
    /// peek cost, never under one minute.
    static func effectiveMinutes(configured: Int, penaltyMinutes: Int) -> Int {
        max(minutesRange.lowerBound, clamp(configured, minutesRange) - max(0, penaltyMinutes))
    }

    /// What a bonus peek of `minutes` costs: ceil(minutes / 5).
    static func bonusCost(minutes: Int) -> Int { (max(1, minutes) + 4) / 5 }

    /// The length peeks would have after paying for a bonus peek now, or nil
    /// when paying would take them under one minute.
    static func lengthAfterBonus(minutes: Int) -> Int? {
        let after = minutes - bonusCost(minutes: minutes)
        return after >= minutesRange.lowerBound ? after : nil
    }

    /// Whether a group can take a bonus peek now. `otherwise` is its
    /// regular-peek verdict judged without its own interval (eligible, not in
    /// the hall pass, no peek running, blocking now); `regularAvailableAt` is
    /// when its regular peek comes back (nil: available now).
    static func bonusVerdict(otherwise: HallPassEligibility.Verdict, regularAvailableAt: Date?,
                             minutes: Int) -> HallPassEligibility.Verdict {
        guard otherwise.ok else { return otherwise }
        guard regularAvailableAt != nil else { return .init(ok: false, reason: "Your regular peek is available.") }
        guard lengthAfterBonus(minutes: minutes) != nil else { return .init(ok: false, reason: "Peeks are already at 1 minute.") }
        return .eligible
    }

    /// The bonus peek to start on one group and the cost it adds, or why not.
    /// `candidates` carry each group's bonus verdict.
    static func validateBonus(
        groupID: UUID,
        terms: PeekTerms,
        penaltyMinutes: Int,
        active: [LocalPass],
        candidates: [HallPassRequest.Candidate],
        startedAt: Date,
        deviceID: UUID
    ) throws -> (pass: LocalPass, penalty: PeekPenalty) {
        try HallPassRequest.checkGroups([groupID], candidates: candidates, noun: "bonus peek")
        if active.contains(where: { $0.ruleIDs.contains(groupID) && $0.isActive(at: startedAt) }) {
            throw HallPassRequest.Refusal(message: "A peek is already running on this group.")
        }
        let minutes = effectiveMinutes(configured: terms.minutes, penaltyMinutes: penaltyMinutes)
        guard lengthAfterBonus(minutes: minutes) != nil else {
            throw HallPassRequest.Refusal(message: "Peeks are already at 1 minute.")
        }
        let pass = LocalPass(kind: .peek, ruleIDs: [groupID], startedAt: startedAt,
                             endsAt: startedAt.addingTimeInterval(TimeInterval(minutes) * 60), bonus: true)
        let penalty = PeekPenalty(id: pass.id, startedAt: startedAt, minutes: bonusCost(minutes: minutes),
                                  expiresAt: startedAt.addingTimeInterval(TimeInterval(terms.bonusPenaltyDays) * 86_400),
                                  deviceID: deviceID)
        return (pass, penalty)
    }

    /// The one group a `usePeek` names: `groupID`, or an older screen's
    /// `groupIDs` with exactly one element. More than one is refused: a peek
    /// covers one group.
    static func requestedGroupID(_ command: [String: Any]) throws -> UUID {
        let text: String?
        if let single = command["groupID"] as? String {
            text = single
        } else if let list = command["groupIDs"] as? [String] {
            guard list.count <= 1 else {
                throw HallPassRequest.Refusal(message: "A peek covers one group. Peek at each group on its own.")
            }
            text = list.first
        } else {
            text = nil
        }
        guard let text else { throw HallPassRequest.Refusal(message: "Choose a group to peek at.") }
        guard let id = UUID(uuidString: text) else {
            throw HallPassRequest.Refusal(message: "A chosen group no longer exists. Reopen the peek and choose again.")
        }
        return id
    }
}

/// One recorded peek start on this device. `ruleIDs` is nil for a use
/// recorded before peeks were per group: it named no group, so it counts
/// against every group until it ages out.
struct PeekUse: Codable, Equatable, Sendable {
    var startedAt: Date
    var ruleIDs: [UUID]?

    func covers(_ ruleID: UUID) -> Bool { ruleIDs?.contains(ruleID) ?? true }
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

/// This device's hall-pass or peek use and its running ones, in protected
/// storage: the Keychain-backed `MacLockLedger` on the Mac, the app group on
/// the iPhone (out of the person's reach). Never written to any synced store,
/// and kept apart from the temporary-access ledger, budget and backoff.
///
/// A hall pass runs one at a time. Peeks are per group, so several may run
/// at once (one per group), and each use records the group it covered.
struct LocalPassLedger {
    /// Uses older than this are dropped: a week plus the longest hall pass
    /// covers every rolling window either kind needs.
    static let retention: TimeInterval = HallPass.returnInterval + HallPass.maximumDuration
    static let maximumUses = 64

    let storage: any KeyValueLedger
    var kind: LocalPassKind = .hallPass

    var usesKey: String { kind == .hallPass ? "hall-pass.uses.v1" : "peek.uses.v2" }
    var activeKey: String { kind == .hallPass ? "hall-pass.active.v1" : "peek.active.v2" }
    /// Before peeks were per group: one device-wide list of start dates and
    /// one running peek. Read (never written) while the v2 keys are absent.
    static let legacyPeekUsesKey = "peek.uses.v1"
    static let legacyPeekActiveKey = "peek.active.v1"

    /// The stored bytes of both keys, to put back if starting fails.
    struct Snapshot { fileprivate var uses: Data?; fileprivate var active: Data? }
    func snapshot() -> Snapshot { Snapshot(uses: storage.data(forKey: usesKey), active: storage.data(forKey: activeKey)) }
    func restore(_ snapshot: Snapshot) {
        storage.set(snapshot.uses, forKey: usesKey)
        storage.set(snapshot.active, forKey: activeKey)
    }
    /// Gives the use back only; the running passes stay as they are now.
    func restoreUses(_ snapshot: Snapshot) { storage.set(snapshot.uses, forKey: usesKey) }

    /// Start dates of every recorded use.
    func uses() -> [Date] {
        kind == .peek ? peekUses().map(\.startedAt) : decodedDates(usesKey)
    }

    /// Peeks: each recorded use with the groups it covered. Upgrading from a
    /// device-wide peek never grants one: a legacy use counts against the
    /// groups of the legacy running peek it started, or against every group.
    func peekUses() -> [PeekUse] {
        if let data = storage.data(forKey: usesKey) {
            guard let stored = try? JSONDecoder().decode([PeekUse].self, from: data) else { return Self.unreadablePeekUses(data) }
            // The one-off amnesty (`peekAmnestyCutoff`): earlier uses never
            // count, and are dropped from the store the first time they are read.
            let kept = stored.filter { $0.startedAt >= peekAmnestyCutoff }
            if kept.count != stored.count { storage.set(try? JSONEncoder().encode(kept), forKey: usesKey) }
            return kept
        }
        let legacyActive = decodedPass(Self.legacyPeekActiveKey)
        var result = decodedDates(Self.legacyPeekUsesKey).map { date in
            PeekUse(startedAt: date, ruleIDs: legacyActive?.startedAt == date ? legacyActive?.ruleIDs : nil)
        }
        if let legacyActive, !result.contains(where: { $0.startedAt == legacyActive.startedAt }) {
            result.append(PeekUse(startedAt: legacyActive.startedAt, ruleIDs: legacyActive.ruleIDs))
        }
        return result.filter { $0.startedAt >= peekAmnestyCutoff }
    }

    /// Damaged peek uses must not hand every group a peek: read them as one
    /// use covering every group, now.
    private static func unreadablePeekUses(_ data: Data) -> [PeekUse] { [PeekUse(startedAt: Date(), ruleIDs: nil)] }

    var lastStartedAt: Date? { uses().max() }

    /// Every stored pass of this kind (running or not yet cleared).
    func activePasses() -> [LocalPass] {
        let passes: [LocalPass]
        if kind == .peek {
            if let data = storage.data(forKey: activeKey) {
                passes = (try? JSONDecoder().decode([LocalPass].self, from: data)) ?? []
            } else {
                passes = decodedPass(Self.legacyPeekActiveKey).map { [$0] } ?? []
            }
        } else {
            passes = decodedPass(activeKey).map { [$0] } ?? []
        }
        return passes.filter { $0.kind == kind }
    }

    /// The stored pass (a hall pass; the first peek).
    func active() -> LocalPass? { activePasses().first }

    func active(id: UUID) -> LocalPass? { activePasses().first { $0.id == id } }

    func allowance(perWeek: Int, now: Date) -> HallPassAllowance {
        HallPassAllowance.evaluate(uses: uses(), perWeek: perWeek, now: now)
    }

    /// Records the use (at the pass's start) and makes it a running one.
    func start(_ pass: LocalPass) {
        if kind == .peek {
            // A bonus peek leaves the group's regular peek timer alone.
            if !pass.bonus {
                var all = peekUses().filter { pass.startedAt < $0.startedAt.addingTimeInterval(Self.retention) }
                all.append(PeekUse(startedAt: pass.startedAt, ruleIDs: pass.ruleIDs))
                storage.set(try? JSONEncoder().encode(Self.compacted(all)), forKey: usesKey)
            }
            // Finished peeks are dropped; the others keep running beside it.
            var running = activePasses().filter { $0.id != pass.id && pass.startedAt < $0.boundedEnd }
            running.append(pass)
            write(running)
        } else {
            var all = uses().filter { pass.startedAt < $0.addingTimeInterval(Self.retention) }
            all.append(pass.startedAt)
            all = Array(all.sorted().suffix(Self.maximumUses))
            storage.set(try? JSONEncoder().encode(all), forKey: usesKey)
            save(pass)
        }
    }

    /// Only the latest use per group (and the latest legacy use) decides when
    /// a peek comes back, so the list never outgrows the groups.
    static func compacted(_ uses: [PeekUse]) -> [PeekUse] {
        var seen = Set<UUID>()
        var legacySeen = false
        var kept: [PeekUse] = []
        for use in uses.sorted(by: { $0.startedAt > $1.startedAt }) {
            if let ids = use.ruleIDs {
                let fresh = ids.filter { !seen.contains($0) }
                guard !fresh.isEmpty else { continue }
                seen.formUnion(fresh)
            } else {
                guard !legacySeen else { continue }
                legacySeen = true
            }
            kept.append(use)
        }
        return kept.sorted { $0.startedAt < $1.startedAt }
    }

    /// Stores `pass`, replacing the stored one with its id (a hall pass:
    /// replacing the stored one).
    func save(_ pass: LocalPass) {
        if kind == .peek {
            var passes = activePasses().filter { $0.id != pass.id }
            passes.append(pass)
            write(passes)
        } else if let data = try? JSONEncoder().encode(pass) {
            storage.set(data, forKey: activeKey)
        }
    }

    func remove(id: UUID) {
        if kind == .peek {
            write(activePasses().filter { $0.id != id })
        } else if active()?.id == id {
            storage.removeObject(forKey: activeKey)
        }
    }

    /// Undoes `start` for a pass that never opened: it stops running and the
    /// use it recorded comes back. Only for a proven failure to open.
    func giveBack(_ pass: LocalPass) {
        remove(id: pass.id)
        guard !pass.bonus else { return }
        if kind == .peek {
            let used = PeekUse(startedAt: pass.startedAt, ruleIDs: pass.ruleIDs)
            storage.set(try? JSONEncoder().encode(peekUses().filter { $0 != used }), forKey: usesKey)
        } else {
            var all = uses()
            if let index = all.firstIndex(of: pass.startedAt) { all.remove(at: index) }
            storage.set(try? JSONEncoder().encode(all), forKey: usesKey)
        }
    }

    /// Ends the running one with `id` (nil: every one) now. The use stays
    /// recorded: no refund.
    @discardableResult
    func end(id: UUID? = nil) -> LocalPass? {
        let passes = activePasses().filter { id == nil || $0.id == id }
        if let id { remove(id: id) } else if kind == .peek { write([]) } else { storage.removeObject(forKey: activeKey) }
        return passes.first
    }

    /// The ones in force now, clearing those that have finished.
    func currentPasses(at wall: Date, trusted: Date? = nil) -> [LocalPass] {
        var running: [LocalPass] = []
        for pass in activePasses() {
            if pass.isActive(at: wall, trusted: trusted) {
                running.append(pass)
            } else if max(wall, trusted ?? wall) >= pass.boundedEnd {
                // Not yet started at one clock (it was moved back) keeps the
                // record; anything past its end is finished for good.
                remove(id: pass.id)
            }
        }
        return running
    }

    /// The one in force now (a hall pass; the first peek).
    func current(at wall: Date, trusted: Date? = nil) -> LocalPass? {
        currentPasses(at: wall, trusted: trusted).first
    }

    private func write(_ passes: [LocalPass]) {
        storage.set(try? JSONEncoder().encode(passes), forKey: activeKey)
    }

    private func decodedDates(_ key: String) -> [Date] {
        storage.data(forKey: key).flatMap { try? JSONDecoder().decode([Date].self, from: $0) } ?? []
    }

    private func decodedPass(_ key: String) -> LocalPass? {
        storage.data(forKey: key).flatMap { try? JSONDecoder().decode(LocalPass.self, from: $0) }
    }
}

typealias HallPassLedger = LocalPassLedger

// MARK: - Bonus peek costs

/// One bonus peek's cost: `minutes` off every peek until `expiresAt`. Synced
/// between a person's Apple devices (append-only, see `PeekPenaltyLedger`);
/// the id is the bonus peek's own.
struct PeekPenalty: Codable, Equatable, Sendable {
    var id: UUID
    var startedAt: Date
    var minutes: Int
    var expiresAt: Date
    var deviceID: UUID

    static let maximumMinutes = Peek.minutesRange.upperBound
    static let maximumLifetime: TimeInterval = TimeInterval(Peek.bonusPenaltyDaysRange.upperBound) * 86_400
    static let futureSkew: TimeInterval = 5 * 60

    /// Out-of-bounds values are clamped toward the stricter reading, never
    /// dropped: a record anyone could edit must never loosen anything.
    func clamped(now: Date) -> PeekPenalty {
        var value = self
        value.startedAt = min(startedAt, now.addingTimeInterval(Self.futureSkew))
        value.minutes = min(Self.maximumMinutes, max(1, minutes))
        value.expiresAt = min(expiresAt, value.startedAt.addingTimeInterval(Self.maximumLifetime))
        return value
    }

    func isUnexpired(at now: Date) -> Bool { now < expiresAt }
}

/// Every known bonus peek cost, as a union by id. Merging never removes a
/// record and never lowers one: the same id seen twice keeps the larger
/// minutes and the later expiry. Records go only once expired by the
/// caller's conservative (earlier) clock.
struct PeekPenaltyLedger: Codable, Equatable, Sendable {
    static let maximumRecords = 256

    var records: [UUID: PeekPenalty] = [:]

    init(records: [PeekPenalty] = [], now: Date = Date()) {
        for record in records { insert(record, now: now) }
    }

    mutating func insert(_ incoming: PeekPenalty, now: Date) {
        // The one-off amnesty (`peekAmnestyCutoff`): a cost taken before it
        // never enters a ledger, so no copy (local, protected or iCloud) can
        // bring it back in a union.
        guard incoming.startedAt >= peekAmnestyCutoff else { return }
        let record = incoming.clamped(now: now)
        guard let existing = records[record.id] else { records[record.id] = record; return }
        var merged = existing
        merged.minutes = max(existing.minutes, record.minutes)
        merged.startedAt = max(existing.startedAt, record.startedAt)
        merged.expiresAt = max(existing.expiresAt, record.expiresAt)
        records[record.id] = merged
    }

    mutating func merge(_ other: PeekPenaltyLedger, now: Date) {
        for record in other.records.values { insert(record, now: now) }
    }

    /// Drops what has expired by `now`. Past the record bound, the soonest to
    /// expire go first (each still counts in full until then on a device that
    /// kept it); a person cannot reach the bound by bonus peeks alone, since
    /// they stop once peeks are at one minute.
    mutating func prune(now: Date) {
        records = records.filter { $0.value.isUnexpired(at: now) }
        if records.count > Self.maximumRecords {
            let kept = records.values.sorted { $0.expiresAt > $1.expiresAt }.prefix(Self.maximumRecords)
            records = Dictionary(uniqueKeysWithValues: kept.map { ($0.id, $0) })
        }
    }

    /// The unexpired costs, soonest expiry first.
    func unexpired(at now: Date) -> [PeekPenalty] {
        records.values.filter { $0.isUnexpired(at: now) }
            .sorted { ($0.expiresAt, $0.id.uuidString) < ($1.expiresAt, $1.id.uuidString) }
    }

    func totalMinutes(at now: Date) -> Int { unexpired(at: now).reduce(0) { $0 + $1.minutes } }
}
