import Foundation

/// A span of time during which a group's schedule blocks.
struct BlockingInterval: Equatable, Sendable {
    var start: Date
    var end: Date
}

/// Turns weekly clock windows into concrete dated intervals.
///
/// Times are placed by clock components, not by elapsed minutes from
/// midnight, so a 09:00 window stays at 09:00 on daylight-saving days.
enum ScheduleTimeline {
    static func intervals(
        windows: [CloudTimeWindow],
        from: Date,
        to: Date,
        calendar: Calendar = .current
    ) -> [BlockingInterval] {
        guard from < to else { return [] }
        var raw: [BlockingInterval] = []
        let firstDay = calendar.startOfDay(for: from)
        // One day earlier catches overnight windows that started yesterday.
        var day = calendar.date(byAdding: .day, value: -1, to: firstDay) ?? firstDay
        while day < to {
            let weekday = calendar.component(.weekday, from: day)
            for window in windows where window.weekdays.contains(weekday) {
                guard let start = clockDate(day, minutes: window.startMinutes, calendar: calendar) else { continue }
                let endDay = window.endMinutes > window.startMinutes
                    ? day
                    : (calendar.date(byAdding: .day, value: 1, to: day) ?? day)
                guard let end = clockDate(endDay, minutes: window.endMinutes, calendar: calendar), end > start else { continue }
                raw.append(BlockingInterval(start: start, end: end))
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return clip(merge(raw), from: from, to: to)
    }

    static func merge(_ intervals: [BlockingInterval]) -> [BlockingInterval] {
        var merged: [BlockingInterval] = []
        for interval in intervals.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1].end = max(last.end, interval.end)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    private static func clip(_ intervals: [BlockingInterval], from: Date, to: Date) -> [BlockingInterval] {
        intervals.compactMap {
            let start = max($0.start, from), end = min($0.end, to)
            return start < end ? BlockingInterval(start: start, end: end) : nil
        }
    }

    /// `minutes` of 1440 means the following midnight.
    private static func clockDate(_ day: Date, minutes: Int, calendar: Calendar) -> Date? {
        guard (0...1_440).contains(minutes) else { return nil }
        if minutes == 1_440 { return calendar.date(byAdding: .day, value: 1, to: day) }
        return calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day)
    }
}

/// What a Blocking Group is doing right now, in words a person can act on.
///
/// The dashboard used to say "Schedule enabled · Baseline", which answers a
/// configuration question. The question people open the app with is "is this
/// blocking right now, and until when?".
enum GroupNowState: Equatable, Sendable {
    case lockdown(until: Date)
    case paused(until: Date)
    /// `until` is nil when the block does not end within the look-ahead.
    case blocking(until: Date?)
    case upcoming(at: Date)
    /// Blocking now, with granted temporary access that opens at `opensAt`
    /// once its wait is over. It is a blocking state in every count and lane.
    case waiting(opensAt: Date)
    case idle
    case off

    var isBlocking: Bool {
        switch self {
        case .lockdown, .blocking, .waiting: true
        default: false
        }
    }

    /// Sort order for lists: what is in force first, then what comes soonest.
    var sortRank: Int {
        switch self {
        case .lockdown: 0
        case .blocking, .waiting: 1
        case .paused: 2
        case .upcoming: 3
        case .idle: 4
        case .off: 5
        }
    }

    /// When this state next changes, if that is known.
    var changesAt: Date? {
        switch self {
        case let .lockdown(until), let .paused(until): until
        case let .blocking(until): until
        case let .upcoming(at): at
        case let .waiting(opensAt): opensAt
        case .idle, .off: nil
        }
    }
}

enum GroupNowStatus {
    static let lookAhead: TimeInterval = 8 * 86_400

