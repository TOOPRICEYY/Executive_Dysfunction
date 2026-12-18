import XCTest
import Security
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class MacTemporaryPauseStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "mac-temporary-pause-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testBackoffSurvivesExpiryPruningAndCancellation() {
        let now = Date()
        var subject = rule(maximumHours: 1, passageWordCount: 30)
        subject.lockdown.temporaryAllowanceResetDays = 2
        for index in 0..<4 {
            let date = now.addingTimeInterval(Double(index) * 3_600)
            MacTemporaryPauseStore.pruneExpired(at: date, defaults: defaults)
            XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, at: date, defaults: defaults), 30 * (index + 1))
            guard case .success = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: date, defaults: defaults) else { return XCTFail("Expected grant") }
            if index == 1 { MacTemporaryPauseStore.cancel(ruleID: subject.id, defaults: defaults) }
        }
        XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, at: now.addingTimeInterval(172_800), defaults: defaults), 30)
        let current = now.addingTimeInterval(10_800)
        guard case .failure = MacTemporaryPauseStore.grant(.sixtyMinutes, for: subject, at: current, defaults: defaults) else { return XCTFail("Over-limit grant must fail") }
        XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, at: current, defaults: defaults), 150)
    }

    private func rule(
        allowsTimeExtensions: Bool = true,
        maximumHours: Int = 2,
        passageWordCount: Int = 40
    ) -> DesktopEnforcementRule {
        DesktopEnforcementRule(
            id: UUID(),
            name: "Feeds",
            isEnabled: true,
            enforcementMode: .blockList,
            windows: [],
            domains: ["news.example"],
            macApplicationIdentifiers: [],
            windowsExecutablePaths: [],
            windowsPublisherRules: [],
            lockdown: DesktopLockdownPolicy(
                severity: "passageOnly",
                unlockDelayDays: 3,
                passageWordCount: passageWordCount,
                confirmationWindowHours: 24,
                editWindowHours: 24,
                allowsTimeExtensions: allowsTimeExtensions,
                maximumTimeExtensionHours: maximumHours
            )
        )
    }

    func testEnablingBackoffMidSessionNeverShortensExistingPassage() {
        let now = Date()
        var subject = rule(passageWordCount: 40)
        for _ in 0..<3 { _ = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults) }
        let oldWords = MacTemporaryPauseStore.passageWordCount(for: subject, at: now, defaults: defaults)
        XCTAssertEqual(oldWords, 320)
        subject.lockdown.temporaryAllowanceResetDays = 1
        XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, at: now, defaults: defaults), oldWords)
    }

    func testTemporaryAccessUsesIndependentPassageWithoutChangingEditPassage() {
        var subject = rule(passageWordCount: 80)
        subject.lockdown.temporaryAccessPassageWordCount = 30
        XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, at: Date(), defaults: defaults), 30)
        XCTAssertEqual(DesktopRuleEditUnlock.configuration(subject.lockdown).passageWordCount, 80)
    }

    func testGrantingAPauseRecordsAnExpiryAndPublishesIt() {
        let now = Date()
        let subject = rule()

        let result = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults)

        guard case let .success(pause) = result else {
            return XCTFail("Expected the pause to be granted")
        }
        XCTAssertEqual(pause.expiresAt.timeIntervalSince(now), 600, accuracy: 1)
        XCTAssertEqual(
            MacTemporaryPauseStore.activeExpirations(at: now, defaults: defaults)[subject.id],
            pause.expiresAt
        )
    }

    /// A rule that never opted into temporary access must not be pausable, or
    /// the button would weaken a policy that deliberately forbids it.
    func testARuleThatDisallowsTemporaryAccessCannotBePaused() {
        let result = MacTemporaryPauseStore.grant(
            .tenMinutes,
            for: rule(allowsTimeExtensions: false),
            at: Date(),
            defaults: defaults
        )

        XCTAssertEqual(result, .failure(.notPermitted))
    }

    /// Extending adds to the end of the current pause rather than restarting
    /// it, so repeated grants cannot quietly stretch past the maximum.
    func testExtendingAccumulatesOntoTheExistingExpiry() {
        let now = Date()
        let subject = rule()

        _ = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults)
        let second = MacTemporaryPauseStore.grant(
            .thirtyMinutes,
            for: subject,
            at: now.addingTimeInterval(60),
            defaults: defaults
        )

        guard case let .success(pause) = second else {
            return XCTFail("Expected the extension to be granted")
        }
        XCTAssertEqual(pause.expiresAt.timeIntervalSince(now), 600 + 1_800, accuracy: 1)
        XCTAssertEqual(pause.totalMinutesGranted, 40)
        XCTAssertEqual(pause.grantCount, 2)
    }

    func testSessionMaximumIsEnforced() {
        let now = Date()
        let subject = rule(maximumHours: 1)

        for _ in 0..<2 {
            _ = MacTemporaryPauseStore.grant(.thirtyMinutes, for: subject, at: now, defaults: defaults)
        }
        let overflow = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults)

        XCTAssertEqual(overflow, .failure(.exceedsSessionMaximum(maximumMinutes: 60)))
        XCTAssertTrue(MacTemporaryPauseStore.availableDurations(for: subject, at: now, defaults: defaults).isEmpty)
    }

    /// The escalation is shared with iOS, so the second pause in a session
    /// costs the same doubled passage on both platforms.
    func testPassageLengthDoublesWithEachGrantInASession() {
        let now = Date()
        let subject = rule(passageWordCount: 40)

        XCTAssertEqual(
            MacTemporaryPauseStore.passageWordCount(for: subject, at: now, defaults: defaults),
            40
        )
        _ = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults)
        XCTAssertEqual(
            MacTemporaryPauseStore.passageWordCount(for: subject, at: now, defaults: defaults),
            80
        )
    }

    /// An expired record must never be published, and the session maximum has
    /// to reset once the pause ends rather than counting forever.
    func testExpiredPausesAreNotPublishedAndResetTheSession() {
        let now = Date()
        let subject = rule(maximumHours: 1)
        _ = MacTemporaryPauseStore.grant(.sixtyMinutes, for: subject, at: now, defaults: defaults)

        let later = now.addingTimeInterval(3_601)

        XCTAssertTrue(MacTemporaryPauseStore.activeExpirations(at: later, defaults: defaults).isEmpty)
        XCTAssertNil(MacTemporaryPauseStore.active(for: subject.id, at: later, defaults: defaults))
        XCTAssertEqual(MacTemporaryPauseStore.pruneExpired(at: later, defaults: defaults), 1)
        XCTAssertFalse(
            MacTemporaryPauseStore.availableDurations(for: subject, at: later, defaults: defaults).isEmpty,
            "The session maximum should reset once the pause has expired"
        )
    }

    func testCancellingRemovesThePause() {
        let now = Date()
        let subject = rule()
        _ = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults)

        XCTAssertTrue(MacTemporaryPauseStore.cancel(ruleID: subject.id, defaults: defaults))
        XCTAssertNil(MacTemporaryPauseStore.active(for: subject.id, at: now, defaults: defaults))
    }
}

