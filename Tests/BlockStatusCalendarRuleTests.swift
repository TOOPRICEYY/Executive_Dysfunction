import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class BlockStatusCalendarRuleTests: XCTestCase {
    func testLockdownsAddCoverageWithoutRewritingTheSavedSchedule() {
        let item = rule("Held", start: 9 * 60, end: 10 * 60)
        let intervals = [DateInterval(start: monday.addingTimeInterval(8 * 3_600), end: monday.addingTimeInterval(11 * 3_600)),
                         DateInterval(start: monday.addingTimeInterval(10 * 3_600), end: monday.addingTimeInterval(12 * 3_600))]
        let entries = BlockStatusCalendarRule.applyingLockdowns(to: [BlockStatusCalendarRule(rule: item)], rules: [item],
            intervals: [item.id: intervals])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].rule.windows, item.windows)
        XCTAssertEqual(entries[0].forcedIntervals, intervals)
    }

    func testLockdownAddsAGroupThatHasNoScheduledEntry() {
        let scheduled = rule("Scheduled", start: 9 * 60, end: 10 * 60)
        var held = rule("Held", start: 9 * 60, end: 10 * 60)
        held.isEnabled = false
        let idle = rule("Idle", start: 9 * 60, end: 10 * 60)
        let interval = DateInterval(start: monday, duration: 3_600)
        let retreat = DateInterval(start: monday, duration: 7_200)
        let entries = BlockStatusCalendarRule.applyingLockdowns(
            to: [BlockStatusCalendarRule(rule: scheduled, enforcementInterval: retreat)],
            rules: [scheduled, held, idle], intervals: [held.id: [interval]])
        XCTAssertEqual(entries.map(\.rule.id), [scheduled.id, held.id])
        XCTAssertEqual(entries[0].enforcementInterval, retreat)
        XCTAssertEqual(entries[0].forcedIntervals, [])
        XCTAssertEqual(entries[1].forcedIntervals, [interval])
    }

    func testRetreatIntervalIsPartOfTheEntryEvenWhenRulesAreUnchanged() {
        let subject = rule("Retreat", start: 0, end: 1_440)
        let first = BlockStatusCalendarRule(rule: subject, enforcementInterval: DateInterval(
            start: monday.addingTimeInterval(9 * 3_600), end: monday.addingTimeInterval(12 * 3_600)
        ))
        let edited = BlockStatusCalendarRule(rule: subject, enforcementInterval: DateInterval(
            start: monday.addingTimeInterval(10 * 3_600), end: monday.addingTimeInterval(14 * 3_600)
        ))
        XCTAssertEqual(first.rule, edited.rule)
        XCTAssertNotEqual(first, edited)
    }

    private var monday: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: 2026, month: 8, day: 10))!
    }

    private func rule(_ name: String, start: Int, end: Int) -> CloudRulePreference {
        CloudRulePreference(
            name: name,
            windows: [CloudTimeWindow(weekdays: [2], startMinutes: start, endMinutes: end)]
        )
    }
}