    static func evaluate(
        isEnabled: Bool,
        windows: [CloudTimeWindow],
        now: Date,
        allowanceUntil: Date? = nil,
        lockdownUntil: Date? = nil,
        accessOpensAt: Date? = nil,
        usageShieldActive: Bool = false,
        calendar: Calendar = .current
    ) -> GroupNowState {
        if let lockdownUntil, lockdownUntil > now { return .lockdown(until: lockdownUntil) }
        guard isEnabled else { return .off }
        let horizon = now.addingTimeInterval(lookAhead)
        var intervals = ScheduleTimeline.intervals(windows: windows, from: now, to: horizon, calendar: calendar)
        // Match the daily monitor's 23:59 end, merging overlapping scheduled
        // blocks. Only a shield already applied by the monitor counts.
        if usageShieldActive, let day = calendar.dateInterval(of: .day, for: now) {
            let reset = day.end.addingTimeInterval(-60)
            intervals.append(.init(start: now, end: reset > now ? reset : day.end))
            intervals = ScheduleTimeline.merge(intervals)
        }
        if let allowanceUntil, allowanceUntil > now {
            return .paused(until: allowanceUntil)
        }
        if let current = intervals.first(where: { $0.start <= now && now < $0.end }) {
            // A grant inside its wait changes nothing about enforcement; it is
            // named only when it will open before this block ends on its own.
            if let accessOpensAt, accessOpensAt > now, accessOpensAt < current.end {
                return .waiting(opensAt: accessOpensAt)
            }
            return .blocking(until: current.end >= horizon ? nil : current.end)
        }
        if let next = intervals.first(where: { $0.start > now }) {
            return .upcoming(at: next.start)
        }
        return .idle
    }

    /// `coveredBy` names a group that is blocking this one's targets right now.
    /// It changes the sentence rather than appending to it: a row that is idle
    /// on its own schedule while its sites are unreachable has to lead with the
    /// part the reader can act on.
    static func headline(
        _ state: GroupNowState,
        now: Date,
        calendar: Calendar = .current,
        coveredBy holder: GroupCoverage.Holder?
    ) -> String {
        let base = headline(state, now: now, calendar: calendar)
        guard let holder, !state.isBlocking else { return base }
        let whole = "blocked now by \(holder.name)"
        let part = "some sites blocked now by \(holder.name)"
        switch state {
        case .off:
            return "Off · \(holder.isComplete ? whole : part)"
        case .paused:
            // The pause bought nothing if the same sites are held elsewhere.
            return holder.isComplete
                ? "Paused · still \(whole)"
                : "\(base) · \(part)"
        case let .upcoming(at):
            let lead = sentenceCased(holder.isComplete ? whole : part)
            return "\(lead) · own block \(moment(at, now: now, calendar: calendar))"
        case .idle:
            return holder.isComplete
                ? sentenceCased(whole)
                : "\(sentenceCased(part)) · no block of its own this week"
        case .blocking, .lockdown, .waiting:
            return base
        }
    }

    static func headline(_ state: GroupNowState, now: Date, calendar: Calendar = .current) -> String {
        switch state {
        case let .lockdown(until):
            "Locked down · until \(moment(until, now: now, calendar: calendar))"
        case let .paused(until):
            "Paused · blocks again \(moment(until, now: now, calendar: calendar, preposition: true))"
        case let .blocking(until):
            until.map { "Blocking now · until \(moment($0, now: now, calendar: calendar))" } ?? "Blocking now · always on"
        case let .upcoming(at):
            "Next block · \(moment(at, now: now, calendar: calendar))"
        case let .waiting(opensAt):
            "Access opens \(moment(opensAt, now: now, calendar: calendar, preposition: true)) · blocking until then"
        case .idle:
            "No blocks in the next week"
        case .off:
            "Off"
        }
    }

    /// The reason a scheduled block is not shown as blocking. "not enforced" is a
    /// fact (enforcement is off). A Mac filter that is on but applying, stale or
    /// behind may still be blocking, so there the honest word is "not confirmed".
    static let notEnforced = "not enforced"
    static let notConfirmed = "not confirmed"

