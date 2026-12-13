import XCTest

/// A hand-edited pause ledger must not be able to hold a rule open longer than
/// the rule's own session maximum, however often the app republishes it.
final class DesktopPauseBoundTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    func testAppClampsForgedExpiryToSessionMaximum() {
        let forged = now.addingTimeInterval(5 * 365 * 86_400)
        XCTAssertEqual(
            DesktopBlockProfile.clampedPause(forged, maximumMinutes: 180, now: now),
            now.addingTimeInterval(3 * 3_600)
        )
        XCTAssertNil(DesktopBlockProfile.clampedPause(now.addingTimeInterval(-1), maximumMinutes: 180, now: now))
        XCTAssertNil(DesktopBlockProfile.clampedPause(forged, maximumMinutes: 0, now: now))
    }

    func testFilterCapsSessionFromFirstSightingAcrossRepublishes() {
        let forged = now.addingTimeInterval(365 * 86_400)
        let first = makePolicy(pausedUntil: forged).boundingPauses(from: .empty, at: now)
        XCTAssertEqual(first.rules[0].pausedUntil, now.addingTimeInterval(3 * 3_600))
        XCTAssertEqual(first.rules[0].pauseSessionStartedAt, now)

        // Two hours later the app republishes the same forged claim.
        let later = now.addingTimeInterval(2 * 3_600)
        let second = makePolicy(pausedUntil: forged).boundingPauses(from: first, at: later)
        XCTAssertEqual(second.rules[0].pausedUntil, now.addingTimeInterval(3 * 3_600),
                       "The ceiling is anchored to the first sighting, not the latest publish")

        // After the ceiling, a continuing claim earns nothing more.
        let exhausted = now.addingTimeInterval(4 * 3_600)
        let third = makePolicy(pausedUntil: forged).boundingPauses(from: second, at: exhausted)
        XCTAssertNil(third.rules[0].pausedUntil)
        XCTAssertEqual(third.rules[0].pauseSessionStartedAt, now, "An exhausted session is remembered")
        let fourth = makePolicy(pausedUntil: forged).boundingPauses(from: third, at: exhausted.addingTimeInterval(60))
        XCTAssertNil(fourth.rules[0].pausedUntil)
    }

    // Audit round 1, finding 7: a pause granted while the clock was moved
    // forward is bounded from trusted time, and keeps that bound once the
    // clock is set back.
    func testPauseGrantedUnderAForwardClockIsBoundedFromTrustedTime() {
        defer { ClockTamperGuard.shared.setOffsetForTesting(0) }
        let forwardWall = now.addingTimeInterval(5 * 3_600)
        ClockTamperGuard.shared.setOffsetForTesting(-5 * 3_600)
        // The app claims 3 hours from the forward wall clock.
        let claim = forwardWall.addingTimeInterval(3 * 3_600)
        let first = makePolicy(pausedUntil: claim).boundingPauses(from: .empty, at: forwardWall)
        XCTAssertEqual(first.rules[0].pauseSessionStartedAt, now, "The session starts at trusted time")
        // Clock set back: the ceiling stays three hours from the true start.
        ClockTamperGuard.shared.setOffsetForTesting(0)
        let restored = makePolicy(pausedUntil: claim).boundingPauses(from: first, at: now.addingTimeInterval(60))
        XCTAssertEqual(restored.rules[0].pausedUntil, now.addingTimeInterval(3 * 3_600))
    }

    func testSessionResetsOnceTheAppStopsClaimingAPause() {
        let first = makePolicy(pausedUntil: now.addingTimeInterval(1_800)).boundingPauses(from: .empty, at: now)
        let cleared = makePolicy(pausedUntil: nil).boundingPauses(from: first, at: now.addingTimeInterval(1_900))
        XCTAssertNil(cleared.rules[0].pauseSessionStartedAt)

        let regrantAt = now.addingTimeInterval(7_200)
        let regrant = makePolicy(pausedUntil: regrantAt.addingTimeInterval(3_600))
            .boundingPauses(from: cleared, at: regrantAt)
        XCTAssertEqual(regrant.rules[0].pausedUntil, regrantAt.addingTimeInterval(3_600))
    }

    func testRuleWithoutTemporaryAccessCarriesNoPause() {
        var policy = makePolicy(pausedUntil: now.addingTimeInterval(600))
        policy.rules[0].lockdown.allowsTimeExtensions = false
        XCTAssertNil(policy.boundingPauses(from: .empty, at: now).rules[0].pausedUntil)
    }

    func testNativeOnlyRuleKeepsItsPause() {
        var policy = makePolicy(pausedUntil: now.addingTimeInterval(600))
        policy.rules[0].lockdown.allowsTimeExtensions = false
        policy.rules[0].lockdown.requiresNativeTemporaryAccess = true
        XCTAssertEqual(policy.boundingPauses(from: .empty, at: now).rules[0].pausedUntil,
                       now.addingTimeInterval(600))
    }

    func testMinuteBasedNativePauseSurvivesWithZeroLegacyHours() {
        var policy = makePolicy(pausedUntil: now.addingTimeInterval(600))
        policy.rules[0].lockdown.allowsTimeExtensions = false
        policy.rules[0].lockdown.requiresNativeTemporaryAccess = true
        policy.rules[0].lockdown.maximumTimeExtensionHours = 0
        policy.rules[0].lockdown.maximumTemporaryAccessMinutes = 30
        let accepted = policy.boundingPauses(from: .empty, at: now)
        XCTAssertEqual(accepted.rules[0].pausedUntil, now.addingTimeInterval(600))
        XCTAssertTrue(accepted.activeRules(at: now).isEmpty)
    }

    func testMinuteMaximumRemainsAnchoredAcrossRepublishes() {
        var policy = makePolicy(pausedUntil: now.addingTimeInterval(7_200))
        policy.rules[0].lockdown.maximumTimeExtensionHours = 1
        policy.rules[0].lockdown.maximumTemporaryAccessMinutes = 90
        let first = policy.boundingPauses(from: .empty, at: now)
        XCTAssertEqual(first.rules[0].pausedUntil, now.addingTimeInterval(5_400))
        let later = policy.boundingPauses(from: first, at: now.addingTimeInterval(600))
        XCTAssertEqual(later.rules[0].pausedUntil, first.rules[0].pausedUntil)
    }

    func testNewAuthorizedSessionDoesNotInheritYesterdayExhaustedCap() {
        var yesterday = makePolicy(pausedUntil: nil)
        yesterday.rules[0].pauseSessionStartedAt = now.addingTimeInterval(-86_400)
        yesterday.rules[0].pauseAuthorizationID = "yesterday"
        var today = makePolicy(pausedUntil: now.addingTimeInterval(600))
        today.rules[0].pauseAuthorizationID = "today"
        let accepted = today.boundingPauses(from: yesterday, at: now)
        XCTAssertEqual(accepted.rules[0].pausedUntil, now.addingTimeInterval(600))
        XCTAssertEqual(accepted.rules[0].pauseSessionStartedAt, now)

        today.rules[0].pausedUntil = now.addingTimeInterval(86_400)
        let republished = today.boundingPauses(from: accepted, at: now.addingTimeInterval(600))
        XCTAssertEqual(republished.rules[0].pausedUntil, now.addingTimeInterval(10_800))
        XCTAssertEqual(republished.rules[0].pauseSessionStartedAt, now)
    }

    private func makePolicy(pausedUntil: Date?) -> DesktopEnforcementPolicy {
        DesktopEnforcementPolicy(
            revision: 2,
            issuedAt: now,
            rules: [DesktopEnforcementRule(
                id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
                name: "Social",
                isEnabled: true,
                enforcementMode: .blockList,
                windows: [],
                domains: ["example.com"],
                macApplicationIdentifiers: [],
                windowsExecutablePaths: [],
                windowsPublisherRules: [],
                lockdown: DesktopLockdownPolicy(
                    severity: "delayed",
                    unlockDelayDays: 3,
                    passageWordCount: 40,
                    confirmationWindowHours: 24,
                    editWindowHours: 24,
                    allowsTimeExtensions: true,
                    maximumTimeExtensionHours: 3
                ),
                pausedUntil: pausedUntil
            )],
            weakeningAuthorizationExpiresAt: nil
        )
    }

    // MARK: - Access delay (a pending pause)

    private func pendingRule(opens: Date, until: Date, maximumHours: Int = 3) -> DesktopEnforcementRule {
        var rule = makePolicy(pausedUntil: nil).rules[0]
        rule.windows = [DesktopTimeWindow(weekdays: Set(1...7), startMinutes: 0, endMinutes: 1_440)]
        rule.lockdown.maximumTimeExtensionHours = maximumHours
        rule.pendingPauseOpensAt = opens
        rule.pendingPauseUntil = until
        return rule
    }

    func testPendingPauseIsClosedUntilItOpensThenOpenUntilItsEnd() {
        let opens = now.addingTimeInterval(600), until = opens.addingTimeInterval(1_800)
        let rule = pendingRule(opens: opens, until: until)
        XCTAssertFalse(rule.isPaused(at: now), "Pending right after the passage")
        XCTAssertFalse(rule.isPaused(at: opens.addingTimeInterval(-0.001)), "Never early")
        XCTAssertTrue(rule.isPaused(at: opens))
        XCTAssertEqual(rule.activePauseEnd(at: opens), until)
        XCTAssertFalse(rule.isPaused(at: until))
        let policy = DesktopEnforcementPolicy(revision: 2, issuedAt: now, rules: [rule], weakeningAuthorizationExpiresAt: nil)
        XCTAssertTrue(policy.blocksDomain("example.com", at: now.addingTimeInterval(599)))
        XCTAssertFalse(policy.blocksDomain("example.com", at: opens.addingTimeInterval(1)))
        XCTAssertTrue(policy.blocksDomain("example.com", at: until))
    }

    func testFilterBoundsAPendingPauseFromItsOpening() {
        let opens = now.addingTimeInterval(3_600)
        var policy = makePolicy(pausedUntil: nil)
        policy.rules = [pendingRule(opens: opens, until: opens.addingTimeInterval(30 * 3_600), maximumHours: 1)]
        let bounded = policy.boundingPauses(from: .empty, at: now).rules[0]
        XCTAssertEqual(bounded.pendingPauseOpensAt, opens, "The opening is never moved earlier")
        XCTAssertEqual(bounded.pendingPauseUntil, opens.addingTimeInterval(3_600))
        XCTAssertNil(bounded.pausedUntil)

        policy.rules[0].lockdown.allowsTimeExtensions = false
        let refused = policy.boundingPauses(from: .empty, at: now).rules[0]
        XCTAssertNil(refused.pendingPauseOpensAt)
        XCTAssertNil(refused.pendingPauseUntil)
    }

    /// An installed filter built before waits knows only `pausedUntil`. The app
    /// must never put a pending grant there, and the JSON a reader without the
    /// new keys sees carries no pause at all.
    func testAPendingGrantIsNeverPublishedAsPausedUntil() throws {
        var cloud = CloudRulePreference(name: "Social", windows: [], domains: [
            CloudDomainPreference(domain: "example.com", category: "social", source: "user")])
        cloud.lockdown.allowsTimeExtensions = true
        cloud.lockdown.setTemporaryAccessWait(minutes: 10)
        let opens = now.addingTimeInterval(600)
        let profile = DesktopBlockProfile(
            cloudRules: [cloud],
            pendingTemporaryPauses: [cloud.id: DateInterval(start: opens, end: opens.addingTimeInterval(1_800))],
            now: now)
        XCTAssertNil(profile.rules[0].pausedUntil)
        XCTAssertEqual(profile.rules[0].pendingPauseOpensAt, opens)
        XCTAssertEqual(profile.rules[0].pendingPauseUntil, opens.addingTimeInterval(1_800))

        let published = DesktopEnforcementPolicy(blockProfile: profile, revision: 3, issuedAt: now)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(published)) as? [String: Any])
        let rule = try XCTUnwrap((json["rules"] as? [[String: Any]])?.first)
        XCTAssertNil(rule["pausedUntil"], "An older filter reads only this key")
        let lockdown = try XCTUnwrap(rule["lockdown"] as? [String: Any])
        XCTAssertEqual(lockdown["allowsTimeExtensions"] as? Bool, false,
                       "A waited group is native-only, so an older block page cannot grant around the wait")
        XCTAssertEqual(lockdown["requiresNativeTemporaryAccess"] as? Bool, true)

        // Already open, or opening more than a day away: not published as pending.
        XCTAssertNil(DesktopBlockProfile.clampedPendingPause(DateInterval(start: now, end: opens), maximumMinutes: 60, now: now))
        XCTAssertNil(DesktopBlockProfile.clampedPendingPause(
            DateInterval(start: now.addingTimeInterval(1_441 * 60), duration: 60), maximumMinutes: 60, now: now))
    }

    func testShorterWaitIsAWeakeningAndLongerIsStricter() {
        let old = pendingRule(opens: now, until: now)
        var longer = old; longer.lockdown.temporaryAccessWaitMinutes = 30
        var shorter = longer; shorter.lockdown.temporaryAccessWaitMinutes = 10
        XCTAssertTrue(DesktopPolicyRestrictionEvaluator.isSameOrStricter(old: old, new: longer))
        XCTAssertFalse(DesktopPolicyRestrictionEvaluator.isSameOrStricter(old: longer, new: shorter))
        XCTAssertFalse(DesktopPolicyRestrictionEvaluator.isSameOrStricter(old: longer, new: old))
        XCTAssertTrue(DesktopPolicyRestrictionEvaluator.isSameOrStricter(old: shorter, new: longer))
        XCTAssertTrue(longer.lockdown.needsNativeTemporaryAccess)
        XCTAssertFalse(old.lockdown.needsNativeTemporaryAccess)

        // A synced weakening of a locked rule is held for the rule's delay.
        let held = RemoteWeakeningHold.apply(previous: [longer], proposed: [shorter], exempt: [], holds: [:], now: now)
        XCTAssertEqual(held.rules[0].lockdown.temporaryAccessWaitMinutes, 30)
        XCTAssertEqual(held.held.count, 1)
    }

    // MARK: - Audit round 2, finding 9: block-page pauses

    private func blockPagePause(_ policy: DesktopEnforcementPolicy, grantedAt: Date, seconds: Int, session: Date? = nil) -> BlockPageTemporaryPause {
        let id = policy.rules[0].id
        var pause = BlockPageTemporaryPause(ruleID: id, policyRevision: policy.revision,
            policyFingerprint: policy.temporaryPauseFingerprint(for: id), grantedAt: grantedAt,
            expiresAt: grantedAt.addingTimeInterval(TimeInterval(seconds)), durationSeconds: seconds, requestID: UUID())
        pause.sessionStartedAt = session
        return pause
    }

    func testBlockPagePausesAreBoundedByTheGroupMaximumAcrossAChain() {
        var policy = makePolicy(pausedUntil: nil)
        policy.rules[0].lockdown.maximumTimeExtensionHours = 1
        policy.rules[0].lockdown.maximumTemporaryAccessMinutes = 60
        XCTAssertFalse(policy.rules[0].lockdown.needsNativeTemporaryAccess)
        // Third chained hour-long grant, session started 100 minutes ago.
        let start = now.addingTimeInterval(-100 * 60)
        let chained = blockPagePause(policy, grantedAt: now.addingTimeInterval(-60), seconds: 3_600, session: start)
        XCTAssertNil(policy.validatedTemporaryPauseExpirations(from: [chained], at: now)[policy.rules[0].id],
                     "an unbroken run past the maximum gives no more access")
        let early = blockPagePause(policy, grantedAt: now.addingTimeInterval(-60), seconds: 3_600, session: now.addingTimeInterval(-50 * 60))
        XCTAssertEqual(policy.validatedTemporaryPauseExpirations(from: [early], at: now)[policy.rules[0].id],
                       now.addingTimeInterval(10 * 60))
    }

    func testGroupsWithASmallerMaximumUseTheNativePath() {
        var lockdown = makePolicy(pausedUntil: nil).rules[0].lockdown
        lockdown.maximumTemporaryAccessMinutes = 30
        XCTAssertTrue(lockdown.needsNativeTemporaryAccess)
    }

    func testBlockPageOffersOnlyDurationsLeftInTheSession() {
        XCTAssertEqual(BlockPagePauseDuration.offeredSeconds(maximumMinutes: nil, sessionStartedAt: nil, at: now), [60, 300, 600, 1_800, 3_600])
        XCTAssertEqual(BlockPagePauseDuration.offeredSeconds(maximumMinutes: 60, sessionStartedAt: now.addingTimeInterval(-50 * 60), at: now), [60, 300, 600])
        XCTAssertEqual(BlockPagePauseDuration.offeredSeconds(maximumMinutes: 60, sessionStartedAt: now.addingTimeInterval(-60 * 60), at: now), [])
    }

    /// The helper offers more than an hour only when the filter reports that
    /// it accepts it; an older filter reports nothing and gets an hour at most.
    func testBlockPageOffersLongPausesOnlyToAFilterThatAcceptsThem() {
        XCTAssertEqual(BlockPagePauseDuration.offeredSeconds(maximumMinutes: 480, sessionStartedAt: nil, at: now),
                       [60, 300, 600, 1_800, 3_600])
        XCTAssertEqual(BlockPagePauseDuration.offeredSeconds(maximumMinutes: 480, sessionStartedAt: nil, longestMinutes: 480, at: now),
                       [60, 300, 600, 1_800, 3_600, 7_200, 14_400, 28_800])
        XCTAssertEqual(BlockPagePauseDuration.offeredSeconds(maximumMinutes: 120, sessionStartedAt: nil, longestMinutes: 480, at: now),
                       [60, 300, 600, 1_800, 3_600, 7_200])
        // Three hours into an eight-hour session: four hours still fit, eight do not.
        XCTAssertEqual(BlockPagePauseDuration.offeredSeconds(maximumMinutes: 480, sessionStartedAt: now.addingTimeInterval(-3 * 3_600),
                                                             longestMinutes: 480, at: now).last, 14_400)
        XCTAssertEqual(BlockPagePauseDuration.label(for: 28_800), "8 hours")
        XCTAssertEqual(BlockPagePauseDuration.passageWordCount(base: 40, seconds: 3_600), 40)
        XCTAssertEqual(BlockPagePauseDuration.passageWordCount(base: 40, seconds: 14_400), 80)
        XCTAssertEqual(BlockPagePauseDuration.passageWordCount(base: 300, seconds: 28_800), 600)
    }

    func testFourHourBlockPagePauseIsClampedByATwoHourMaximum() {
        var policy = makePolicy(pausedUntil: nil)
        policy.rules[0].lockdown.maximumTimeExtensionHours = 2
        policy.rules[0].lockdown.maximumTemporaryAccessMinutes = 120
        XCTAssertFalse(policy.rules[0].lockdown.needsNativeTemporaryAccess)
        let long = blockPagePause(policy, grantedAt: now, seconds: 14_400)
        XCTAssertTrue(long.isStructurallyValid())
        XCTAssertEqual(policy.validatedTemporaryPauseExpirations(from: [long], at: now.addingTimeInterval(60))[policy.rules[0].id],
                       now.addingTimeInterval(2 * 3_600))
        // Not one of the offered durations: refused outright.
        XCTAssertFalse(blockPagePause(policy, grantedAt: now, seconds: 5_400).isStructurallyValid())
        XCTAssertFalse(blockPagePause(policy, grantedAt: now, seconds: 36_000).isStructurallyValid())
    }
}
