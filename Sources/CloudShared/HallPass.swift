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

/// Peek length, the time between peeks, how long a bonus peek's cost lasts
/// and peek downtime: shorter peeks, longer gaps, longer-lasting costs and
/// more downtime are tighter.
struct PeekTerms: DelayedLooseningValue {
    var minutes: Int
    var intervalHours: Int
    var bonusPenaltyDays: Int
    /// Peek downtime windows. Nil only on a value decoded from a build before
    /// downtime, which says nothing about it: the resolver then keeps what
    /// this device last knew (`PeekDowntime.inheriting`). Everywhere else nil
    /// reads as none.
    var downtime: [PeekDowntimeWindow]?
    var effectiveDowntime: [PeekDowntimeWindow] { downtime ?? [] }

    init(minutes: Int, intervalHours: Int, bonusPenaltyDays: Int = Peek.defaultBonusPenaltyDays,
         downtime: [PeekDowntimeWindow]? = []) {
        self.minutes = Peek.clamp(minutes, Peek.minutesRange)
        self.intervalHours = Peek.clamp(intervalHours, Peek.intervalHoursRange)
        self.bonusPenaltyDays = Peek.clamp(bonusPenaltyDays, Peek.bonusPenaltyDaysRange)
        self.downtime = downtime.map(PeekDowntime.bounded)
    }
    /// A document from a build before bonus peeks has no days: the default.
    /// A device that knew a longer value keeps it for four days through
    /// `DelayedLooseningSetting.resolve`, as with any arriving loosening.
    /// One from before downtime has no windows key at all, which is kept
    /// apart from an empty list: only a build that knows downtime can remove
    /// it. A key that is present but unreadable is the whole week, never none.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        var windows: [PeekDowntimeWindow]?
        if values.contains(.downtime) {
            windows = (try? values.decode([PeekDowntimeWindow].self, forKey: .downtime)) ?? [.wholeWeek]
        }
        self.init(minutes: try values.decodeIfPresent(Int.self, forKey: .minutes) ?? Peek.defaultMinutes,
                  intervalHours: try values.decodeIfPresent(Int.self, forKey: .intervalHours) ?? Peek.defaultIntervalHours,
                  bonusPenaltyDays: (try? values.decodeIfPresent(Int.self, forKey: .bonusPenaltyDays)) ?? Peek.defaultBonusPenaltyDays,
                  downtime: windows)
    }
    /// Always writes the windows, so a document from this build says "none"
    /// in so many words.
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(minutes, forKey: .minutes)
        try values.encode(intervalHours, forKey: .intervalHours)
        try values.encode(bonusPenaltyDays, forKey: .bonusPenaltyDays)
        try values.encode(effectiveDowntime, forKey: .downtime)
    }
    private enum CodingKeys: String, CodingKey { case minutes, intervalHours, bonusPenaltyDays, downtime }
    /// "Not said" and "none" are the same setting.
    static func == (lhs: PeekTerms, rhs: PeekTerms) -> Bool {
        lhs.minutes == rhs.minutes && lhs.intervalHours == rhs.intervalHours
            && lhs.bonusPenaltyDays == rhs.bonusPenaltyDays && lhs.effectiveDowntime == rhs.effectiveDowntime
    }
    static var looseningDelay: TimeInterval { Peek.looseningDelay }
    /// Downtime is compared as the minutes of the week it covers. Covering
    /// everything in force (and maybe more) is a tightening and is taken as
    /// written. Covering less keeps what is in force. Anything else (some
    /// added, some removed) takes the union now, so the added part applies at
    /// once and the removed part waits with the rest of the request.
    func tightened(toward requested: PeekTerms) -> PeekTerms {
        let mine = PeekDowntime.coverage(effectiveDowntime), theirs = PeekDowntime.coverage(requested.effectiveDowntime)
        let windows: [PeekDowntimeWindow]
        if theirs.isSuperset(of: mine) { windows = requested.effectiveDowntime }
        else if mine.isSuperset(of: theirs) { windows = effectiveDowntime }
        else { windows = PeekDowntime.union(effectiveDowntime, requested.effectiveDowntime) }
        return PeekTerms(minutes: min(minutes, requested.minutes), intervalHours: max(intervalHours, requested.intervalHours),
                         bonusPenaltyDays: max(bonusPenaltyDays, requested.bonusPenaltyDays), downtime: windows)
    }
    static let standard = PeekTerms(minutes: Peek.defaultMinutes, intervalHours: Peek.defaultIntervalHours)
}

