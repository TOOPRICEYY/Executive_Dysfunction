import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class GroupNowStatusTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Detroit")!
        return calendar
    }()

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        // September 2026: the 28th is a Monday.
        calendar.date(from: DateComponents(year: 2026, month: 9, day: day, hour: hour, minute: minute))!
    }

    private let weekdays = CloudTimeWindow(weekdays: [2, 3, 4, 5, 6], startMinutes: 9 * 60, endMinutes: 17 * 60)
    private let overnight = CloudTimeWindow(weekdays: [1, 2, 3, 4, 5, 6, 7], startMinutes: 21 * 60, endMinutes: 7 * 60)

    func testDailyUsageShieldOverridesIdleAndMergesWithOvernightBlock() {
        let now = date(28, 10)
        func evaluate(_ windows: [CloudTimeWindow], pause: Date? = nil, opens: Date? = nil) -> GroupNowState {
            GroupNowStatus.evaluate(isEnabled: true, windows: windows, now: now, allowanceUntil: pause,
                                    accessOpensAt: opens, usageShieldActive: true, calendar: calendar)
        }
        XCTAssertEqual(GroupNowStatus.evaluate(isEnabled: true, windows: [], now: now), .idle)
        XCTAssertEqual(evaluate([]), .blocking(until: date(28, 23, 59)))
        XCTAssertEqual(evaluate([overnight]), .blocking(until: date(29, 7)))
        XCTAssertEqual(evaluate([], pause: date(28, 11)), .paused(until: date(28, 11)))
        XCTAssertEqual(evaluate([], opens: date(28, 11)), .waiting(opensAt: date(28, 11)))
    }

    func testBlockingNowUntilWindowEnd() {
        let state = GroupNowStatus.evaluate(isEnabled: true, windows: [weekdays], now: date(29, 10), calendar: calendar)
        XCTAssertEqual(state, .blocking(until: date(29, 17)))
        XCTAssertTrue(state.isBlocking)
    }

    func testOvernightWindowThatStartedYesterday() {
        let state = GroupNowStatus.evaluate(isEnabled: true, windows: [overnight], now: date(29, 6), calendar: calendar)
        XCTAssertEqual(state, .blocking(until: date(29, 7)))
    }

    func testUpcomingAcrossTheWeekend() {
        // Saturday 3 Oct, 12:00: next weekday window is Monday 5 Oct 09:00.
        let state = GroupNowStatus.evaluate(isEnabled: true, windows: [weekdays], now: date(26, 12).addingTimeInterval(7 * 86_400), calendar: calendar)
        XCTAssertEqual(state, .upcoming(at: calendar.date(from: DateComponents(year: 2026, month: 10, day: 5, hour: 9))!))
    }

    func testAlwaysOnHasNoEnd() {
        let always = CloudTimeWindow(weekdays: [1, 2, 3, 4, 5, 6, 7], startMinutes: 0, endMinutes: 1_440)
        XCTAssertEqual(GroupNowStatus.evaluate(isEnabled: true, windows: [always], now: date(29, 12), calendar: calendar),
                       .blocking(until: nil))
    }

    func testLockdownPauseAndOffTakePrecedence() {
        let now = date(29, 10)
        XCTAssertEqual(GroupNowStatus.evaluate(isEnabled: false, windows: [weekdays], now: now,
                                               lockdownUntil: date(29, 20), calendar: calendar), .lockdown(until: date(29, 20)))
        XCTAssertEqual(GroupNowStatus.evaluate(isEnabled: true, windows: [weekdays], now: now,
                                               allowanceUntil: date(29, 10, 30), calendar: calendar), .paused(until: date(29, 10, 30)))
        XCTAssertEqual(GroupNowStatus.evaluate(isEnabled: false, windows: [weekdays], now: now, calendar: calendar), .off)
        XCTAssertEqual(GroupNowStatus.evaluate(isEnabled: true, windows: [], now: now, calendar: calendar), .idle)
    }

    func testIntervalsAreMergedAndClipped() {
        let a = CloudTimeWindow(weekdays: [3], startMinutes: 9 * 60, endMinutes: 12 * 60)
        let b = CloudTimeWindow(weekdays: [3], startMinutes: 11 * 60, endMinutes: 14 * 60)
        let intervals = ScheduleTimeline.intervals(windows: [a, b], from: date(29, 10), to: date(29, 13), calendar: calendar)
        XCTAssertEqual(intervals, [BlockingInterval(start: date(29, 10), end: date(29, 13))])
    }

    func testSummaryCountsAndPicksTheSoonestChange() {
        let now = date(29, 10)
        let summary = DashboardNowSummary(groups: [
            .init(name: "Social", state: .blocking(until: date(29, 17))),
            .init(name: "Gmail", state: .blocking(until: date(29, 12))),
            .init(name: "Evenings", state: .upcoming(at: date(29, 21))),
            .init(name: "Games", state: .off)
        ])
        XCTAssertEqual(summary.blockingCount, 2)
        XCTAssertEqual(summary.nextChange, date(29, 12))
        XCTAssertEqual(summary.nextChangeDescription, "Gmail ends")
        XCTAssertEqual(summary.headline, "2 groups blocking now")
        XCTAssertTrue(summary.nextLine(now: now, calendar: calendar)?.hasPrefix("Next: Gmail ends at ") ?? false)
        XCTAssertEqual(DashboardNowSummary(groups: []).headline, "Nothing is blocked right now")
    }

    /// A group this device cannot enforce (no targets here, or enforcement
    /// unconfirmed) is shown as "not enforced" on its row, so the headline
    /// must not count it as blocking either.
    func testSummaryLeavesOutGroupsThisDeviceDoesNotEnforce() {
        let now = date(29, 10)
        let summary = DashboardNowSummary(groups: [
            .init(name: "Mac apps only", state: .blocking(until: date(29, 12)), isEnforced: false),
            .init(name: "Evenings", state: .upcoming(at: date(29, 21)))
        ])
        XCTAssertEqual(summary.blockingCount, 0)
        XCTAssertEqual(summary.headline, "Nothing is blocked right now")
        XCTAssertTrue(summary.nextLine(now: now, calendar: calendar)?.hasPrefix("Next: Evenings starts ") ?? false)
        XCTAssertNil(DashboardNowSummary(groups: [
            .init(name: "Mac apps only", state: .blocking(until: date(29, 12)), isEnforced: false)
        ]).nextLine(now: now, calendar: calendar))
    }

    /// A weekday alone is only unambiguous within the coming week: a lockdown
    /// ending in ten days must name its date.
    func testMomentNamesTheDateBeyondTheComingWeek() {
        let now = date(29, 12)
        let inThreeDays = GroupNowStatus.moment(date(29, 12).addingTimeInterval(3 * 86_400), now: now, calendar: calendar)
        XCTAssertFalse(inThreeDays.contains(","), inThreeDays)
        let inTenDays = GroupNowStatus.moment(date(29, 12).addingTimeInterval(10 * 86_400), now: now, calendar: calendar)
        XCTAssertTrue(inTenDays.contains(","), inTenDays)
        XCTAssertTrue(inTenDays.contains("Oct"), inTenDays)
    }

    func testLaneLayoutClampsAndSortsInForceFirst() {
        let start = calendar.startOfDay(for: date(29, 12))
        XCTAssertEqual(ScheduleLanes.fraction(of: date(29, 12), dayStart: start, calendar: calendar), 0.5, accuracy: 0.001)
        XCTAssertEqual(ScheduleLanes.fraction(of: date(28, 12), dayStart: start, calendar: calendar), 0)
        let lanes = ScheduleLanes.sorted([
            .init(id: UUID(), name: "Off", intervals: [], state: .off),
            .init(id: UUID(), name: "Later", intervals: [], state: .upcoming(at: date(29, 21))),
            .init(id: UUID(), name: "Now", intervals: [], state: .blocking(until: date(29, 17)))
        ])
        XCTAssertEqual(lanes.map(\.name), ["Now", "Later", "Off"])
    }

    func testLanesForAnotherDayUseScheduleRetreatRunAndLockdowns() {
        var rule = CloudRulePreference(name: "Work")
        rule.isEnabled = true
        rule.windows = [weekdays]
        var retreat = CloudRulePreference(name: "Retreat")
        retreat.isEnabled = true
        retreat.windows = [CloudTimeWindow(weekdays: [1, 2, 3, 4, 5, 6, 7], startMinutes: 0, endMinutes: 1_440)]
        var disabled = CloudRulePreference(name: "Held")
        disabled.isEnabled = false
        disabled.windows = [weekdays]
        let entries = [
            BlockStatusCalendarRule(rule: rule),
            // The retreat runs Wednesday noon to Thursday noon.
            BlockStatusCalendarRule(rule: retreat, enforcementInterval: DateInterval(start: date(30, 12), end: date(30, 12).addingTimeInterval(86_400))),
            BlockStatusCalendarRule(rule: disabled, forcedIntervals: [DateInterval(start: date(30, 20), end: date(30, 22))])
        ]
        // Wednesday 30 September, viewed from Tuesday.
        let lanes = ScheduleLanes.lanes(for: entries, day: date(30, 0), now: date(29, 10), calendar: calendar)
        let byName = Dictionary(uniqueKeysWithValues: lanes.map { ($0.name, $0) })
        XCTAssertEqual(byName["Work"]?.intervals, [BlockingInterval(start: date(30, 9), end: date(30, 17))])
        XCTAssertEqual(byName["Retreat"]?.intervals, [BlockingInterval(start: date(30, 12), end: date(30, 0).addingTimeInterval(86_400))])
        XCTAssertEqual(byName["Held"]?.intervals, [BlockingInterval(start: date(30, 20), end: date(30, 22))])
        XCTAssertNil(byName["Work"]?.state, "Only today carries a live state")
        XCTAssertEqual(byName["Work"]?.blockedMinutes, 480)
        XCTAssertEqual(ScheduleLanes.duration(minutes: 480), "8h")
        XCTAssertEqual(ScheduleLanes.duration(minutes: 90), "1h 30m")
        XCTAssertEqual(ScheduleLanes.duration(minutes: 0), "Free")
    }
}