extension MacTemporaryPauseStoreTests {
    func testAuthorizationIdentitySurvivesExtensionButChangesAfterExpiry() {
        let now = Date(timeIntervalSince1970: 1_790_000_000.123)
        let subject = rule()
        _ = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults)
        let first = MacTemporaryPauseStore.activeAuthorizationIDs(at: now, defaults: defaults)[subject.id]
        XCTAssertNotNil(first)
        _ = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now.addingTimeInterval(60), defaults: defaults)
        XCTAssertEqual(MacTemporaryPauseStore.activeAuthorizationIDs(at: now, defaults: defaults)[subject.id], first)
        let later = now.addingTimeInterval(1_800)
        _ = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: later, defaults: defaults)
        XCTAssertNotEqual(MacTemporaryPauseStore.activeAuthorizationIDs(at: later, defaults: defaults)[subject.id], first)
    }

    /// The Mac honours a sub-hour session maximum, which is the whole point of
    /// configuring one in minutes.
    func testSubHourMaximumOffersOnlyTheDurationsThatFit() {
        let now = Date()
        var subject = rule(maximumHours: 1)
        subject.lockdown.maximumTemporaryAccessMinutes = 5

        let available = MacTemporaryPauseStore.availableDurations(for: subject, at: now, defaults: defaults)

        XCTAssertEqual(available.map(\.minutes), [1, 5])
        guard case .success = MacTemporaryPauseStore.grant(.oneMinute, for: subject, at: now, defaults: defaults) else {
            return XCTFail("A one-minute pause must fit a five-minute maximum")
        }
        guard case .failure = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults) else {
            return XCTFail("Ten minutes must not fit a five-minute maximum")
        }
    }

    // MARK: - Longer than an hour

    func testLongDurationsAreOfferedOnlyWithinTheMaximumAndRemainingBudget() {
        let now = Date()
        var subject = rule(maximumHours: 8)
        subject.lockdown.maximumTemporaryAccessMinutes = 480
        XCTAssertEqual(MacTemporaryPauseStore.availableDurations(for: subject, at: now, defaults: defaults).map(\.minutes),
                       [1, 5, 10, 30, 60, 120, 240, 480])
        // Five hours already held on another device leaves three.
        XCTAssertEqual(MacTemporaryPauseStore.availableDurations(for: subject, at: now, defaults: defaults,
                                                                 otherDeviceMinutes: 300).map(\.minutes),
                       [1, 5, 10, 30, 60, 120])

        var twoHours = subject
        twoHours.lockdown.maximumTemporaryAccessMinutes = 120
        XCTAssertEqual(MacTemporaryPauseStore.availableDurations(for: twoHours, at: now, defaults: defaults).map(\.minutes),
                       [1, 5, 10, 30, 60, 120])
        XCTAssertEqual(MacTemporaryPauseStore.grant(.fourHours, for: twoHours, at: now, defaults: defaults),
                       .failure(.exceedsSessionMaximum(maximumMinutes: 120)))

        guard case let .success(pause) = MacTemporaryPauseStore.grant(.fourHours, for: subject, at: now, defaults: defaults) else {
            return XCTFail("Four hours must fit an eight-hour maximum")
        }
        XCTAssertEqual(pause.expiresAt.timeIntervalSince(now), 4 * 3_600, accuracy: 1)
        XCTAssertEqual(pause.grantCount, 1, "One request is one grant, however long")
        XCTAssertEqual(MacTemporaryPauseStore.availableDurations(for: subject, at: now, defaults: defaults).map(\.minutes),
                       [1, 5, 10, 30, 60, 120, 240])
    }

    func testLongPauseNeedsTwiceTheOneHourPassageIncludingGrowth() {
        let now = Date()
        var subject = rule(maximumHours: 8, passageWordCount: 40)
        subject.lockdown.maximumTemporaryAccessMinutes = 480
        for duration in [TemporaryAccessDuration.tenMinutes, .sixtyMinutes] {
            XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, duration: duration, at: now, defaults: defaults), 40)
        }
        for duration in [TemporaryAccessDuration.twoHours, .fourHours, .eightHours] {
            XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, duration: duration, at: now, defaults: defaults), 80)
        }
        // The session doubling applies first, then the long multiple.
        _ = MacTemporaryPauseStore.grant(.thirtyMinutes, for: subject, at: now, defaults: defaults)
        XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, duration: .sixtyMinutes, at: now, defaults: defaults), 80)
        XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, duration: .fourHours, at: now, defaults: defaults), 160)

        // Backoff growth too.
        var backoff = rule(maximumHours: 8, passageWordCount: 30)
        backoff.lockdown.temporaryAllowanceResetDays = 2
        XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: backoff, duration: .twoHours, at: now, defaults: defaults,
                                                               otherDeviceGrants: 2), 30 * 3 * 2)
    }

    func testLongPassageIsCappedAtTheMaximumPassageLength() {
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 19_200, for: .twoHours), 38_400)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 30_000, for: .eightHours), 38_400)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 38_400, for: .fourHours), 38_400)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 38_400, for: .sixtyMinutes), 38_400)
    }

    // MARK: - Access delay

    private func waitedRule(_ wait: Int) -> DesktopEnforcementRule {
        var subject = rule(maximumHours: 3)
        subject.lockdown.temporaryAccessWaitMinutes = wait
        return subject
    }

    func testGrantWithWaitIsPendingUntilItOpensAndNeverEarly() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000.25)
        let subject = waitedRule(10)
        guard case let .success(pause) = MacTemporaryPauseStore.grant(.thirtyMinutes, for: subject, at: now, defaults: defaults)
        else { return XCTFail("Expected grant") }
        let opens = try XCTUnwrap(pause.opensAt)
        XCTAssertEqual(opens, Date(timeIntervalSince1970: 1_790_000_601), "Wait rounds up to a whole second")
        XCTAssertEqual(pause.expiresAt, opens.addingTimeInterval(1_800), "The wait does not shorten the access")
        XCTAssertEqual(pause.totalMinutesGranted, 30, "Charged when granted")
        XCTAssertTrue(MacTemporaryPauseStore.activeExpirations(at: now, defaults: defaults).isEmpty)
        XCTAssertNil(MacTemporaryPauseStore.open(for: subject.id, at: opens.addingTimeInterval(-0.5), defaults: defaults))
        XCTAssertEqual(MacTemporaryPauseStore.pendingIntervals(at: now, defaults: defaults)[subject.id],
                       DateInterval(start: opens, end: pause.expiresAt))
        XCTAssertEqual(MacTemporaryPauseStore.activeExpirations(at: opens, defaults: defaults)[subject.id], pause.expiresAt)
        XCTAssertTrue(MacTemporaryPauseStore.pendingIntervals(at: opens, defaults: defaults).isEmpty)
        XCTAssertTrue(MacTemporaryPauseStore.activeExpirations(at: pause.expiresAt, defaults: defaults).isEmpty)
    }

    func testPendingGrantCanBeCancelledAndIsNotRefunded() {
        let now = Date()
        var subject = waitedRule(10)
        subject.lockdown.temporaryAllowanceResetDays = 2
        _ = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults)
        XCTAssertTrue(MacTemporaryPauseStore.cancel(ruleID: subject.id, defaults: defaults))
        XCTAssertTrue(MacTemporaryPauseStore.pendingIntervals(at: now, defaults: defaults).isEmpty)
        XCTAssertTrue(MacTemporaryPauseStore.activeExpirations(at: now.addingTimeInterval(700), defaults: defaults).isEmpty)
        XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: subject, at: now, defaults: defaults), 80,
                       "The backoff charge of a cancelled pending grant stays")
    }

    func testSecondRequestNeverOpensEarlierAndCannotLeaveAGap() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let subject = waitedRule(10)
        guard case let .success(first) = MacTemporaryPauseStore.grant(.thirtyMinutes, for: subject, at: now, defaults: defaults)
        else { return XCTFail("Expected grant") }
        let later = now.addingTimeInterval(120)
        guard case let .success(second) = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: later, defaults: defaults)
        else { return XCTFail("A contiguous extension is granted") }
        XCTAssertEqual(second.opensAt, first.opensAt, "Stacking never moves the opening earlier")
        XCTAssertEqual(second.expiresAt, first.expiresAt.addingTimeInterval(600))
        XCTAssertEqual(second.grantCount, 2)

        // A short grant whose end comes before this request's own wait is over.
        MacTemporaryPauseStore.cancel(ruleID: subject.id, defaults: defaults)
        let long = waitedRule(60)
        guard case let .success(short) = MacTemporaryPauseStore.grant(.oneMinute, for: long, at: now, defaults: defaults)
        else { return XCTFail("Expected grant") }
        XCTAssertEqual(
            MacTemporaryPauseStore.grant(.tenMinutes, for: long, at: now.addingTimeInterval(300), defaults: defaults),
            .failure(.alreadyScheduled(endsAt: short.expiresAt)))
        XCTAssertEqual(MacTemporaryPauseStore.active(for: long.id, at: now, defaults: defaults), short,
                       "A refused request changes nothing")
    }

    func testNoWaitGrantIsOpenImmediatelyAsBefore() {
        let now = Date()
        let subject = rule()
        guard case let .success(pause) = MacTemporaryPauseStore.grant(.tenMinutes, for: subject, at: now, defaults: defaults)
        else { return XCTFail("Expected grant") }
        XCTAssertNil(pause.opensAt)
        XCTAssertEqual(pause.expiresAt, now.addingTimeInterval(600))
        XCTAssertEqual(MacTemporaryPauseStore.activeExpirations(at: now, defaults: defaults)[subject.id], pause.expiresAt)
    }

    /// A full-day wait rounds its opening up past `now + 1440 min`; the
    /// publish made in the same second must still carry the pending pause.
    func testFullDayWaitIsPublishedDespiteWholeSecondRounding() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000.25)
        let subject = waitedRule(1_440)
        guard case let .success(pause) = MacTemporaryPauseStore.grant(.thirtyMinutes, for: subject, at: now, defaults: defaults)
        else { return XCTFail("Expected grant") }
        let opens = try XCTUnwrap(pause.opensAt)
        XCTAssertGreaterThan(opens, now.addingTimeInterval(86_400), "The rounding crosses the day bound")
        let interval = try XCTUnwrap(MacTemporaryPauseStore.pendingIntervals(at: now, defaults: defaults)[subject.id])
        let published = try XCTUnwrap(DesktopBlockProfile.clampedPendingPause(
            interval, maximumMinutes: subject.lockdown.effectiveMaximumTemporaryAccessMinutes, now: now))
        XCTAssertEqual(published.start, opens, "Published with its own opening, not earlier")
        XCTAssertEqual(published.end, pause.expiresAt)
        // Anything further out than the rounding is still refused.
        XCTAssertNil(DesktopBlockProfile.clampedPendingPause(
            DateInterval(start: now.addingTimeInterval(86_400 + 60), duration: 600),
            maximumMinutes: 180, now: now))
    }

    /// A pending pause the published policy never carried still opens: the
    /// store, not the last published policy, decides what to republish.
    func testOpenedPauseMissingFromPublishedPolicyIsRepublished() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var subject = waitedRule(10)
        guard case let .success(pause) = MacTemporaryPauseStore.grant(.thirtyMinutes, for: subject, at: now, defaults: defaults)
        else { return XCTFail("Expected grant") }
        let opens = try XCTUnwrap(pause.opensAt)
        let stored = MacTemporaryPauseStore.load(defaults: defaults)
        // Published without the pending window, as if it had been dropped.
        XCTAssertNil(subject.pendingPauseOpensAt)
        XCTAssertTrue(MacTemporaryPauseStore.openedPausesNeedingPublication(
            stored: stored, published: [subject], at: opens.addingTimeInterval(-1)).isEmpty,
            "Nothing is republished before the opening")
        XCTAssertEqual(MacTemporaryPauseStore.openedPausesNeedingPublication(
            stored: stored, published: [subject], at: opens), [subject.id])
        // Once republished as an open pause it is no longer due.
        subject.pausedUntil = pause.expiresAt
        XCTAssertTrue(MacTemporaryPauseStore.openedPausesNeedingPublication(
            stored: stored, published: [subject], at: opens).isEmpty)
        // A rule that cannot carry a pause is never due, so it cannot loop.
        var closed = subject
        closed.pausedUntil = nil
        closed.lockdown.allowsTimeExtensions = false
        XCTAssertTrue(MacTemporaryPauseStore.openedPausesNeedingPublication(
            stored: stored, published: [closed], at: opens).isEmpty)
        // A pending opening already in the published policy is still due, as before.
        var carried = subject
        carried.pausedUntil = nil
        carried.pendingPauseOpensAt = opens
        carried.pendingPauseUntil = pause.expiresAt
        XCTAssertEqual(MacTemporaryPauseStore.openedPausesNeedingPublication(
            stored: [:], published: [carried], at: opens), [carried.id])
    }

    /// Audit round 2, finding 13: a temporarily locked keychain never moves
    /// lock state into the editable preferences plist.
    func testLockedKeychainIsTransientNotAFallback() {
        XCTAssertEqual(KeychainProtectedLedger.classify(errSecInteractionNotAllowed), .transient)
        XCTAssertEqual(KeychainProtectedLedger.classify(errSecMissingEntitlement), .fallback)
        XCTAssertEqual(KeychainProtectedLedger.classify(errSecNotAvailable), .fallback)
        XCTAssertEqual(KeychainProtectedLedger.classify(errSecItemNotFound), .other)
    }

    // MARK: Block-page grants reach other devices

    private func browserEvent(_ group: UUID, minutes: Int, endsIn: TimeInterval, at now: Date,
                              source: BypassEvent.Source = .browser, id: UUID = UUID()) -> BypassEvent {
        BypassEvent(id: id, groupID: group, groupName: "G", grantedAt: now.addingTimeInterval(-60),
                    expiresAt: now.addingTimeInterval(endsIn), grantedMinutes: minutes, source: source)
    }

    func testABlockPageGrantIsSharedOnceWhileItRuns() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let group = UUID()
        let event = browserEvent(group, minutes: 10, endsIn: 540, at: now)
        let first = BrowserPauseSharing.sharesToPublish(events: [event], alreadyShared: [], appPauseEnds: [:], at: now)
        XCTAssertEqual(first, [.init(ruleID: group, minutesGranted: 10, endsAt: event.expiresAt, eventID: event.id)])
        XCTAssertTrue(BrowserPauseSharing.sharesToPublish(
            events: [event], alreadyShared: [event.id], appPauseEnds: [:], at: now).isEmpty,
            "A grant already published is not published again")
    }

    func testExpiredAppAndDisableEventsAreNotShared() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let events = [
            browserEvent(UUID(), minutes: 5, endsIn: -1, at: now),
            browserEvent(UUID(), minutes: 5, endsIn: 300, at: now, source: .app),
            browserEvent(BypassEvent.allWebBlocksGroupID, minutes: 10, endsIn: 300, at: now, source: .browser),
            browserEvent(UUID(), minutes: 0, endsIn: 300, at: now),
        ]
        XCTAssertTrue(BrowserPauseSharing.sharesToPublish(events: events, alreadyShared: [], appPauseEnds: [:], at: now).isEmpty)
    }

    func testOnlyTheLatestGrantPerGroupAndNeverOverALongerAppPause() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let group = UUID(), other = UUID()
        let short = browserEvent(group, minutes: 5, endsIn: 240, at: now)
        let long = browserEvent(group, minutes: 30, endsIn: 1_740, at: now)
        let covered = browserEvent(other, minutes: 5, endsIn: 240, at: now)
        let shares = BrowserPauseSharing.sharesToPublish(
            events: [short, long, covered], alreadyShared: [],
            appPauseEnds: [other: now.addingTimeInterval(3_600)], at: now)
        XCTAssertEqual(shares.map(\.eventID), [long.id],
            "The group's last-ending grant is shared; a group with a longer app pause keeps that record")
    }

    // MARK: Batch access

    func testAnAddedRuleIsPausedUntilItsAnchorEndsAndNeverLonger() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let anchor = rule(), added = rule()
        guard case let .success(pause) = MacTemporaryPauseStore.grant(.thirtyMinutes, for: anchor, at: now, defaults: defaults)
        else { return XCTFail("Expected grant") }
        let later = now.addingTimeInterval(10 * 60 + 30)
        guard case let .success(joined) = MacTemporaryPauseStore.grantAddOn(until: pause.expiresAt, for: added, at: later, defaults: defaults)
        else { return XCTFail("Expected add-on") }
        XCTAssertEqual(joined.expiresAt, pause.expiresAt, "The anchor's end, to the second")
        XCTAssertNil(joined.opensAt, "Open at once")
        // The per-rule fields the policy is built from.
        let published = MacTemporaryPauseStore.activeExpirations(at: later, defaults: defaults)
        XCTAssertEqual(published[added.id], pause.expiresAt)
        XCTAssertEqual(published[anchor.id], pause.expiresAt)
        XCTAssertTrue(MacTemporaryPauseStore.pendingIntervals(at: later, defaults: defaults).isEmpty)
        XCTAssertTrue(MacTemporaryPauseStore.activeExpirations(at: pause.expiresAt, defaults: defaults).isEmpty, "Both close together")
    }

    func testAnAddedRulesOwnSessionLimitEndsItEarlier() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var added = rule(maximumHours: 1)
        added.lockdown.maximumTemporaryAccessMinutes = 10
        let end = now.addingTimeInterval(45 * 60)
        guard case let .success(joined) = MacTemporaryPauseStore.grantAddOn(until: end, for: added, at: now, defaults: defaults)
        else { return XCTFail("Expected add-on") }
        XCTAssertEqual(joined.expiresAt, now.addingTimeInterval(TimeInterval(added.lockdown.effectiveMaximumTemporaryAccessMinutes) * 60))
        XCTAssertLessThan(joined.expiresAt, end)
        XCTAssertEqual(joined.totalMinutesGranted, added.lockdown.effectiveMaximumTemporaryAccessMinutes)
        // Minutes another device already spent come off it too.
        MacTemporaryPauseStore.cancel(ruleID: added.id, defaults: defaults)
        let maximum = added.lockdown.effectiveMaximumTemporaryAccessMinutes
        guard case .failure(.addOnUnavailable) = MacTemporaryPauseStore.grantAddOn(
            until: end, for: added, at: now, defaults: defaults, otherDeviceMinutes: maximum)
        else { return XCTFail("Nothing left in its own session") }
        guard case .failure(.addOnUnavailable) = MacTemporaryPauseStore.grantAddOn(until: now, for: rule(), at: now, defaults: defaults)
        else { return XCTFail("An anchor that has ended gives nothing") }
    }

    func testAnAddOnIsAccountedExactlyAsAGrantOfItsOwn() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var solo = rule(maximumHours: 2, passageWordCount: 30), added = rule(maximumHours: 2, passageWordCount: 30)
        solo.lockdown.temporaryAllowanceResetDays = 2
        added.lockdown.temporaryAllowanceResetDays = 2
        guard case let .success(own) = MacTemporaryPauseStore.grant(.thirtyMinutes, for: solo, at: now, defaults: defaults),
              case let .success(joined) = MacTemporaryPauseStore.grantAddOn(until: own.expiresAt, for: added, at: now, defaults: defaults)
        else { return XCTFail("Expected both") }
        XCTAssertEqual(joined.totalMinutesGranted, own.totalMinutesGranted)
        XCTAssertEqual(joined.grantCount, own.grantCount)
        XCTAssertEqual(joined.expiresAt, own.expiresAt)
        // Same session spend, same doubling, same backoff afterwards.
        for date in [now.addingTimeInterval(60), own.expiresAt.addingTimeInterval(60), now.addingTimeInterval(3 * 86_400)] {
            MacTemporaryPauseStore.pruneExpired(at: date, defaults: defaults)
            XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: added, at: date, defaults: defaults),
                           MacTemporaryPauseStore.passageWordCount(for: solo, at: date, defaults: defaults))
            XCTAssertEqual(MacTemporaryPauseStore.remainingMinutes(for: added, at: date, defaults: defaults),
                           MacTemporaryPauseStore.remainingMinutes(for: solo, at: date, defaults: defaults))
        }
        XCTAssertEqual(MacTemporaryPauseStore.passageWordCount(for: added, at: now.addingTimeInterval(60), defaults: defaults), 60,
                       "30 doubled, as after any one grant")
    }

    func testAddingNeverExtendsOrReplacesAccessARuleAlreadyHas() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let open = rule(), waiting = waitedRule(10)
        var off = rule()
        off.lockdown.allowsTimeExtensions = false
        guard case let .success(first) = MacTemporaryPauseStore.grant(.tenMinutes, for: open, at: now, defaults: defaults),
              case .success = MacTemporaryPauseStore.grant(.tenMinutes, for: waiting, at: now, defaults: defaults)
        else { return XCTFail("Expected grants") }
        let end = now.addingTimeInterval(3_600)
        for subject in [open, waiting] {
            guard case .failure(.alreadyScheduled) = MacTemporaryPauseStore.grantAddOn(until: end, for: subject, at: now, defaults: defaults)
            else { return XCTFail("A live or scheduled pause is never touched") }
        }
        XCTAssertEqual(MacTemporaryPauseStore.load(defaults: defaults)[open.id]?.expiresAt, first.expiresAt)
        XCTAssertNotNil(MacTemporaryPauseStore.pendingIntervals(at: now, defaults: defaults)[waiting.id], "Its wait is not skipped")
        guard case .failure(.notPermitted) = MacTemporaryPauseStore.grantAddOn(until: end, for: off, at: now, defaults: defaults)
        else { return XCTFail("Temporary access is off") }
    }

    func testABatchWaitOnlyEverLengthensARulesOwnWait() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let none = rule(), ten = waitedRule(10), thirty = waitedRule(30)
        guard case let .success(a) = MacTemporaryPauseStore.grant(.thirtyMinutes, for: none, at: now, defaults: defaults, minimumWaitMinutes: 10),
              case let .success(b) = MacTemporaryPauseStore.grant(.thirtyMinutes, for: ten, at: now, defaults: defaults, minimumWaitMinutes: 10),
              case let .success(c) = MacTemporaryPauseStore.grant(.thirtyMinutes, for: thirty, at: now, defaults: defaults, minimumWaitMinutes: 10)
        else { return XCTFail("Expected grants") }
        XCTAssertEqual(a.opensAt, b.opensAt, "Opened together after the longest wait asked of them")
        XCTAssertEqual(try XCTUnwrap(a.opensAt).timeIntervalSince(now), 600, accuracy: 1)
        XCTAssertEqual(a.expiresAt, try XCTUnwrap(a.opensAt).addingTimeInterval(1_800))
        XCTAssertEqual(try XCTUnwrap(c.opensAt).timeIntervalSince(now), 1_800, accuracy: 1, "Its own longer wait is never shortened")
        XCTAssertEqual(a.totalMinutesGranted, 30)
        XCTAssertEqual(a.grantCount, 1)
    }
}