// MARK: - Peek downtime

/// One window of peek downtime, in local civil time. `days` are the days it
/// starts on (1...7, Sunday = 1); `start` and `end` are minutes after local
/// midnight. An end at or before the start crosses midnight into the next
/// day; equal means 24 hours.
struct PeekDowntimeWindow: Codable, Equatable, Hashable, Sendable {
    var days: [Int]
    var start: Int
    var end: Int

    static let minuteRange = 0...1_439
    static let wholeWeek = PeekDowntimeWindow(days: Array(1...7), start: 0, end: 0)

    init(days: [Int], start: Int, end: Int) {
        self.days = Array(Set(days.filter { (1...7).contains($0) })).sorted()
        self.start = Peek.clamp(start, Self.minuteRange)
        self.end = Peek.clamp(end, Self.minuteRange)
    }

    private enum CodingKeys: String, CodingKey { case days, start, end }

    /// A stored window anyone could have edited is read toward the stricter
    /// side, never dropped: unreadable or empty days are every day, and
    /// unreadable times are the whole day.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let days = (try? values.decode([Int].self, forKey: .days)) ?? []
        let start = try? values.decode(Int.self, forKey: .start)
        let end = try? values.decode(Int.self, forKey: .end)
        self.init(days: days, start: start ?? 0, end: start == nil || end == nil ? (start ?? 0) : end!)
        if self.days.isEmpty { self.days = Array(1...7) }
    }

    /// Minutes the window lasts on each of its days: 1...1440.
    var length: Int { end > start ? end - start : end + 1_440 - start }
}

enum PeekDowntime {
    /// Most windows the setting holds when it is saved.
    static let maximumWindows = 16
    /// Words in the passage a bonus peek needs during downtime.
    static let passageWords = 20
    static let minutesPerWeek = 10_080
    /// A time zone this device used keeps counting for this long after it was
    /// last seen: as long as any other loosening of peeks waits.
    static let zoneRetention: TimeInterval = Peek.looseningDelay
    static let maximumZones = 8 // past this, one zone per UTC offset

    /// The minutes of the week (Sunday 00:00 = 0) a set of windows covers.
    struct Coverage: Equatable, Sendable {
        fileprivate var words = [UInt64](repeating: 0, count: (PeekDowntime.minutesPerWeek + 63) / 64)

        func contains(_ minuteOfWeek: Int) -> Bool {
            let index = ((minuteOfWeek % PeekDowntime.minutesPerWeek) + PeekDowntime.minutesPerWeek) % PeekDowntime.minutesPerWeek
            return words[index / 64] & (1 << UInt64(index % 64)) != 0
        }
        fileprivate mutating func insert(_ minuteOfWeek: Int) {
            let index = minuteOfWeek % PeekDowntime.minutesPerWeek
            words[index / 64] |= 1 << UInt64(index % 64)
        }
        var count: Int { words.reduce(0) { $0 + $1.nonzeroBitCount } }
        var isEmpty: Bool { words.allSatisfy { $0 == 0 } }
        func isSuperset(of other: Coverage) -> Bool { zip(words, other.words).allSatisfy { $0 & $1 == $1 } }
        func union(_ other: Coverage) -> Coverage {
            var result = self
            for index in result.words.indices { result.words[index] |= other.words[index] }
            return result
        }
    }

    static func coverage(_ windows: [PeekDowntimeWindow]) -> Coverage {
        var result = Coverage()
        for window in windows {
            for day in window.days where (1...7).contains(day) {
                let first = (day - 1) * 1_440 + window.start
                for offset in 0..<window.length { result.insert(first + offset) }
            }
        }
        return result
    }

    /// At most 64 windows are kept as written; more can only be damage, and
    /// is read as the whole week rather than cut short.
    static func bounded(_ windows: [PeekDowntimeWindow]) -> [PeekDowntimeWindow] {
        windows.count > 64 ? [.wholeWeek] : windows
    }