extension GroupNowStatusTests {
    private func subject(
        _ name: String,
        blocking: Bool,
        sites: [String],
        retreat: Bool = false,
        fortress: Bool = false
    ) -> GroupCoverage.Subject {
        GroupCoverage.Subject(
            id: UUID(),
            name: name,
            isRetreatCopy: retreat,
            isBlockingNow: blocking,
            isAllowListFortress: fortress,
            targets: GroupCoverage.targets(
                domains: sites, websiteCategories: [], applicationIdentifiers: []
            )
        )
    }

    /// The case this came from: the Youtube group's own window had ended, but
    /// youtube.com was still unreachable because a Retreat's "Full break"
    /// listed it. The row said "Next block · tomorrow", which reads as an
    /// invitation.
    func testAGroupWhoseSitesAreHeldElsewhereIsToldSo() {
        let idle = subject("Youtube", blocking: false, sites: ["youtube.com"])
        let holder = subject("Full break", blocking: true, sites: ["youtube.com", "reddit.com"], retreat: true)

        let holders = GroupCoverage.holders(for: [idle, holder])

        XCTAssertEqual(holders[idle.id], GroupCoverage.Holder(name: "Full break (Retreat)", isComplete: true))
        XCTAssertNil(holders[holder.id], "A group that is blocking already says so itself")
    }

