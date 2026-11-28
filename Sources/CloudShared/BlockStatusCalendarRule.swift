import Foundation

/// A Blocking Group as displayed on the dashboard calendar. Retreat-backed
/// groups carry their planned enforcement interval so recurring windows are
/// not painted before a Retreat begins or after it ends.
struct BlockStatusCalendarRule: Equatable {
    let rule: CloudRulePreference
    let enforcementInterval: DateInterval?
    let forcedIntervals: [DateInterval]

    init(rule: CloudRulePreference, enforcementInterval: DateInterval? = nil, forcedIntervals: [DateInterval] = []) {
        self.rule = rule
        self.enforcementInterval = enforcementInterval
        self.forcedIntervals = forcedIntervals
    }

    /// Keep the saved schedule intact. Lockdowns add coverage even for disabled
    /// groups and outside a retreat's lifetime.
    static func applyingLockdowns(
        to scheduled: [Self], rules: [CloudRulePreference], intervals: [UUID: [DateInterval]]
    ) -> [Self] {
        let known = Set(scheduled.map { $0.rule.id })
        let all = scheduled + rules.filter { !known.contains($0.id) && intervals[$0.id] != nil }.map { Self(rule: $0) }
        return all.map { Self(rule: $0.rule, enforcementInterval: $0.enforcementInterval, forcedIntervals: intervals[$0.rule.id] ?? []) }
    }
}