    /// Both lists together: `current`, then what `added` has that is new.
    /// Past `maximumWindows` it is rewritten as the fewest windows covering
    /// the same minutes.
    static func union(_ current: [PeekDowntimeWindow], _ added: [PeekDowntimeWindow]) -> [PeekDowntimeWindow] {
        var result = current
        for window in added where !result.contains(window) { result.append(window) }
        return result.count > maximumWindows ? canonical(coverage(result)) : result
    }

    /// Windows covering exactly `coverage`: each covered run of a day becomes
    /// a window (a run through midnight belongs to the day it starts on), and
    /// days with the same times share one.
    static func canonical(_ coverage: Coverage) -> [PeekDowntimeWindow] {
        if coverage.count == minutesPerWeek { return [.wholeWeek] }
        var byTimes: [[Int]: [Int]] = [:]
        var order: [[Int]] = []
        var minute = 0
        // Start at a minute that is not covered, so no run is cut in two.
        while coverage.contains(minute) { minute += 1 }
        let origin = minute
        while minute < origin + minutesPerWeek {
            guard coverage.contains(minute) else { minute += 1; continue }
            var end = minute
            while coverage.contains(end) && end - minute < 1_440 { end += 1 }
            let day = (minute % minutesPerWeek) / 1_440 + 1
            let times = [minute % 1_440, end % 1_440]
            if byTimes[times] == nil { order.append(times) }
            byTimes[times, default: []].append(day)
            minute = end
        }
        return order.map { PeekDowntimeWindow(days: byTimes[$0] ?? [], start: $0[0], end: $0[1]) }
    }

    /// One reading of "now": an instant and the zone its local time is read in.
    struct Reading: Equatable, Sendable {
        var date: Date
        var zone: TimeZone
    }

    static func minuteOfWeek(_ date: Date, in zone: TimeZone) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        return ((parts.weekday ?? 1) - 1) * 1_440 + (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }

    /// Downtime is in force when ANY reading falls inside it. The callers
    /// pass every clock they have (wall and trusted) in every zone this
    /// device recently used, so neither moving the clock nor changing the
    /// time zone can open regular peeks.
    static func isActive(_ windows: [PeekDowntimeWindow], readings: [Reading]) -> Bool {
        guard !windows.isEmpty else { return false }
        let covered = coverage(windows)
        return readings.contains { covered.contains(minuteOfWeek($0.date, in: $0.zone)) }
    }

    /// While downtime is in force: when it ends by every reading, as an
    /// instant on `reference`'s clock (normally the wall clock). Nil outside
    /// downtime. Shown to the person; enforcement asks `isActive` each time.
    /// At most seven days ahead (a week that is all downtime never ends).
    static func activeUntil(_ windows: [PeekDowntimeWindow], readings: [Reading], reference: Date) -> Date? {
        guard !windows.isEmpty else { return nil }
        let covered = coverage(windows)
        func remaining(_ reading: Reading, after seconds: TimeInterval) -> TimeInterval {
            let date = reading.date.addingTimeInterval(seconds)
            let start = minuteOfWeek(date, in: reading.zone)
            guard covered.contains(start) else { return 0 }
            var run = 1
            while run < minutesPerWeek, covered.contains(start + run) { run += 1 }
            let intoMinute = date.timeIntervalSince1970 - (date.timeIntervalSince1970 / 60).rounded(.down) * 60
            let length = TimeInterval(run) * 60 - intoMinute
            // The run is in local minutes, so it only holds up to a clock
            // change: go that far, and the next round reads the clock anew.
            if let change = reading.zone.nextDaylightSavingTimeTransition(after: date), change < date.addingTimeInterval(length) {
                return max(1, change.timeIntervalSince(date))
            }
            return max(1, length)
        }
        var ahead: TimeInterval = 0
        let limit = TimeInterval(minutesPerWeek) * 60
        // Leaving one reading's downtime may land inside another's.
        for _ in 0..<(readings.count * 16 + 1) {
            let step = readings.map { remaining($0, after: ahead) }.max() ?? 0
            if step == 0 { break }
            ahead += step
            if ahead >= limit { ahead = limit; break }
        }
        return ahead > 0 ? reference.addingTimeInterval(ahead) : nil
    }

