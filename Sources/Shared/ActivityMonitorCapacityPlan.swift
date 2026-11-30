import Foundation

struct ActivityMonitorCapacityPlan: Equatable {
    let availableActivities: Int
    let scheduledAllowanceCount: Int
    let schedulesUsage: Bool
    let scheduledWindowCount: Int
    let skippedAllowanceCount: Int
    let skippedWindowCount: Int

    init(
        maximumActivities: Int,
        occupiedActivities: Int,
        allowanceCount: Int,
        needsUsageActivity: Bool,
        windowCount: Int
    ) {
        let available = max(0, maximumActivities - max(0, occupiedActivities))
        var remaining = available

        let allowances = min(max(0, allowanceCount), remaining)
        remaining -= allowances

        let usage = needsUsageActivity && remaining > 0
        if usage { remaining -= 1 }

        let windows = min(max(0, windowCount), remaining)

        availableActivities = available
        scheduledAllowanceCount = allowances
        schedulesUsage = usage
        scheduledWindowCount = windows
        skippedAllowanceCount = max(0, allowanceCount - allowances)
        skippedWindowCount = max(0, windowCount - windows)
    }
}

/// How strongly a group's time blocks claim one of Screen Time's monitor
/// slots. A locked group outranks an unlocked one; among locked groups the
/// stricter lock (checkpoints, then a longer delay, then a longer passage)
/// wins. Pure, so the allocation is unit tested.
struct MonitorPriority: Comparable, Equatable, Sendable {
    var locked: Bool
    var repeatConfirmations: Bool
    var unlockDelayDays: Int
    var passageWordCount: Int

    static let unlocked = MonitorPriority(locked: false, repeatConfirmations: false, unlockDelayDays: 0, passageWordCount: 0)

    init(locked: Bool, repeatConfirmations: Bool, unlockDelayDays: Int, passageWordCount: Int) {
        self.locked = locked
        self.repeatConfirmations = repeatConfirmations
        self.unlockDelayDays = unlockDelayDays
        self.passageWordCount = passageWordCount
    }

    init(_ configuration: LockdownConfiguration) {
        guard configuration.isEnabled else { self = .unlocked; return }
        self.init(locked: true, repeatConfirmations: configuration.repeatConfirmations,
                  unlockDelayDays: configuration.unlockDelayDays, passageWordCount: configuration.passageWordCount)
    }

    private var key: [Int] { [locked ? 1 : 0, repeatConfirmations ? 1 : 0, unlockDelayDays, passageWordCount] }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.key.lexicographicallyPrecedes(rhs.key) }
}

/// Which time blocks get a monitor when there are more than Screen Time's
/// budget allows. Lockdown sessions already hold their slots (they are
/// registered first); then locked and Retreat groups by strictness; unlocked
/// groups last. Ties keep a stable order by group then window id, never by
/// name, so renaming cannot move a group in or out of the budget.
enum MonitorBudget {
    struct Job: Equatable, Sendable {
        var ruleID: UUID
        var windowID: UUID
        var priority: MonitorPriority
    }

    static func prioritized(_ jobs: [Job]) -> [Job] {
        jobs.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            if $0.ruleID != $1.ruleID { return $0.ruleID.uuidString < $1.ruleID.uuidString }
            return $0.windowID.uuidString < $1.windowID.uuidString
        }
    }

    /// The jobs that get a slot, and the groups with at least one time block
    /// left without one (not enforced, and must not be shown as blocking).
    static func allocate(_ jobs: [Job], capacity: Int) -> (scheduled: [Job], unmonitoredRuleIDs: Set<UUID>) {
        let ordered = prioritized(jobs)
        let scheduled = Array(ordered.prefix(max(0, capacity)))
        let left = ordered.dropFirst(max(0, capacity))
        return (scheduled, Set(left.map(\.ruleID)))
    }

    /// Locked groups that are fully monitored under `before` but would lose a
    /// slot under `after`. A save that produces any is refused.
    static func lockedGroupsPushedOut(before: [Job], after: [Job], capacity: Int) -> Set<UUID> {
        let was = allocate(before, capacity: capacity).unmonitoredRuleIDs
        let will = allocate(after, capacity: capacity).unmonitoredRuleIDs
        let locked = Set(after.filter(\.priority.locked).map(\.ruleID))
        let existed = Set(before.map(\.ruleID))
        return will.subtracting(was).intersection(locked).intersection(existed)
    }

    static func refusal(names: [String], maximum: Int) -> String {
        "This change would leave \(names.sorted().joined(separator: ", ")) without a Screen Time monitor: Screen Time allows at most \(maximum) at once, and locked groups would no longer fit. Remove or combine time blocks first."
    }

    static func notEnforcedDetail(maximum: Int) -> String {
        "Not enforced on this iPhone: Screen Time allows at most \(maximum) schedule monitors at once and this group's time blocks did not fit. Locked groups are given monitors first. Remove or combine time blocks to bring it back."
    }
}