    func testPartialOverlapIsReportedAsPartial() {
        let idle = subject("Hyper intellectualizing", blocking: false, sites: ["reddit.com", "metr.com"])
        let holder = subject("Full break", blocking: true, sites: ["reddit.com"])

        XCTAssertEqual(
            GroupCoverage.holders(for: [idle, holder])[idle.id],
            GroupCoverage.Holder(name: "Full break", isComplete: false)
        )
    }

    /// Two holders between them can cover everything even though neither does
    /// alone, and the row should not claim to be only partly blocked.
    func testTwoHoldersTogetherCountAsCompleteCover() {
        let idle = subject("Feeds", blocking: false, sites: ["reddit.com", "x.com"])
        let first = subject("Aardvark", blocking: true, sites: ["reddit.com"])
        let second = subject("Zebra", blocking: true, sites: ["x.com"])

        let holder = GroupCoverage.holders(for: [idle, first, second])[idle.id]

        XCTAssertEqual(holder?.isComplete, true)
        XCTAssertNotNil(holder?.name)
    }

    /// An allow-list group blocks everything it does not name, so it holds
    /// every other group's sites while it runs.
    func testAnAllowListFortressCoversEverything() {
        let idle = subject("Feeds", blocking: false, sites: ["reddit.com", "metr.com"])
        let fortress = subject("Deep work", blocking: true, sites: ["docs.example"], fortress: true)

        XCTAssertEqual(
            GroupCoverage.holders(for: [idle, fortress])[idle.id],
            GroupCoverage.Holder(name: "Deep work", isComplete: true)
        )
    }