    /// "Peek downtime until 7:00 AM."
    static func refusal(until: Date, format: (Date) -> String) -> String {
        "Peek downtime until \(format(until))."
    }

    /// The windows a `setPeekSettings` names, checked in full: nothing a
    /// screen sends is trusted.
    static func requested(_ value: Any?) throws -> [PeekDowntimeWindow] {
        let invalid = HallPassRequest.Refusal(message: "A downtime window is not valid. Choose its days, a start and an end.")
        guard let list = value as? [[String: Any]] else { throw invalid }
        guard list.count <= maximumWindows else {
            throw HallPassRequest.Refusal(message: "Peek downtime holds at most \(maximumWindows) windows.")
        }
        return try list.map { entry in
            guard let days = entry["days"] as? [Int], !days.isEmpty, days.count <= 7, Set(days).count == days.count,
                  days.allSatisfy({ (1...7).contains($0) }),
                  let start = entry["start"] as? Int, PeekDowntimeWindow.minuteRange.contains(start),
                  let end = entry["end"] as? Int, PeekDowntimeWindow.minuteRange.contains(end) else { throw invalid }
            return PeekDowntimeWindow(days: days, start: start, end: end)
        }
    }

    /// What a device carries when the settings that arrive were written by a
    /// build before downtime (no windows key): its own last known downtime,
    /// in force and waiting, untouched. Such a build can neither add nor
    /// remove downtime, so re-saving the document never erases it. Settings
    /// from a build that knows downtime are returned as they are.
    static func inheriting(_ incoming: CloudPeekSettings, from known: CloudPeekSettings?) -> CloudPeekSettings {
        var result = incoming
        guard incoming.current.downtime == nil else {
            if result.pending?.value.downtime == nil { result.pending?.value.downtime = result.current.effectiveDowntime }
            return result
        }
        let inForce = known?.current.effectiveDowntime ?? []
        result.current.downtime = inForce
        let waiting = known?.pending.flatMap { pending -> DelayedLooseningSetting<PeekTerms>.Pending? in
            coverage(pending.value.effectiveDowntime) == coverage(inForce) ? nil : pending
        }
        if var pending = result.pending {
            pending.value.downtime = waiting?.value.effectiveDowntime ?? inForce
            // One date holds the whole waiting change: the later of the two.
            if let waiting { pending.effectiveAt = max(pending.effectiveAt, waiting.effectiveAt) }
            result.pending = pending
        } else if let waiting {
            var value = result.current
            value.downtime = waiting.value.effectiveDowntime
            result.pending = .init(value: value, effectiveAt: waiting.effectiveAt)
        }
        return result
    }
}

/// The time zones this device recently used, in its protected storage (never
/// synced). Downtime is judged in every one of them, so changing the zone
/// cannot open regular peeks: the old zone keeps counting until it has not
/// been seen for `PeekDowntime.zoneRetention` (four days, the wait every
/// other loosening of peeks has). After real travel that means downtime
/// follows both the old and the new local time for four days.
struct PeekDowntimeZones {
    static let key = "peek.downtime.zones.v1"
    /// A zone still in use is re-stamped at most this often.
    static let refreshInterval: TimeInterval = 3_600

    struct Seen: Codable, Equatable {
        var identifier: String
        var secondsFromGMT: Int
        var lastSeenAt: Date
        var zone: TimeZone? { TimeZone(identifier: identifier) ?? TimeZone(secondsFromGMT: secondsFromGMT) }
    }

    let storage: any KeyValueLedger