    /// A schedule is only a plan until the device confirms it is enforcing it.
    /// While it is not, a group in a blocking window must not read "Blocking now".
    static func headline(
        _ state: GroupNowState,
        now: Date,
        calendar: Calendar = .current,
        coveredBy holder: GroupCoverage.Holder?,
        enforced: Bool,
        unenforcedNote note: String = GroupNowStatus.notEnforced
    ) -> String {
        guard !enforced, state.isBlocking else {
            return headline(state, now: now, calendar: calendar, coveredBy: holder)
        }
        let what: String
        if case .lockdown = state { what = "Lockdown" } else { what = "Scheduled" }
        return state.changesAt.map { "\(what) until \(moment($0, now: now, calendar: calendar)) · \(note)" }
            ?? "\(what) now · \(note)"
    }

    private static func sentenceCased(_ value: String) -> String {
        guard let first = value.first else { return value }
        return String(first).uppercased() + String(value.dropFirst())
    }

    /// "14:00", "tomorrow 09:00", "Fri 09:00". With `preposition`, "at 14:00".
    static func moment(_ date: Date, now: Date, calendar: Calendar = .current, preposition: Bool = false) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return preposition ? "at \(time)" : time }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow \(time)"
        }
        // A weekday alone names only the coming six days; further out (a long
        // lockdown) or already past, the date is said so it is not misread.
        if date > now, let week = calendar.date(byAdding: .day, value: 7, to: calendar.startOfDay(for: now)), date < week {
            let weekday = date.formatted(.dateTime.weekday(.abbreviated))
            return "\(weekday) \(time)"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let day = sameYear
            ? date.formatted(.dateTime.month(.abbreviated).day())
            : date.formatted(.dateTime.month(.abbreviated).day().year())
        return "\(day), \(time)"
    }
}

/// One line that answers "what is happening, and what happens next?".
struct DashboardNowSummary: Equatable, Sendable {
    struct Group: Equatable, Sendable {
        var name: String
        var state: GroupNowState
        /// False when this device cannot confirm the group is enforced here
        /// (no targets for this device, or enforcement unconfirmed). Such a
        /// group never counts toward "blocking now" or the next change.
        var isEnforced: Bool = true
    }

    var blockingCount: Int
    var pausedCount: Int
    var nextChange: Date?
    var nextChangeDescription: String?

    init(groups all: [Group]) {
        let groups = all.filter(\.isEnforced)
        blockingCount = groups.filter { $0.state.isBlocking }.count
        pausedCount = groups.filter { if case .paused = $0.state { return true } else { return false } }.count
        let next = groups.compactMap { group -> (Date, String)? in
            guard let date = group.state.changesAt else { return nil }
            let verb: String
            switch group.state {
            case .upcoming: verb = "starts"
            case .paused: verb = "resumes"
            case .waiting: verb = "access opens"
            default: verb = "ends"
            }
            return (date, "\(group.name) \(verb)")
        }.min { $0.0 < $1.0 }
        nextChange = next?.0
        nextChangeDescription = next?.1
    }

    var headline: String {
        switch (blockingCount, pausedCount) {
        case (0, 0): "Nothing is blocked right now"
        case (0, _): "\(HoldfastPresentation.count(pausedCount, "group")) paused"
        default: "\(HoldfastPresentation.count(blockingCount, "group")) blocking now"
        }
    }

    func nextLine(now: Date, calendar: Calendar = .current) -> String? {
        guard let nextChange, let nextChangeDescription else { return nil }
        return "Next: \(nextChangeDescription) \(GroupNowStatus.moment(nextChange, now: now, calendar: calendar, preposition: true))"
    }
}

