import XCTest
@testable import Holdfast

/// iPhone: hall passes and peeks against Screen Time shields and the lock.
final class HallPassShieldTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_799_676_800) // after `peekAmnestyCutoff`; same weekday and time as 1_790_000_000

    private func rule(allowsHallPasses: Bool = true, usage: Bool = false) -> BlockingRule {
        var value = BlockingRule()
        value.name = "Social"
        value.windows = [TimeWindow(id: UUID(), weekdays: Set(1...7), startMinutes: 0, endMinutes: 1_440)]
        value.usageLimitEnabled = usage
        value.lockdownPolicy.severity = .delayed
        value.lockdownPolicy.allowsHallPasses = allowsHallPasses ? nil : false
        return value
    }

    func testTurningTheSwitchOnForALockedGroupNeedsItsUnlock() {
        let off = rule(allowsHallPasses: false)
        var on = off
        on.lockdownPolicy.allowsHallPasses = nil
        let appDefault = LockdownConfiguration()
        XCTAssertEqual(RuleRestrictionEvaluator.compare(existing: off, proposed: on, appDefaultLockdown: appDefault), .requiresUnlock)
        XCTAssertEqual(RuleRestrictionEvaluator.compare(existing: on, proposed: off, appDefaultLockdown: appDefault), .strictlyMoreRestrictive)
        XCTAssertTrue(RuleRestrictionEvaluator.unlockRequirementReasons(existing: off, proposed: on, appDefaultLockdown: appDefault)
            .contains("Hall passes would be able to pause this group again."))
    }

    func testTheSwitchSurvivesTheCloudBridgeAndDisk() throws {
        let off = rule(allowsHallPasses: false)
        let cloud = CloudRuleBridge.cloudPreference(from: off)
        XCTAssertFalse(cloud.lockdown.effectiveAllowsHallPasses)
        XCTAssertFalse(CloudRuleBridge.applying(cloud, to: nil).lockdownPolicy.effectiveAllowsHallPasses)
        let reloaded = try JSONDecoder().decode(RuleLockdownPolicy.self, from: JSONEncoder().encode(off.lockdownPolicy))
        XCTAssertFalse(reloaded.effectiveAllowsHallPasses)
        XCTAssertTrue(CloudRuleBridge.applying(CloudRuleBridge.cloudPreference(from: rule()), to: nil).lockdownPolicy.effectiveAllowsHallPasses)
    }

    func testMonitorNamesRoundTripAndNameNoRule() {
        let id = UUID()
        for kind in LocalPassKind.allCases {
            let descriptor = MonitorDescriptor.localPass(kind: kind, id: id)
            XCTAssertEqual(MonitorDescriptor.parse(descriptor.activityName), descriptor)
            XCTAssertNil(descriptor.ruleID)
        }
        XCTAssertEqual(MonitorDescriptor.localPass(kind: .hallPass, id: id).activityName.rawValue, "ed.h.\(id.uuidString)")
        XCTAssertEqual(MonitorDescriptor.localPass(kind: .peek, id: id).activityName.rawValue, "ed.p.\(id.uuidString)")
    }

    func testAPassSuspendsOnlyItsAllowedEnabledGroupsWhileRunning() {
        let social = rule(), news = rule(), refused = rule(allowsHallPasses: false)
        var disabled = rule()
        disabled.isEnabled = false
        let pass = LocalPass(ruleIDs: [social.id, refused.id, disabled.id], startedAt: now, endsAt: now.addingTimeInterval(3_600), reason: "x")
        let suspended = RuleScheduler.localPassSuspensions(passes: [pass], rules: [social, news, refused, disabled], now: now.addingTimeInterval(60))
        XCTAssertEqual(suspended.map(\.id), [social.id])
        XCTAssertTrue(RuleScheduler.localPassSuspensions(passes: [pass], rules: [social], now: now.addingTimeInterval(3_600)).isEmpty)
    }

    func testTheEndRestoresActiveTimeBlocksAndAReachedUsageLimit() {
        let social = rule(usage: true)
        var pass = LocalPass(ruleIDs: [social.id], startedAt: now, endsAt: now.addingTimeInterval(3_600), reason: "x")
        var restore = RuleScheduler.localPassRestoration(pass: pass, rule: social, now: now.addingTimeInterval(3_600))
        XCTAssertEqual(restore.windowIDs, social.windows.map(\.id))
        XCTAssertFalse(restore.usage)
        pass.restoreUsageRuleIDs = [social.id]
        restore = RuleScheduler.localPassRestoration(pass: pass, rule: social, now: now.addingTimeInterval(3_600))
        XCTAssertTrue(restore.usage)
        XCTAssertTrue(RuleScheduler.localPassRestoration(pass: pass, rule: rule(usage: true), now: now).windowIDs.isEmpty,
                      "A group outside the pass is untouched")
    }

    func testEachRunningPeekHoldsAMonitorAndAFullBudgetRefusesClearly() {
        XCTAssertNil(RuleScheduler.localPassSlotRefusal(required: 19, kind: .peek, runningPeeks: 3))
        let full = RuleScheduler.localPassSlotRefusal(required: 20, kind: .peek, runningPeeks: 3)
        XCTAssertEqual(full, "No Screen Time monitor is free for another peek's end (iOS allows 20 Screen Time monitors, and each running peek holds one). Wait for a running peek to end, or remove or combine a time block.")
        XCTAssertEqual(RuleScheduler.localPassSlotRefusal(required: 20, kind: .peek, runningPeeks: 0),
                       "No Screen Time monitor slot is free for the peek's end (iOS allows 20 Screen Time monitors). Remove or combine a time block first.")
        XCTAssertNotNil(RuleScheduler.localPassSlotRefusal(required: 20, kind: .hallPass, runningPeeks: 2))
        // Two running peeks on different groups each suspend only their own group.
        let social = rule(), news = rule(), video = rule()
        let a = LocalPass(kind: .peek, ruleIDs: [social.id], startedAt: now, endsAt: now.addingTimeInterval(480))
        let b = LocalPass(kind: .peek, ruleIDs: [news.id], startedAt: now, endsAt: now.addingTimeInterval(300))
        XCTAssertEqual(Set(RuleScheduler.localPassSuspensions(passes: [a, b], rules: [social, news, video],
                                                              now: now.addingTimeInterval(60)).map(\.id)), [social.id, news.id])
        XCTAssertEqual(RuleScheduler.localPassSuspensions(passes: [a, b], rules: [social, news, video],
                                                          now: now.addingTimeInterval(400)).map(\.id), [social.id])
        XCTAssertNotEqual(MonitorDescriptor.localPass(kind: .peek, id: a.id).activityName,
                          MonitorDescriptor.localPass(kind: .peek, id: b.id).activityName, "One monitor per peek")
    }

    func testABonusPeekHoldsItsOwnMonitorAndSuspendsOnlyItsGroupUntilItsEnd() {
        let social = rule(), news = rule()
        let regular = LocalPass(kind: .peek, ruleIDs: [news.id], startedAt: now, endsAt: now.addingTimeInterval(480))
        let bonus = LocalPass(kind: .peek, ruleIDs: [social.id], startedAt: now, endsAt: now.addingTimeInterval(6 * 60), bonus: true)
        XCTAssertEqual(Set(RuleScheduler.localPassSuspensions(passes: [regular, bonus], rules: [social, news],
                                                              now: now.addingTimeInterval(60)).map(\.id)), [social.id, news.id])
        XCTAssertEqual(RuleScheduler.localPassSuspensions(passes: [regular, bonus], rules: [social, news],
                                                          now: now.addingTimeInterval(6 * 60)).map(\.id), [news.id])
        XCTAssertEqual(RuleScheduler.localPassMonitorInterval(for: bonus, now: now).end, now.addingTimeInterval(6 * 60))
        XCTAssertEqual(MonitorDescriptor.parse(MonitorDescriptor.localPass(kind: .peek, id: bonus.id).activityName),
                       .localPass(kind: .peek, id: bonus.id))
        XCTAssertNotNil(RuleScheduler.localPassSlotRefusal(required: 20, kind: .peek, runningPeeks: 1),
                        "A bonus peek needs a monitor slot like any peek")
    }

    func testTheEndMonitorEndsExactlyAtTheBoundedEndAndIsNeverShorterThanScreenTimeAllows() {
        let peek = LocalPass(kind: .peek, ruleIDs: [UUID()], startedAt: now, endsAt: now.addingTimeInterval(8 * 60))
        let interval = RuleScheduler.localPassMonitorInterval(for: peek, now: now)
        XCTAssertEqual(interval.end, now.addingTimeInterval(8 * 60))
        XCTAssertEqual(interval.duration, 15 * 60)
        let hall = LocalPass(ruleIDs: [UUID()], startedAt: now, endsAt: now.addingTimeInterval(86_400), reason: "x")
        let long = RuleScheduler.localPassMonitorInterval(for: hall, now: now)
        XCTAssertEqual(long.start, now)
        XCTAssertEqual(long.end, now.addingTimeInterval(8 * 3_600), "Bounded to eight hours")
    }
}