    func stored() -> [Seen] {
        storage.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Seen].self, from: $0) } ?? []
    }

    /// Notes `zone` as in use at `now` (the conservative clock, so entries
    /// age no faster than real time) and returns every zone to judge by:
    /// `zone` first, then the others seen within the retention. An entry
    /// stamped in the future (the clock was moved back) still counts.
    @discardableResult
    func observe(_ zone: TimeZone, at now: Date) -> [TimeZone] {
        let before = stored()
        var entries = before.filter { now < $0.lastSeenAt.addingTimeInterval(PeekDowntime.zoneRetention) }
        if let index = entries.firstIndex(where: { $0.identifier == zone.identifier }) {
            if now.timeIntervalSince(entries[index].lastSeenAt) >= Self.refreshInterval {
                entries[index].lastSeenAt = now
                entries[index].secondsFromGMT = zone.secondsFromGMT(for: now)
            }
        } else {
            entries.append(Seen(identifier: zone.identifier, secondsFromGMT: zone.secondsFromGMT(for: now), lastSeenAt: now))
        }
        if entries.count > PeekDowntime.maximumZones {
            // Never evict by age: switching through enough zones would drop
            // the one whose downtime is in force. Only zones telling the same
            // time as one already kept go, so at most one per UTC offset stays.
            var offsets = Set<Int>()
            // The most recently used of them, so its retention is not cut short.
            entries = entries.sorted { $0.lastSeenAt > $1.lastSeenAt }.filter { offsets.insert($0.zone?.secondsFromGMT(for: now) ?? $0.secondsFromGMT).inserted }
        }
        if entries != before { storage.set(try? JSONEncoder().encode(entries), forKey: Self.key) }
        var zones = [zone]
        for entry in entries where entry.identifier != zone.identifier {
            if let other = entry.zone { zones.append(other) }
        }
        return zones
    }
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
    /// what loosens waits `Value.looseningDelay` from now. Asking for the
    /// value already waiting, or for one no looser than it, keeps its date: a
    /// change recorded under an earlier, longer delay keeps the date it was
    /// given, and tightening one part never restarts the wait of another.
    func setting(_ requested: Value, at now: Date) -> Self {
        let base = normalized(at: now)
        let immediate = base.current.tightened(toward: requested)
        if immediate == requested { return Self(current: requested) }
        if let waiting = base.pending, waiting.value.tightened(toward: requested) == requested {
            return Self(current: immediate, pending: Pending(value: requested, effectiveAt: waiting.effectiveAt))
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
            return PeekTerms(minutes: terms.minutes, intervalHours: replacement, bonusPenaltyDays: terms.bonusPenaltyDays,
                             downtime: terms.downtime)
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
            let corrected = isCorrected ? incoming : incoming.map { correct($0, record: record ?? mine, at: now) }
            // A build before downtime says nothing about it: keep what this
            // device knew (or, on a device that knows nothing yet, what a
            // build with downtime last recorded in iCloud).
            let arriving = corrected.map { PeekDowntime.inheriting($0, from: (known ?? record)?.normalized(at: now)) }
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
        downtimeUntil: Date? = nil,
        format: (Date) -> String = { "\($0)" }
    ) throws -> LocalPass {
        // Peek downtime: no regular peek starts, whatever else says it could.
        if let downtimeUntil {
            throw HallPassRequest.Refusal(message: PeekDowntime.refusal(until: downtimeUntil, format: format))
        }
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
    /// when its regular peek comes back (nil: available now). During peek
    /// downtime the regular peek cannot be used, so a bonus peek is offered
    /// whether or not it is still there.
    static func bonusVerdict(otherwise: HallPassEligibility.Verdict, regularAvailableAt: Date?,
                             minutes: Int, inDowntime: Bool = false) -> HallPassEligibility.Verdict {
        guard otherwise.ok else { return otherwise }
        guard regularAvailableAt != nil || inDowntime else { return .init(ok: false, reason: "Your regular peek is available.") }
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
            guard let stored = try? JSONDecoder().decode([PeekUse].self, from: data) else {
                // Damaged peek uses must not hand every group a peek: they
                // count as one use covering every group, now. Written back, so
                // "now" does not move and peeks do return.
                let substitute = [PeekUse(startedAt: Date(), ruleIDs: nil)]
                storage.set(try? JSONEncoder().encode(substitute), forKey: usesKey)
                return substitute
            }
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
        removeFinished(at: wall, trusted: trusted)
        return activePasses().filter { $0.isActive(at: wall, trusted: trusted) }
    }

    /// Removes and returns the finished ones. On iPhone the record is what
    /// brings the shields back, so whoever removes it must restore them.
    @discardableResult
    func removeFinished(at wall: Date, trusted: Date? = nil) -> [LocalPass] {
        // Not yet started at one clock (it was moved back) keeps the record;
        // anything past its end is finished for good.
        let finished = activePasses().filter { max(wall, trusted ?? wall) >= $0.boundedEnd }
        for pass in finished { remove(id: pass.id) }
        return finished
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