    /// www. is a spelling of the same site, not a different target.
    func testWWWPrefixDoesNotHideAnOverlap() {
        let idle = subject("Twitter", blocking: false, sites: ["www.x.com"])
        let holder = subject("Full break", blocking: true, sites: ["x.com"])

        XCTAssertEqual(GroupCoverage.holders(for: [idle, holder])[idle.id]?.isComplete, true)
    }

    func testUnrelatedGroupsAreLeftAlone() {
        let idle = subject("Mail", blocking: false, sites: ["mail.google.com"])
        let holder = subject("Full break", blocking: true, sites: ["reddit.com"])

        XCTAssertNil(GroupCoverage.holders(for: [idle, holder])[idle.id])
    }

    /// Screen Time selections are opaque tokens, so a group with no portable
    /// targets cannot be matched and keeps its own schedule's wording.
    func testAGroupWithNoPortableTargetsIsNeverCovered() {
        let idle = subject("Apps only", blocking: false, sites: [])
        let holder = subject("Full break", blocking: true, sites: ["reddit.com"])

        XCTAssertNil(GroupCoverage.holders(for: [idle, holder])[idle.id])
    }

    func testHeadlineLeadsWithTheGroupActuallyBlocking() {
        let state = GroupNowStatus.evaluate(
            isEnabled: true, windows: [weekdays], now: date(28, 18), calendar: calendar
        )
        let sentence = GroupNowStatus.headline(
            state, now: date(28, 18), calendar: calendar,
            coveredBy: GroupCoverage.Holder(name: "Full break (Retreat)", isComplete: true)
        )

        XCTAssertTrue(sentence.hasPrefix("Blocked now by Full break (Retreat)"), sentence)
        XCTAssertTrue(sentence.contains("own block"), sentence)
    }

    func testHeadlineIsUnchangedWithoutAHolder() {
        let now = date(28, 18)
        let state = GroupNowStatus.evaluate(isEnabled: true, windows: [weekdays], now: now, calendar: calendar)

        XCTAssertEqual(
            GroupNowStatus.headline(state, now: now, calendar: calendar, coveredBy: nil),
            GroupNowStatus.headline(state, now: now, calendar: calendar)
        )
    }

    /// A pause buys nothing if the same sites are held by another group, and
    /// saying "Paused" alone would be the most misleading line on the screen.
    func testAPausedGroupSaysItIsStillBlocked() {
        let now = date(28, 12)
        let state = GroupNowStatus.evaluate(
            isEnabled: true, windows: [weekdays], now: now,
            allowanceUntil: date(28, 13), calendar: calendar
        )
        let sentence = GroupNowStatus.headline(
            state, now: now, calendar: calendar,
            coveredBy: GroupCoverage.Holder(name: "Full break", isComplete: true)
        )

        XCTAssertEqual(sentence, "Paused · still blocked now by Full break")
    }

    /// A group that is itself blocking needs no second opinion.
    func testABlockingGroupKeepsItsOwnSentence() {
        let now = date(28, 12)
        let state = GroupNowStatus.evaluate(isEnabled: true, windows: [weekdays], now: now, calendar: calendar)

        XCTAssertEqual(
            GroupNowStatus.headline(
                state, now: now, calendar: calendar,
                coveredBy: GroupCoverage.Holder(name: "Full break", isComplete: true)
            ),
            GroupNowStatus.headline(state, now: now, calendar: calendar)
        )
    }