/// Which group is actually holding a target right now.
///
/// A group whose own schedule is idle can still have every one of its sites
/// unreachable, because a different group that is blocking right now lists the
/// same target. The dashboard used to answer that row with "Next block ·
/// tomorrow", which reads as an invitation to go and look. This finds the
/// group with its foot against the door so the row can say so.
///
/// Only portable targets can be compared. Screen Time selections are opaque
/// tokens that never leave the device that minted them, so two groups that
/// overlap solely in app selections cannot be seen to overlap here, and such a
/// row keeps its own schedule's wording.
enum GroupCoverage {
    /// The group holding this one's targets, and whether it holds all of them.
    struct Holder: Equatable, Sendable {
        var name: String
        var isComplete: Bool
    }

    /// One row's side of the question.
    struct Subject: Equatable, Sendable {
        var id: UUID
        var name: String
        /// Retreat copies share their source group's name. Saying which one is
        /// holding the door matters when both are on screen.
        var isRetreatCopy: Bool
        var isBlockingNow: Bool
        /// An allow-list group blocks everything it does not name, so it covers
        /// every other group's web targets while it runs.
        var isAllowListFortress: Bool
        var targets: Set<String>
    }

    /// Lowercased, trimmed, without a trailing dot or a leading `www.`: `www.`
    /// is a spelling of the same site, not a different target. Nil when empty.
    static func normalizedDomain(_ domain: String) -> String? {
        var value = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasSuffix(".") { value.removeLast() }
        if value.hasPrefix("www.") { value = String(value.dropFirst(4)) }
        return value.isEmpty ? nil : value
    }

    /// Portable targets, namespaced so a domain can never collide with a
    /// category or a bundle identifier.
    static func targets(
        domains: [String],
        websiteCategories: Set<String>,
        applicationIdentifiers: Set<String>
    ) -> Set<String> {
        var value = Set<String>()
        for domain in domains {
            guard let site = normalizedDomain(domain) else { continue }
            value.insert("site:" + site)
        }
        for category in websiteCategories { value.insert("category:" + category.lowercased()) }
        for identifier in applicationIdentifiers { value.insert("app:" + identifier.lowercased()) }
        return value
    }

    static func targets(of targets: CloudBlockingTargets?) -> Set<String> {
        guard let targets else { return [] }
        return self.targets(
            domains: targets.domains.map(\.domain),
            websiteCategories: targets.websiteCategories,
            applicationIdentifiers: targets.macApplicationIdentifiers
        )
    }

    static func targets(of rule: CloudRulePreference) -> Set<String> {
        targets(
            domains: rule.domains.map(\.domain),
            websiteCategories: rule.websiteCategories,
            applicationIdentifiers: rule.macApplicationIdentifiers
        )
    }

    /// `result[id]` names a group blocking some or all of that group's targets
    /// right now. Groups that are themselves blocking are left out: their own
    /// row already says what is happening.
    static func holders(for subjects: [Subject]) -> [UUID: Holder] {
        let blocking = subjects.filter { $0.isBlockingNow && (!$0.targets.isEmpty || $0.isAllowListFortress) }
        guard !blocking.isEmpty else { return [:] }

        var result: [UUID: Holder] = [:]
        for subject in subjects where !subject.isBlockingNow && !subject.targets.isEmpty {
            var best: (overlap: Int, label: String)?
            var covered = Set<String>()
            for candidate in blocking where candidate.id != subject.id {
                let overlap = candidate.isAllowListFortress
                    ? subject.targets
                    : candidate.targets.intersection(subject.targets)
                guard !overlap.isEmpty else { continue }
                covered.formUnion(overlap)
                let label = candidate.isRetreatCopy ? "\(candidate.name) (Retreat)" : candidate.name
                // Widest holder wins; the name breaks ties so the sentence does
                // not change between two equally good answers.
                if let current = best,
                   current.overlap > overlap.count
                       || (current.overlap == overlap.count && current.label <= label) {
                    continue
                }
                best = (overlap.count, label)
            }
            guard let best else { continue }
            result[subject.id] = Holder(name: best.label, isComplete: covered == subject.targets)
        }
        return result
    }
}

