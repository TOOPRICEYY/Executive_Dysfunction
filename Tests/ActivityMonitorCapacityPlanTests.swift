import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class ActivityMonitorCapacityPlanTests: XCTestCase {
    func testAllocationNeverExceedsAvailableActivities() {
        let plan = ActivityMonitorCapacityPlan(
            maximumActivities: 20,
            occupiedActivities: 3,
            allowanceCount: 4,
            needsUsageActivity: true,
            windowCount: 30
        )

        XCTAssertEqual(plan.availableActivities, 17)
        XCTAssertEqual(plan.scheduledAllowanceCount, 4)
        XCTAssertTrue(plan.schedulesUsage)
        XCTAssertEqual(plan.scheduledWindowCount, 12)
        XCTAssertEqual(plan.skippedWindowCount, 18)
    }

    func testAllowancesWithExpiryRestorationTakeCapacityPriority() {
        let plan = ActivityMonitorCapacityPlan(
            maximumActivities: 3,
            occupiedActivities: 0,
            allowanceCount: 5,
            needsUsageActivity: true,
            windowCount: 10
        )

        XCTAssertEqual(plan.scheduledAllowanceCount, 3)
        XCTAssertEqual(plan.skippedAllowanceCount, 2)
        XCTAssertFalse(plan.schedulesUsage)
        XCTAssertEqual(plan.scheduledWindowCount, 0)
    }

    func testOccupiedActivitiesAreClampedAndCannotProduceNegativeCounts() {
        let plan = ActivityMonitorCapacityPlan(
            maximumActivities: 20,
            occupiedActivities: 30,
            allowanceCount: 1,
            needsUsageActivity: true,
            windowCount: 1
        )

        XCTAssertEqual(plan.availableActivities, 0)
        XCTAssertEqual(plan.scheduledAllowanceCount, 0)
        XCTAssertFalse(plan.schedulesUsage)
        XCTAssertEqual(plan.scheduledWindowCount, 0)
    }

    // MARK: - Audit round 2, finding 7: locked groups get monitors first

    private func jobs(_ rule: UUID, count: Int, priority: MonitorPriority) -> [MonitorBudget.Job] {
        (0..<count).map { _ in MonitorBudget.Job(ruleID: rule, windowID: UUID(), priority: priority) }
    }

    func testCheapUnlockedGroupCannotCrowdOutALockedOne() {
        // "Aardvark" sorts first by name and is unlocked; 21 windows, 20 slots.
        let unlocked = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let locked = UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000001")!
        var configuration = LockdownConfiguration()
        configuration.isEnabled = true
        configuration.unlockDelayDays = 2
        let all = jobs(unlocked, count: 11, priority: .unlocked) + jobs(locked, count: 10, priority: MonitorPriority(configuration))
        let allocation = MonitorBudget.allocate(all, capacity: 20)
        XCTAssertEqual(allocation.scheduled.filter { $0.ruleID == locked }.count, 10)
        XCTAssertEqual(allocation.unmonitoredRuleIDs, [unlocked])
    }

    func testStricterLockWinsAndPushingALockedGroupOutIsDetected() {
        var light = LockdownConfiguration(); light.isEnabled = true; light.unlockDelayDays = 1
        var strict = light; strict.repeatConfirmations = true
        let a = UUID(), b = UUID()
        let before = jobs(a, count: 15, priority: MonitorPriority(light))
        let after = before + jobs(b, count: 10, priority: MonitorPriority(strict))
        XCTAssertTrue(MonitorPriority(strict) > MonitorPriority(light))
        XCTAssertTrue(MonitorPriority(light) > .unlocked)
        XCTAssertEqual(MonitorBudget.lockedGroupsPushedOut(before: before, after: after, capacity: 20), [a])
        // An unlocked addition can never push a locked group out.
        let unlockedAddition = before + jobs(b, count: 10, priority: .unlocked)
        XCTAssertEqual(MonitorBudget.lockedGroupsPushedOut(before: before, after: unlockedAddition, capacity: 20), [])
        XCTAssertTrue(MonitorBudget.notEnforcedDetail(maximum: 20).contains("20"))
    }
}