    func testABlockingWindowIsOnlyAPlanWhileTheDeviceIsNotEnforcing() {
        let state = GroupNowStatus.evaluate(isEnabled: true, windows: [weekdays], now: date(29, 10), calendar: calendar)
        let unenforced = GroupNowStatus.headline(state, now: date(29, 10), calendar: calendar, coveredBy: nil, enforced: false)
        XCTAssertTrue(unenforced.hasPrefix("Scheduled until "), unenforced)
        XCTAssertTrue(unenforced.hasSuffix(" · not enforced"), unenforced)
        XCTAssertFalse(unenforced.localizedCaseInsensitiveContains("blocking"))
        XCTAssertEqual(
            GroupNowStatus.headline(state, now: date(29, 10), calendar: calendar, coveredBy: nil, enforced: true),
            GroupNowStatus.headline(state, now: date(29, 10), calendar: calendar))
        // States that claim nothing read the same either way.
        XCTAssertEqual(GroupNowStatus.headline(.off, now: date(29, 10), calendar: calendar, coveredBy: nil, enforced: false), "Off")
        // A Mac filter that is on but cannot vouch for the rules may still be
        // blocking, so the Mac says "not confirmed" rather than "not enforced".
        let unconfirmed = GroupNowStatus.headline(state, now: date(29, 10), calendar: calendar, coveredBy: nil,
                                                  enforced: false, unenforcedNote: GroupNowStatus.notConfirmed)
        XCTAssertTrue(unconfirmed.hasPrefix("Scheduled until "), unconfirmed)
        XCTAssertTrue(unconfirmed.hasSuffix(" · not confirmed"), unconfirmed)
    }

    // MARK: - Access delay