/// What stays blocked when one group's temporary access opens.
///
/// Screen Time and the Mac filter block a target if any active group names
/// it, so access on one group lifts only that group's hold. When another group
/// that is blocking right now names some of the same apps or sites, those stay
/// blocked, and the person needs to hear so before typing a passage rather
/// than conclude the grant failed. This only reports; it never changes a grant.
///
/// Generic over the device-local token type so the comparison can be tested
/// with strings: on iPhone the tokens are Screen Time's opaque application,
/// category and web-domain tokens, which are equal for the same item on the
/// same device; on the Mac they are bundle identifiers.
///
/// Limits, deliberately: an app in one group and its category in another
/// cannot be related (token contents are opaque), so only identical tokens
/// count. An allow-list group is compared by website only, because which
/// device-local items it leaves open cannot be told from tokens. A group that
/// is itself an allow-list has nothing to report: its "targets" are what it allows.
enum AccessOverlap {
    enum Kind: Hashable, Sendable {
        case app
        case category
        /// A Screen Time website selection (an opaque token, no readable name).
        case website
    }

    struct Item<Token: Hashable>: Hashable {
        var kind: Kind
        var token: Token
    }

    struct Group<Token: Hashable> {
        var id: UUID
        var name: String
        /// Blocking or locked down at this instant (not paused by its own access).
        var isBlockingNow: Bool
        /// Enforced on this device: on it, with blocking confirmed here.
        var isEnforcedHere: Bool
        var isAllowList: Bool = false
        var domains: [String] = []
        var items: Set<Item<Token>> = []
    }

    /// One other group and what of the subject's it keeps blocked.
    struct Finding: Equatable, Sendable {
        var groupID: UUID
        var groupName: String
        /// Websites: shared domains plus shared Screen Time website tokens.
        var websites: Int
        var apps: Int
        var categories: Int
        /// Up to `exampleLimit` of the shared domains, the subject's spelling.
        var examples: [String]

        var items: Int { websites + apps + categories }
    }

    static let exampleLimit = 3

    /// Same site, or one a subdomain of the other. Both sides normalized.
    static func domainsOverlap(_ a: String, _ b: String) -> Bool {
        a == b || a.hasSuffix("." + b) || b.hasSuffix("." + a)
    }

    /// `subject` is the group whose access is opening; `groups` may include it
    /// (it is skipped). Widest finding first, then by name.
    static func findings<Token: Hashable>(for subject: Group<Token>, among groups: [Group<Token>]) -> [Finding] {
        guard !subject.isAllowList else { return [] }
        var seen = Set<String>()
        let domains = subject.domains.compactMap(GroupCoverage.normalizedDomain).filter { seen.insert($0).inserted }
        guard !domains.isEmpty || !subject.items.isEmpty else { return [] }

        var result: [Finding] = []
        for other in groups where other.id != subject.id && other.isBlockingNow && other.isEnforcedHere {
            let otherDomains = other.domains.compactMap(GroupCoverage.normalizedDomain)
            let sharedDomains: [String]
            let sharedItems: Set<Item<Token>>
            if other.isAllowList {
                // Blocks every site it does not allow (a site is allowed with
                // its subdomains).
                sharedDomains = domains.filter { site in
                    !otherDomains.contains { site == $0 || site.hasSuffix("." + $0) }
                }
                sharedItems = []
            } else {
                sharedDomains = domains.filter { site in otherDomains.contains { domainsOverlap(site, $0) } }
                sharedItems = subject.items.intersection(other.items)
            }
            guard !sharedDomains.isEmpty || !sharedItems.isEmpty else { continue }
            func count(_ kind: Kind) -> Int { sharedItems.filter { $0.kind == kind }.count }
            result.append(Finding(
                groupID: other.id,
                groupName: other.name,
                websites: sharedDomains.count + count(.website),
                apps: count(.app),
                categories: count(.category),
                examples: Array(sharedDomains.sorted().prefix(exampleLimit))
            ))
        }
        return result.sorted {
            $0.items != $1.items ? $0.items > $1.items : $0.groupName < $1.groupName
        }
    }
}