    func testPendingAccessReadsAsBlockingUntilItOpens() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let allDay = [CloudTimeWindow(weekdays: Set(1...7), startMinutes: 0, endMinutes: 1_440)]
        let opens = now.addingTimeInterval(600)
        let state = GroupNowStatus.evaluate(isEnabled: true, windows: allDay, now: now, accessOpensAt: opens)
        XCTAssertEqual(state, .waiting(opensAt: opens))
        XCTAssertTrue(state.isBlocking)
        XCTAssertEqual(state.changesAt, opens)
        XCTAssertTrue(GroupNowStatus.headline(state, now: now).hasSuffix("· blocking until then"))
        XCTAssertTrue(GroupNowStatus.headline(state, now: now).hasPrefix("Access opens at "))
        XCTAssertEqual(DashboardNowSummary(groups: [.init(name: "Feeds", state: state)]).blockingCount, 1)
        // An open allowance is still paused, and no schedule means no claim to block.
        XCTAssertEqual(GroupNowStatus.evaluate(isEnabled: true, windows: allDay, now: now,
            allowanceUntil: opens, accessOpensAt: nil), .paused(until: opens))
        if case .waiting = GroupNowStatus.evaluate(isEnabled: true, windows: [], now: now, accessOpensAt: opens) {
            XCTFail("Not blocking on its own schedule, so it is not waiting")
        }
    }

    // MARK: - Access overlap

    private typealias Overlap = AccessOverlap.Group<String>

    private func overlapGroup(
        _ name: String,
        blocking: Bool = true,
        enforced: Bool = true,
        allowList: Bool = false,
        domains: [String] = [],
        apps: [String] = [],
        categories: [String] = [],
        websites: [String] = []
    ) -> Overlap {
        var items = Set<AccessOverlap.Item<String>>()
        apps.forEach { items.insert(.init(kind: .app, token: $0)) }
        categories.forEach { items.insert(.init(kind: .category, token: $0)) }
        websites.forEach { items.insert(.init(kind: .website, token: $0)) }
        return Overlap(id: UUID(), name: name, isBlockingNow: blocking, isEnforcedHere: enforced,
                       isAllowList: allowList, domains: domains, items: items)
    }

    func testAccessOverlapMatchesDomainsAcrossWwwAndSubdomains() {
        let mail = overlapGroup("Mail", domains: ["www.Gmail.com", "mail.google.com", "news.example.com", "reddit.com"])
        let work = overlapGroup("Work focus", domains: ["gmail.com", "google.com", "example.com", "news.example.com.", "old.reddit.org"])

        let findings = AccessOverlap.findings(for: mail, among: [mail, work])

        XCTAssertEqual(findings.count, 1)
        XCTAssertEqual(findings.first?.groupName, "Work focus")
        XCTAssertEqual(findings.first?.websites, 3)
        XCTAssertEqual(findings.first?.examples, ["gmail.com", "mail.google.com", "news.example.com"])
    }

    func testAccessOverlapReportsAParentDomainBlockedOnlyInPart() {
        let google = overlapGroup("Google", domains: ["google.com"])
        let work = overlapGroup("Work", domains: ["mail.google.com"])

        XCTAssertEqual(AccessOverlap.findings(for: google, among: [work]).first?.websites, 1)
    }

    func testAccessOverlapCountsSharedTokensByKind() {
        let mail = overlapGroup("Mail", apps: ["gmail", "outlook", "slack"], categories: ["social"], websites: ["tokenA"])
        let work = overlapGroup("Work", apps: ["gmail", "slack", "notes"], categories: ["social", "games"], websites: ["tokenA", "tokenB"])

        let finding = AccessOverlap.findings(for: mail, among: [work]).first

        XCTAssertEqual(finding?.apps, 2)
        XCTAssertEqual(finding?.categories, 1)
        XCTAssertEqual(finding?.websites, 1)
        XCTAssertEqual(finding?.items, 4)
        XCTAssertEqual(finding?.examples, [])
    }

    /// An app in one group and its category in another cannot be related
    /// from opaque tokens, so it is not claimed.
    func testAccessOverlapDoesNotGuessAppInCategory() {
        let mail = overlapGroup("Mail", apps: ["gmail"])
        let work = overlapGroup("Work", categories: ["productivity"])

        XCTAssertTrue(AccessOverlap.findings(for: mail, among: [work]).isEmpty)
    }

    func testAccessOverlapIgnoresGroupsNotBlockingOrNotEnforcedHereAndItself() {
        let mail = overlapGroup("Mail", domains: ["gmail.com"], apps: ["gmail"])
        let idle = overlapGroup("Idle", blocking: false, domains: ["gmail.com"])
        let elsewhere = overlapGroup("Elsewhere", enforced: false, apps: ["gmail"])
        var copy = mail
        copy.name = "Mail again"

        XCTAssertTrue(AccessOverlap.findings(for: mail, among: [mail, idle, elsewhere, copy]).isEmpty)
        XCTAssertTrue(AccessOverlap.findings(for: overlapGroup("Empty"), among: [idle]).isEmpty)
    }

    func testAccessOverlapOrdersWidestFirst() {
        let mail = overlapGroup("Mail", domains: ["a.com", "b.com"], apps: ["x"])
        let small = overlapGroup("Small", domains: ["a.com"])
        let wide = overlapGroup("Wide", domains: ["a.com", "b.com"])

        XCTAssertEqual(AccessOverlap.findings(for: mail, among: [small, wide]).map(\.groupName), ["Wide", "Small"])
    }

    /// An allow-list blocks every site it does not allow; its device-local
    /// items cannot be judged, and an allow-list subject has no block targets.
    func testAccessOverlapWithAllowListGroups() {
        let mail = overlapGroup("Mail", domains: ["gmail.com", "docs.google.com"], apps: ["gmail"])
        let fortress = overlapGroup("Fortress", allowList: true, domains: ["google.com"], apps: ["notes"])

        let finding = AccessOverlap.findings(for: mail, among: [fortress]).first
        XCTAssertEqual(finding?.examples, ["gmail.com"])
        XCTAssertEqual(finding?.apps, 0)

        let allowSubject = overlapGroup("Allow", allowList: true, domains: ["gmail.com"])
        XCTAssertTrue(AccessOverlap.findings(for: allowSubject, among: [overlapGroup("Work", domains: ["gmail.com"])]).isEmpty)
    }
}
