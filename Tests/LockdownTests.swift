import XCTest
@testable import Holdfast

final class LockdownTests: XCTestCase {
    func testAllowanceEndAcceptsWholeSecondBoundaryButRejectsOldCallbackAfterExtension() {
        let boundary = Date(timeIntervalSince1970: 1_700_000_600)
        var allowance = RuleTimeAllowance(
            ruleID: UUID(), expiresAt: boundary.addingTimeInterval(0.875),
            totalMinutesGranted: 10, grantCount: 1, restoreUsageShield: false
        )
        XCTAssertFalse(allowance.isDueForMonitorEnd(at: boundary.addingTimeInterval(-1)))
        XCTAssertTrue(allowance.isDueForMonitorEnd(at: boundary))
        allowance.expiresAt = allowance.expiresAt.addingTimeInterval(600)
        XCTAssertFalse(allowance.isDueForMonitorEnd(at: boundary))
    }
    func testTemporaryAccessOffersOneMinuteThroughAnHour() {
        XCTAssertEqual(TemporaryAccessDuration.allCases.map(\.rawValue), [1, 5, 10, 30, 60, 120, 240, 480])
        XCTAssertEqual(TemporaryAccessDuration.thirtyMinutes.seconds, 30 * 60)
        XCTAssertEqual(TemporaryAccessDuration.oneMinute.seconds, 60)
    }

    func testTemporaryAccessCapUsesCumulativeMinutes() {
        XCTAssertTrue(TimeAllowancePolicy.canGrant(
            .thirtyMinutes,
            afterMinutes: 120,
            maximumMinutes: 180
        ))
        XCTAssertTrue(TimeAllowancePolicy.canGrant(
            .sixtyMinutes,
            afterMinutes: 120,
            maximumMinutes: 180
        ))
        XCTAssertFalse(TimeAllowancePolicy.canGrant(
            .tenMinutes,
            afterMinutes: 180,
            maximumMinutes: 180
        ))
        XCTAssertFalse(TimeAllowancePolicy.canGrant(
            .sixtyMinutes,
            afterMinutes: 150,
            maximumMinutes: 180
        ))
    }

    func testLegacyHourlyAllowanceDecodesWithMinuteAndGrantAccounting() throws {
        struct LegacyAllowance: Encodable {
            var ruleID: UUID
            var expiresAt: Date
            var incrementsGranted: Int
            var restoreUsageShield: Bool
        }

        let id = UUID()
        let expiry = Date(timeIntervalSinceReferenceDate: 12_345)
        let data = try JSONEncoder().encode(LegacyAllowance(
            ruleID: id,
            expiresAt: expiry,
            incrementsGranted: 2,
            restoreUsageShield: true
        ))
        let decoded = try JSONDecoder().decode(RuleTimeAllowance.self, from: data)

        XCTAssertEqual(decoded.ruleID, id)
        XCTAssertEqual(decoded.expiresAt, expiry)
        XCTAssertEqual(decoded.incrementsGranted, 2)
        XCTAssertEqual(decoded.grantCount, 2)
        XCTAssertEqual(decoded.totalMinutesGranted, 120)
        XCTAssertTrue(decoded.restoreUsageShield)
    }

    func testMinuteAllowanceRoundTripsNewAccounting() throws {
        let original = RuleTimeAllowance(
            ruleID: UUID(),
            expiresAt: Date(timeIntervalSinceReferenceDate: 54_321),
            totalMinutesGranted: 40,
            grantCount: 2,
            restoreUsageShield: false
        )

        let decoded = try JSONDecoder().decode(
            RuleTimeAllowance.self,
            from: JSONEncoder().encode(original)
        )

        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.incrementsGranted, decoded.grantCount)
    }

    func testShieldEligibilityUsesRuleModeEnabledStateAndOptIn() {
        let activeWindow = TimeWindow(
            weekdays: [2],
            startMinutes: 0,
            endMinutes: 1_439
        )
        var selectedBlockList = BlockingRule()
        selectedBlockList.lockdownPolicy.allowsTimeExtensions = true
        selectedBlockList.windows = [activeWindow]

        var selectedFortress = BlockingRule()
        selectedFortress.enforcementMode = .fortressAllowList
        selectedFortress.lockdownPolicy.allowsTimeExtensions = true
        selectedFortress.windows = [activeWindow]

        var unselectedFortress = BlockingRule()
        unselectedFortress.enforcementMode = .fortressAllowList
        unselectedFortress.lockdownPolicy.allowsTimeExtensions = true
        unselectedFortress.windows = [activeWindow]

        var disabled = BlockingRule()
        disabled.isEnabled = false
        disabled.lockdownPolicy.allowsTimeExtensions = true
        disabled.windows = [activeWindow]

        var notOptedIn = BlockingRule()
        notOptedIn.windows = [activeWindow]
        let selected = Set([selectedBlockList.id, selectedFortress.id, disabled.id, notOptedIn.id])
        let result = ShieldTemporaryAccessCoordinator.eligibleRuleIDs(
            rules: [selectedBlockList, selectedFortress, unselectedFortress, disabled, notOptedIn],
            at: start,
            targetIsSelected: { selected.contains($0.id) }
        )

        XCTAssertEqual(Set(result), Set([selectedBlockList.id, unselectedFortress.id]))
    }

    func testShieldEligibilityExcludesInactiveOverlappingAndAlreadyPausedRules() {
        let activeWindow = TimeWindow(weekdays: [2], startMinutes: 0, endMinutes: 1_439)
        var active = BlockingRule()
        active.lockdownPolicy.allowsTimeExtensions = true
        active.windows = [activeWindow]

        var inactive = BlockingRule()
        inactive.lockdownPolicy.allowsTimeExtensions = true
        inactive.windows = []

        let selected = Set([active.id, inactive.id])
        XCTAssertEqual(
            ShieldTemporaryAccessCoordinator.eligibleRuleIDs(
                rules: [inactive, active],
                at: start,
                targetIsSelected: { selected.contains($0.id) }
            ),
            [active.id]
        )
        XCTAssertTrue(ShieldTemporaryAccessCoordinator.eligibleRuleIDs(
            rules: [inactive, active],
            at: start,
            activeAllowanceRuleIDs: [active.id],
            targetIsSelected: { selected.contains($0.id) }
        ).isEmpty)
    }

    func testShieldRequestExcludesRulesHeldByTimedLockdown() {
        var held = BlockingRule()
        held.lockdownPolicy.allowsTimeExtensions = true
        var free = BlockingRule()
        free.lockdownPolicy.allowsTimeExtensions = true
        let ids = ShieldTemporaryAccessCoordinator.eligibleRuleIDs(
            rules: [held, free], at: start, currentlyEnforcedRuleIDs: [held.id, free.id],
            lockdownRuleIDs: [held.id], targetIsSelected: { _ in true })
        XCTAssertEqual(ids, [free.id])
    }

    func testShieldEligibilityUsesActuallyEnforcingStoreProvenance() {
        var scheduled = BlockingRule()
        scheduled.lockdownPolicy.allowsTimeExtensions = true
        scheduled.windows = [TimeWindow(weekdays: [2], startMinutes: 0, endMinutes: 1_439)]

        var configuredUsageLimit = BlockingRule()
        configuredUsageLimit.lockdownPolicy.allowsTimeExtensions = true
        configuredUsageLimit.windows = []
        configuredUsageLimit.usageLimitEnabled = true

        let selected = Set([scheduled.id, configuredUsageLimit.id])
        let eligible = ShieldTemporaryAccessCoordinator.eligibleRuleIDs(
            rules: [scheduled, configuredUsageLimit],
            at: start,
            currentlyEnforcedRuleIDs: [scheduled.id],
            targetIsSelected: { selected.contains($0.id) }
        )

        XCTAssertEqual(eligible, [scheduled.id])
    }

    func testPendingShieldRequestExpiresAndDeduplicatesRules() throws {
        let suiteName = "LockdownTests.pending.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        let first = UUID()
        let second = UUID()

        let request = try XCTUnwrap(ShieldTemporaryAccessCoordinator.savePendingRequest(
            eligibleRuleIDs: [second, first, second],
            duration: .thirtyMinutes,
            now: now,
            defaults: defaults
        ))

        XCTAssertEqual(Set(request.eligibleRuleIDs), Set([first, second]))
        XCTAssertEqual(request.eligibleRuleIDs.count, 2)
        XCTAssertEqual(request.expiresAt, now.addingTimeInterval(10 * 60))
        XCTAssertEqual(
            ShieldTemporaryAccessCoordinator.loadPendingRequest(
                now: now.addingTimeInterval(599),
                defaults: defaults
            ),
            request
        )
        XCTAssertNil(ShieldTemporaryAccessCoordinator.loadPendingRequest(
            now: now.addingTimeInterval(600),
            defaults: defaults
        ))
    }

    func testClearingOldPendingRequestDoesNotDeleteNewerRequest() throws {
        let suiteName = "LockdownTests.pending-replacement.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = Date(timeIntervalSinceReferenceDate: 200_000)
        let ruleID = UUID()
        let first = try XCTUnwrap(ShieldTemporaryAccessCoordinator.savePendingRequest(
            eligibleRuleIDs: [ruleID],
            duration: .tenMinutes,
            now: now,
            defaults: defaults
        ))
        let second = try XCTUnwrap(ShieldTemporaryAccessCoordinator.savePendingRequest(
            eligibleRuleIDs: [ruleID],
            duration: .sixtyMinutes,
            now: now.addingTimeInterval(1),
            defaults: defaults
        ))

        ShieldTemporaryAccessCoordinator.clearPendingRequest(id: first.id, defaults: defaults)

        XCTAssertEqual(
            ShieldTemporaryAccessCoordinator.loadPendingRequest(
                now: now.addingTimeInterval(2),
                defaults: defaults
            ),
            second
        )
    }

    func testShieldCoordinatorLoadsRulesFromInjectedAppGroupDefaults() throws {
        let suiteName = "LockdownTests.rules.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var rule = BlockingRule()
        rule.name = "Loaded in shield"
        defaults.set(try JSONEncoder().encode([rule]), forKey: "blocking.rules.v1")

        XCTAssertEqual(ShieldTemporaryAccessCoordinator.loadRules(defaults: defaults), [rule])
    }

    func testAdditionalTimePassageDoublesForEachConsecutiveHour() {
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(base: 40, incrementsAlreadyGranted: 0), 40)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(base: 40, incrementsAlreadyGranted: 1), 80)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(base: 40, incrementsAlreadyGranted: 2), 160)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(base: 40, incrementsAlreadyGranted: 3), 320)
        XCTAssertEqual(CommitmentPassage.normalizedWords(in: CommitmentPassage.generate(wordCount: 40)).count, 40)
        XCTAssertEqual(CommitmentPassage.normalizedWords(in: CommitmentPassage.generate(wordCount: 80)).count, 80)
    }

    private var calendar: Calendar!
    private var start: Date!

    override func setUpWithError() throws {
        calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        // Monday 2026-07-13 09:00 UTC.
        start = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 13, hour: 9
        )))
    }

    private func configuration(
        enabled: Bool = true,
        delayDays: Int = 3,
        repeats: Bool = false
    ) -> LockdownConfiguration {
        var configuration = LockdownConfiguration()
        configuration.isEnabled = enabled
        configuration.unlockDelayDays = delayDays
        configuration.repeatConfirmations = repeats
        return configuration
    }

    func testDisabledLockdownIsAlwaysIdle() {
        let process = UnlockProcess(startedAt: start)
        let phase = Lockdown.phase(
            of: process,
            configuration: configuration(enabled: false),
            at: start.addingTimeInterval(3_600),
            calendar: calendar
        )
        XCTAssertEqual(phase, .idle)
    }

    func testWaitingDuringDelay() {
        let process = UnlockProcess(startedAt: start)
        let phase = Lockdown.phase(
            of: process,
            configuration: configuration(),
            at: start.addingTimeInterval(86_400),
            calendar: calendar
        )
        XCTAssertEqual(phase, .waiting(
            unlocksAt: start.addingTimeInterval(3 * Lockdown.day),
            nextConfirmationAt: nil
        ))
    }

    func testUnlocksAfterDelayAndWindowExpires() {
        let process = UnlockProcess(startedAt: start)
        let unlocksAt = start.addingTimeInterval(3 * Lockdown.day)

        let justUnlocked = Lockdown.phase(
            of: process, configuration: configuration(), at: unlocksAt, calendar: calendar
        )
        XCTAssertEqual(justUnlocked, .unlocked(editWindowEndsAt: unlocksAt.addingTimeInterval(24 * 3_600)))

        let expired = Lockdown.phase(
            of: process,
            configuration: configuration(),
            at: unlocksAt.addingTimeInterval(24 * 3_600 + 60),
            calendar: calendar
        )
        XCTAssertEqual(expired, .idle)
    }

    func testZeroDayDelayUnlocksImmediatelyAfterInitialPassage() {
        let process = UnlockProcess(startedAt: start)
        let zeroDelay = configuration(delayDays: 0)
        let phase = Lockdown.phase(
            of: process,
            configuration: zeroDelay,
            at: start,
            calendar: calendar
        )
        XCTAssertEqual(phase, .unlocked(
            editWindowEndsAt: start.addingTimeInterval(24 * 3_600)
        ))
    }

    func testRuleSeverityBuildsIndependentConfiguration() {
        var appDefault = configuration(delayDays: 9, repeats: true)
        appDefault.passageWordCount = 100

        var policy = RuleLockdownPolicy()
        policy.severity = .passageOnly
        XCTAssertEqual(policy.configuration(appDefault: appDefault).unlockDelayDays, 0)
        XCTAssertFalse(policy.configuration(appDefault: appDefault).repeatConfirmations)

        policy.severity = .delayed
        policy.unlockDelayDays = 0
        XCTAssertEqual(policy.configuration(appDefault: appDefault).unlockDelayDays, 0)

        policy.severity = .repeatedConfirmations
        policy.unlockDelayDays = 5
        let repeated = policy.configuration(appDefault: appDefault)
        XCTAssertEqual(repeated.unlockDelayDays, 5)
        XCTAssertTrue(repeated.repeatConfirmations)

        policy.severity = .appDefault
        XCTAssertEqual(policy.configuration(appDefault: appDefault), appDefault)
    }

    func testOldRuleWithoutPolicyMigratesToAppDefault() throws {
        var rule = BlockingRule()
        rule.lockdownPolicy.severity = .repeatedConfirmations
        let encoded = try JSONEncoder().encode(rule)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object.removeValue(forKey: "lockdownPolicy")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(BlockingRule.self, from: legacyData)
        XCTAssertEqual(decoded.lockdownPolicy.severity, .appDefault)
    }

    func testRepeatModeRequiresFirstConfirmationAfterTwentyFourHours() {
        let process = UnlockProcess(startedAt: start)
        let sameDay = Lockdown.phase(
            of: process,
            configuration: configuration(repeats: true),
            at: start.addingTimeInterval(6 * 3_600),
            calendar: calendar
        )
        XCTAssertEqual(sameDay, .waiting(
            unlocksAt: start.addingTimeInterval(3 * Lockdown.day),
            nextConfirmationAt: start.addingTimeInterval(Lockdown.day)
        ))

        let nextDay = Lockdown.phase(
            of: process,
            configuration: configuration(repeats: true),
            at: start.addingTimeInterval(Lockdown.day),
            calendar: calendar
        )
        XCTAssertEqual(nextDay, .confirmationDue(
            unlocksAt: start.addingTimeInterval(3 * Lockdown.day),
            deadline: start.addingTimeInterval(2 * Lockdown.day),
            checkpoint: 1,
            total: 3
        ))
    }

    func testRepeatModeCancelsWhenConfirmationMissed() {
        let process = UnlockProcess(startedAt: start)
        let phase = Lockdown.phase(
            of: process,
            configuration: configuration(repeats: true),
            at: start.addingTimeInterval(2 * Lockdown.day),
            calendar: calendar
        )
        XCTAssertEqual(phase, .cancelled)
    }

    func testRepeatModeCannotSkipEarlierCheckpointAtUnlockTime() {
        let process = UnlockProcess(startedAt: start)
        let phase = Lockdown.phase(
            of: process,
            configuration: configuration(repeats: true),
            at: start.addingTimeInterval(3 * Lockdown.day),
            calendar: calendar
        )
        XCTAssertEqual(phase, .cancelled)
    }

    func testRepeatModeUnlocksWhenConfirmedDaily() {
        var process = UnlockProcess(startedAt: start)
        process.confirmedAt.append(start.addingTimeInterval(Lockdown.day))
        process.confirmedAt.append(start.addingTimeInterval(2 * Lockdown.day))
        process.confirmedAt.append(start.addingTimeInterval(3 * Lockdown.day))
        let unlocksAt = start.addingTimeInterval(3 * Lockdown.day)

        let phase = Lockdown.phase(
            of: process,
            configuration: configuration(repeats: true),
            at: unlocksAt.addingTimeInterval(60),
            calendar: calendar
        )
        XCTAssertEqual(phase, .unlocked(editWindowEndsAt: unlocksAt.addingTimeInterval(24 * 3_600)))
    }

    func testFinalCheckpointMayBeCompletedDuringItsWindow() {
        var process = UnlockProcess(startedAt: start)
        process.confirmedAt.append(start.addingTimeInterval(Lockdown.day))
        process.confirmedAt.append(start.addingTimeInterval(2 * Lockdown.day))
        let finalConfirmation = start.addingTimeInterval(3 * Lockdown.day + 6 * 3_600)
        process.confirmedAt.append(finalConfirmation)

        let phase = Lockdown.phase(
            of: process,
            configuration: configuration(repeats: true),
            at: finalConfirmation,
            calendar: calendar
        )
        XCTAssertEqual(phase, .unlocked(
            editWindowEndsAt: finalConfirmation.addingTimeInterval(24 * 3_600)
        ))
    }

    func testLoosensComparison() {
        let base = configuration(delayDays: 3, repeats: true)
        XCTAssertFalse(configuration(delayDays: 5, repeats: true).loosens(comparedTo: base))
        XCTAssertTrue(configuration(delayDays: 2, repeats: true).loosens(comparedTo: base))
        XCTAssertTrue(configuration(enabled: false, delayDays: 3, repeats: true).loosens(comparedTo: base))
        XCTAssertTrue(configuration(delayDays: 3, repeats: false).loosens(comparedTo: base))

        var shorterWindow = base
        shorterWindow.confirmationWindowHours = 12
        XCTAssertFalse(shorterWindow.loosens(comparedTo: base))

        var longerWindow = base
        longerWindow.confirmationWindowHours = 48
        XCTAssertTrue(longerWindow.loosens(comparedTo: base))
    }

    func testOlderConfigurationDecodesWithSecureDefaults() throws {
        let data = try XCTUnwrap(
            #"{"isEnabled":true,"unlockDelayDays":7,"repeatConfirmations":true,"passageWordCount":80}"#
                .data(using: .utf8)
        )
        let decoded = try JSONDecoder().decode(LockdownConfiguration.self, from: data)
        XCTAssertEqual(decoded.confirmationWindowHours, 24)
        XCTAssertEqual(decoded.editWindowHours, 24)
    }

    func testPassageGenerationAndMatching() {
        let passage = CommitmentPassage.generate(wordCount: 40)
        XCTAssertGreaterThanOrEqual(passage.split(separator: " ").count, 30)
        XCTAssertTrue(CommitmentPassage.matches("  " + passage.uppercased() + "\n", passage: passage))
        XCTAssertFalse(CommitmentPassage.matches(String(passage.dropLast(10)), passage: passage))
    }

    func testPassageDiffHighlightsMatchesErrorsAndOmissions() {
        let tokens = PassageDiff.compare(
            typed: "Alpha wrong gamma",
            passage: "alpha beta gamma"
        )
        XCTAssertEqual(tokens.filter { $0.kind == .matched }.count, 2)
        XCTAssertEqual(tokens.filter { $0.kind == .incorrect }.map(\.text), ["wrong"])
        XCTAssertEqual(tokens.filter { $0.kind == .missing }.map(\.text), ["beta"])
    }

    func testPassageDiffHandlesMaximumBackoffWithoutQuadraticMemory() {
        let words = (0..<38_400).map { "word\($0)" }
        let typed = words.enumerated().filter { $0.offset != 100 }.map(\.element).joined(separator: " ")
        let tokens = PassageDiff.compare(typed: typed, passage: words.joined(separator: " "))
        XCTAssertEqual(tokens.filter { $0.kind == .matched }.count, 38_399)
        XCTAssertEqual(tokens.filter { $0.kind == .missing }.map(\.text), ["word100"])
    }

    func testPassageDiffUsesSameCaseAndWhitespaceRulesAsConfirmation() {
        let typed = "  ALPHA\n beta  "
        let passage = "alpha beta"
        XCTAssertTrue(CommitmentPassage.matches(typed, passage: passage))
        XCTAssertTrue(PassageDiff.compare(typed: typed, passage: passage).allSatisfy {
            $0.kind == .matched
        })
    }
}

extension LockdownTests {
    /// The session maximum is the floor the user was asking about: it used to
    /// bottom out at one hour, so a group could never permit a genuinely short
    /// bypass.
    func testSessionMaximumReachesOneMinute() {
        XCTAssertEqual(TimeAllowancePolicy.maximumMinutesRange.lowerBound, 1)
        XCTAssertEqual(TimeAllowancePolicy.maximumMinutesLadder.first, 1)
        XCTAssertEqual(TimeAllowancePolicy.maximumMinutesLadder.last, 480)
    }

    /// A one-minute maximum is useless unless a grant that small exists, so the
    /// shortest duration has to fit inside it.
    func testOneMinuteGrantFitsAOneMinuteMaximum() {
        XCTAssertTrue(TimeAllowancePolicy.canGrant(.oneMinute, afterMinutes: 0, maximumMinutes: 1))
        XCTAssertFalse(TimeAllowancePolicy.canGrant(.fiveMinutes, afterMinutes: 0, maximumMinutes: 1))
        XCTAssertFalse(TimeAllowancePolicy.canGrant(.oneMinute, afterMinutes: 1, maximumMinutes: 1))
    }

    func testShortDurationsAreOfferedAndReadNaturally() {
        XCTAssertEqual(TemporaryAccessDuration.oneMinute.minutes, 1)
        XCTAssertEqual(TemporaryAccessDuration.oneMinute.title, "1 minute")
        XCTAssertEqual(TemporaryAccessDuration.fiveMinutes.title, "5 minutes")
        XCTAssertEqual(TemporaryAccessDuration.allCases.map(\.minutes), [1, 5, 10, 30, 60, 120, 240, 480])
        XCTAssertEqual(TemporaryAccessDuration.twoHours.title, "2 hours")
        XCTAssertEqual(TemporaryAccessDuration.eightHours.title, "8 hours")
        XCTAssertEqual(TemporaryAccessDuration.sixtyMinutes.title, "60 minutes")
    }

    /// Apple's shield has exactly three secondary submenu slots, so that path
    /// cannot grow with the duration list.
    func testShieldSubmenuStillHasExactlyThreeSlots() {
        XCTAssertEqual(TemporaryAccessDuration.shieldSubmenuOptions.count, 3)
        XCTAssertEqual(TemporaryAccessDuration.shieldSubmenuOptions.map(\.title), ["30 minutes", "60 minutes", "2 hours"])
    }

    func testOfferedDurationsFollowTheMaximumAndRemainingBudget() {
        XCTAssertEqual(TimeAllowancePolicy.offeredDurations(afterMinutes: 0, maximumMinutes: 480).map(\.minutes),
                       [1, 5, 10, 30, 60, 120, 240, 480])
        XCTAssertEqual(TimeAllowancePolicy.offeredDurations(afterMinutes: 0, maximumMinutes: 240).map(\.minutes),
                       [1, 5, 10, 30, 60, 120, 240])
        XCTAssertEqual(TimeAllowancePolicy.offeredDurations(afterMinutes: 0, maximumMinutes: 90).map(\.minutes),
                       [1, 5, 10, 30, 60])
        // Five hours already spent this session (here or on another device).
        XCTAssertEqual(TimeAllowancePolicy.offeredDurations(afterMinutes: 300, maximumMinutes: 480).map(\.minutes),
                       [1, 5, 10, 30, 60, 120])
        XCTAssertTrue(TimeAllowancePolicy.offeredDurations(afterMinutes: 480, maximumMinutes: 480).isEmpty)
    }

    func testLongRequestsNeedTwiceTheOneHourPassageUpToTheCap() {
        let oneHourAfterTwoGrants = TimeAllowancePolicy.passageWordCount(base: 40, incrementsAlreadyGranted: 2)
        XCTAssertEqual(oneHourAfterTwoGrants, 160)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: oneHourAfterTwoGrants, for: .sixtyMinutes), 160)
        for duration in [TemporaryAccessDuration.twoHours, .fourHours, .eightHours] {
            XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 40, for: duration), 80)
            XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: oneHourAfterTwoGrants, for: duration), 320)
        }
        // Backoff growth feeds the same one-hour figure.
        let backoff = TemporaryAllowanceBackoff.wordCount(base: 30,
            history: .init(startedAt: Date(), grants: 3), resetDays: 7, at: Date())
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: backoff, for: .fourHours), 240)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 25_000, for: .eightHours), TimeAllowancePolicy.maximumPassageWords)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 38_400, for: .twoHours), 38_400)
    }

    /// The ladder exists so eight hours stays a few presses away; every rung
    /// must be inside the permitted range and strictly increasing.
    func testLadderIsOrderedAndWithinRange() {
        let ladder = TimeAllowancePolicy.maximumMinutesLadder
        XCTAssertEqual(ladder, ladder.sorted())
        XCTAssertEqual(Set(ladder).count, ladder.count)
        XCTAssertTrue(ladder.allSatisfy { TimeAllowancePolicy.maximumMinutesRange.contains($0) })
    }

    func testLadderIndexSnapsDownToAReachableRung() {
        XCTAssertEqual(TimeAllowancePolicy.maximumMinutesLadder[TimeAllowancePolicy.ladderIndex(forMinutes: 1)], 1)
        XCTAssertEqual(TimeAllowancePolicy.maximumMinutesLadder[TimeAllowancePolicy.ladderIndex(forMinutes: 7)], 5)
        XCTAssertEqual(TimeAllowancePolicy.maximumMinutesLadder[TimeAllowancePolicy.ladderIndex(forMinutes: 480)], 480)
        // Out-of-range values clamp rather than trapping on an index.
        XCTAssertEqual(TimeAllowancePolicy.maximumMinutesLadder[TimeAllowancePolicy.ladderIndex(forMinutes: 0)], 1)
        XCTAssertEqual(TimeAllowancePolicy.maximumMinutesLadder[TimeAllowancePolicy.ladderIndex(forMinutes: 10_000)], 480)
    }

    func testMaximumIsDescribedInUnitsAPersonReads() {
        XCTAssertEqual(TimeAllowancePolicy.describeMaximum(minutes: 1), "1 minute")
        XCTAssertEqual(TimeAllowancePolicy.describeMaximum(minutes: 45), "45 minutes")
        XCTAssertEqual(TimeAllowancePolicy.describeMaximum(minutes: 60), "1 hour")
        XCTAssertEqual(TimeAllowancePolicy.describeMaximum(minutes: 90), "1 hour 30 min")
        XCTAssertEqual(TimeAllowancePolicy.describeMaximum(minutes: 480), "8 hours")
    }

    /// A policy written before minutes existed must keep working, and writing a
    /// sub-hour maximum must floor the legacy hour field rather than rounding it
    /// up to an hour nobody authorised.
    func testLegacyHourFieldRemainsTheFallbackAndFloorsOnWrite() {
        var policy = CloudRuleLockdownPreference()
        policy.allowsTimeExtensions = true
        policy.maximumTimeExtensionHours = 3
        XCTAssertNil(policy.maximumTemporaryAccessMinutes)
        XCTAssertEqual(policy.effectiveMaximumTemporaryAccessMinutes, 180)

        policy.setMaximumTemporaryAccess(minutes: 5)
        XCTAssertEqual(policy.effectiveMaximumTemporaryAccessMinutes, 5)
        XCTAssertEqual(policy.maximumTimeExtensionHours, 0, "A sub-hour maximum must not read as a whole hour elsewhere")

        policy.setMaximumTemporaryAccess(minutes: 90)
        XCTAssertEqual(policy.maximumTimeExtensionHours, 1)
    }

    func testMinutesSurviveACloudRoundTripAndClamp() throws {
        var policy = CloudRuleLockdownPreference()
        policy.setMaximumTemporaryAccess(minutes: 2)
        let decoded = try JSONDecoder().decode(
            CloudRuleLockdownPreference.self,
            from: try JSONEncoder().encode(policy)
        )
        XCTAssertEqual(decoded.effectiveMaximumTemporaryAccessMinutes, 2)

        var absurd = policy
        absurd.maximumTemporaryAccessMinutes = 100_000
        let clamped = try JSONDecoder().decode(
            CloudRuleLockdownPreference.self,
            from: try JSONEncoder().encode(absurd)
        )
        XCTAssertEqual(clamped.effectiveMaximumTemporaryAccessMinutes, 480)
    }

    /// Combining policies keeps the most restrictive maximum, which now has to
    /// compare minutes rather than whole hours.
    func testRestrictiveMaximumKeepsTheSmallestMinuteValue() {
        var lenient = CloudRuleLockdownPreference(severity: "passageOnly")
        lenient.allowsTimeExtensions = true
        lenient.setMaximumTemporaryAccess(minutes: 120)
        var strict = CloudRuleLockdownPreference(severity: "passageOnly")
        strict.allowsTimeExtensions = true
        strict.setMaximumTemporaryAccess(minutes: 5)

        let combined = CloudRuleLockdownPreference.restrictiveMaximum([lenient, strict])

        XCTAssertEqual(combined.effectiveMaximumTemporaryAccessMinutes, 5)
    }
}

extension LockdownTests {
    private func retreatConfiguration(
        delayDays: Int,
        ceiling: Date?,
        repeats: Bool = false
    ) -> LockdownConfiguration {
        var configuration = LockdownConfiguration()
        configuration.isEnabled = true
        configuration.unlockDelayDays = delayDays
        configuration.repeatConfirmations = repeats
        configuration.editWindowHours = 24
        configuration.unlockCeiling = ceiling
        return configuration
    }

    /// The case that prompted this: a three-day wait guarding a thirty-nine
    /// hour Retreat could never come due, so the request was unusable.
    func testUnlockCannotOpenAfterTheRetreatHasAlreadyEnded() {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let retreatEnds = started.addingTimeInterval(39 * 3_600)
        let process = UnlockProcess(startedAt: started)

        let phase = Lockdown.phase(
            of: process,
            configuration: retreatConfiguration(delayDays: 3, ceiling: retreatEnds),
            at: started.addingTimeInterval(60)
        )

        guard case let .waiting(unlocksAt, _) = phase else {
            return XCTFail("Expected the request to be waiting, got \(phase)")
        }
        XCTAssertEqual(unlocksAt, retreatEnds, "The wait must stop at the Retreat's own end")
    }

    func testCappedUnlockActuallyOpensAtTheCeiling() {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let retreatEnds = started.addingTimeInterval(39 * 3_600)
        let process = UnlockProcess(startedAt: started)

        let phase = Lockdown.phase(
            of: process,
            configuration: retreatConfiguration(delayDays: 3, ceiling: retreatEnds),
            at: retreatEnds.addingTimeInterval(1)
        )

        guard case .unlocked = phase else {
            return XCTFail("The edit window must open once the ceiling passes, got \(phase)")
        }
    }

    /// A ceiling must never *lengthen* a wait: it is a cap, not a schedule.
    func testACeilingLaterThanTheDelayChangesNothing() {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let process = UnlockProcess(startedAt: started)
        let generous = started.addingTimeInterval(30 * 86_400)

        let capped = Lockdown.phase(
            of: process, configuration: retreatConfiguration(delayDays: 3, ceiling: generous),
            at: started.addingTimeInterval(60)
        )
        let uncapped = Lockdown.phase(
            of: process, configuration: retreatConfiguration(delayDays: 3, ceiling: nil),
            at: started.addingTimeInterval(60)
        )

        XCTAssertEqual(capped, uncapped)
    }

    /// The app-wide lockdown sets no ceiling, so its behaviour is untouched.
    func testNoCeilingLeavesTheDelayExactlyAsBefore() {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let process = UnlockProcess(startedAt: started)

        let phase = Lockdown.phase(
            of: process, configuration: retreatConfiguration(delayDays: 3, ceiling: nil),
            at: started.addingTimeInterval(60)
        )

        guard case let .waiting(unlocksAt, _) = phase else {
            return XCTFail("Expected waiting, got \(phase)")
        }
        XCTAssertEqual(unlocksAt, started.addingTimeInterval(3 * 86_400))
    }

    /// With repeated confirmations, only the checkpoints that fit before the
    /// ceiling can be required, or the process could never finish either.
    func testCheckpointsAreReducedToThoseThatFitBeforeTheCeiling() {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let retreatEnds = started.addingTimeInterval(39 * 3_600)
        var process = UnlockProcess(startedAt: started)
        let configuration = retreatConfiguration(delayDays: 3, ceiling: retreatEnds, repeats: true)

        let due = Lockdown.phase(
            of: process, configuration: configuration,
            at: started.addingTimeInterval(86_400 + 60)
        )
        guard case let .confirmationDue(_, _, checkpoint, total) = due else {
            return XCTFail("Expected a checkpoint to be due, got \(due)")
        }
        XCTAssertEqual(checkpoint, 1)
        XCTAssertEqual(total, 1, "Only one 24-hour checkpoint fits before the Retreat ends")

        process.confirmedAt.append(started.addingTimeInterval(86_400 + 120))
        let after = Lockdown.phase(
            of: process, configuration: configuration,
            at: started.addingTimeInterval(86_400 + 180)
        )
        guard case .unlocked = after else {
            return XCTFail("Completing the only required checkpoint must unlock, got \(after)")
        }
    }

    /// Regression: an edit window that closed (or a missed checkpoint) while the
    /// app stayed open was read as idle but kept on disk, and the start guards
    /// required no saved process, so a newly typed passage started nothing.
    func testAClosedOrCancelledProcessDoesNotBlockANewUnlock() {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let process = UnlockProcess(startedAt: started)
        let plain = retreatConfiguration(delayDays: 1, ceiling: nil)

        // Waiting and open processes are live and must never be replaced.
        XCTAssertEqual(Lockdown.liveProcess(process, configuration: plain, at: started.addingTimeInterval(3_600)), process)
        XCTAssertEqual(Lockdown.liveProcess(process, configuration: plain, at: started.addingTimeInterval(30 * 3_600)), process)
        // One day of waiting plus a 24-hour window: closed after 48 hours.
        let closed = started.addingTimeInterval(49 * 3_600)
        XCTAssertEqual(Lockdown.phase(of: process, configuration: plain, at: closed), .idle)
        XCTAssertNil(Lockdown.liveProcess(process, configuration: plain, at: closed))

        // Checkpoints: due after a day, with a 24-hour window to type it.
        let checkpoints = retreatConfiguration(delayDays: 2, ceiling: nil, repeats: true)
        let due = started.addingTimeInterval(25 * 3_600)
        guard case .confirmationDue = Lockdown.phase(of: process, configuration: checkpoints, at: due) else {
            return XCTFail("Expected the first checkpoint to be due")
        }
        XCTAssertEqual(Lockdown.liveProcess(process, configuration: checkpoints, at: due), process)
        let missed = started.addingTimeInterval(49 * 3_600)
        XCTAssertEqual(Lockdown.phase(of: process, configuration: checkpoints, at: missed), .cancelled)
        XCTAssertNil(Lockdown.liveProcess(process, configuration: checkpoints, at: missed))

        // No process at all is, as before, nothing to keep.
        XCTAssertNil(Lockdown.liveProcess(nil, configuration: plain, at: started))
        XCTAssertTrue(UnlockPhase.idle.isIdleOrCancelled)
        XCTAssertTrue(UnlockPhase.cancelled.isIdleOrCancelled)
        XCTAssertFalse(UnlockPhase.unlocked(editWindowEndsAt: closed).isIdleOrCancelled)
        XCTAssertFalse(UnlockPhase.waiting(unlocksAt: closed, nextConfirmationAt: nil).isIdleOrCancelled)
    }

    /// A configuration written before the ceiling existed still decodes.
    func testConfigurationWithoutACeilingDecodes() throws {
        let legacy = Data(#"{"isEnabled":true,"unlockDelayDays":3,"repeatConfirmations":false,"passageWordCount":40,"confirmationWindowHours":24,"editWindowHours":24}"#.utf8)

        let decoded = try JSONDecoder().decode(LockdownConfiguration.self, from: legacy)

        XCTAssertNil(decoded.unlockCeiling)
        XCTAssertEqual(decoded.unlockDelayDays, 3)
    }

    // MARK: - Access delay

    func testRuleWaitDecodesAsZeroClampsAndIsPersisted() throws {
        let legacy = try JSONDecoder().decode(RuleLockdownPolicy.self, from: Data(#"{"allowsTimeExtensions":true}"#.utf8))
        XCTAssertEqual(legacy.effectiveTemporaryAccessWaitMinutes, 0)
        let huge = try JSONDecoder().decode(RuleLockdownPolicy.self, from: Data(#"{"temporaryAccessWaitMinutes":9999}"#.utf8))
        XCTAssertEqual(huge.effectiveTemporaryAccessWaitMinutes, 1_440)
        let negative = try JSONDecoder().decode(RuleLockdownPolicy.self, from: Data(#"{"temporaryAccessWaitMinutes":-5}"#.utf8))
        XCTAssertEqual(negative.effectiveTemporaryAccessWaitMinutes, 0)
        // A rule reloaded from disk (by the app or the monitor) keeps its wait
        // and its minute maximum; losing either would weaken it.
        let policy = RuleLockdownPolicy(allowsTimeExtensions: true, maximumTemporaryAccessMinutes: 45, temporaryAccessWaitMinutes: 20)
        let reloaded = try JSONDecoder().decode(RuleLockdownPolicy.self, from: JSONEncoder().encode(policy))
        XCTAssertEqual(reloaded.effectiveTemporaryAccessWaitMinutes, 20)
        XCTAssertEqual(reloaded.effectiveMaximumTemporaryAccessMinutes, 45)
    }

    func testFreshGrantIsPendingUntilItOpensThenOpenUntilItsEnd() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000.4)
        let timing = TimeAllowancePolicy.timing(existing: nil, duration: .thirtyMinutes, waitMinutes: 10, now: now)
        guard case let .scheduled(opensAt, expiresAt) = timing else { return XCTFail("Expected a schedule") }
        XCTAssertEqual(opensAt, Date(timeIntervalSince1970: 1_800_000_601), "now + wait, rounded up to a whole second")
        XCTAssertGreaterThanOrEqual(opensAt, now.addingTimeInterval(600), "Never early")
        XCTAssertEqual(expiresAt, opensAt.addingTimeInterval(1_800), "The wait does not shorten the access")
        let allowance = RuleTimeAllowance(ruleID: UUID(), expiresAt: expiresAt, totalMinutesGranted: 30,
                                          grantCount: 1, restoreUsageShield: false, opensAt: opensAt)
        XCTAssertTrue(allowance.isActive(at: now), "The record exists, so it is charged and can be cancelled")
        XCTAssertTrue(allowance.isPending(at: now))
        XCTAssertFalse(allowance.isOpen(at: now))
        XCTAssertFalse(allowance.isOpen(at: opensAt.addingTimeInterval(-0.001)))
        XCTAssertTrue(allowance.isOpen(at: opensAt))
        XCTAssertTrue(allowance.isOpen(at: expiresAt.addingTimeInterval(-1)))
        XCTAssertFalse(allowance.isOpen(at: expiresAt))
        // Screen Time's interval starts at the opening, so the monitor lifts the
        // shield then and not before.
        XCTAssertEqual(RuleScheduler.allowanceInterval(for: allowance, now: now),
                       DateInterval(start: opensAt, end: expiresAt))
        let decoded = try JSONDecoder().decode(RuleTimeAllowance.self, from: JSONEncoder().encode(allowance))
        XCTAssertEqual(decoded.opensAt, opensAt)
    }

    /// Eight hours after a full-day wait: one absolute, non-repeating Screen
    /// Time interval from the opening to eight hours later, crossing midnight.
    func testEightHourAllowanceAfterAWaitSchedulesOneIntervalFromItsOpening() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000.4)
        let timing = TimeAllowancePolicy.timing(existing: nil, duration: .eightHours, waitMinutes: 1_440, now: now)
        guard case let .scheduled(opensAt, expiresAt) = timing else { return XCTFail("Expected a schedule") }
        XCTAssertEqual(opensAt, Date(timeIntervalSince1970: 1_800_086_401))
        XCTAssertEqual(expiresAt.timeIntervalSince(opensAt), 8 * 3_600)
        let allowance = RuleTimeAllowance(ruleID: UUID(), expiresAt: expiresAt, totalMinutesGranted: 480,
                                          grantCount: 1, restoreUsageShield: false, opensAt: opensAt)
        let interval = RuleScheduler.allowanceInterval(for: allowance, now: now)
        XCTAssertEqual(interval, DateInterval(start: opensAt, end: expiresAt))
        XCTAssertEqual(interval.duration, 8 * 3_600)
        // Once open, the interval runs from now to the same end.
        let midway = opensAt.addingTimeInterval(3 * 3_600)
        XCTAssertEqual(RuleScheduler.allowanceInterval(for: allowance, now: midway), DateInterval(start: midway, end: expiresAt))
        // Whole-date components, so an interval crossing midnight keeps its day.
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let lateStart = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: zone, year: 2026, month: 12, day: 13, hour: 20)))
        let start = RuleScheduler.absoluteComponents(lateStart, timeZone: zone)
        let end = RuleScheduler.absoluteComponents(lateStart.addingTimeInterval(8 * 3_600), timeZone: zone)
        XCTAssertEqual([start.day, start.hour], [13, 20])
        XCTAssertEqual([end.day, end.hour], [14, 4])
    }

    func testRecordWithoutOpeningIsOpenSinceGrantAsBefore() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let legacy = try JSONDecoder().decode(RuleTimeAllowance.self, from: Data(
            #"{"ruleID":"11111111-2222-3333-4444-555555555555","expiresAt":\#(now.addingTimeInterval(600).timeIntervalSinceReferenceDate),"incrementsGranted":1}"#.utf8))
        XCTAssertNil(legacy.opensAt)
        XCTAssertTrue(legacy.isOpen(at: now))
        XCTAssertFalse(legacy.isPending(at: now))
        guard case let .scheduled(opensAt, expiresAt) = TimeAllowancePolicy.timing(
            existing: nil, duration: .tenMinutes, waitMinutes: 0, now: now) else { return XCTFail() }
        XCTAssertEqual(opensAt, now)
        XCTAssertEqual(expiresAt, now.addingTimeInterval(600))
    }

    func testStackedRequestNeverOpensEarlierAndCannotLeaveAGap() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let opens = now.addingTimeInterval(600)
        let pending = RuleTimeAllowance(ruleID: UUID(), expiresAt: opens.addingTimeInterval(1_800),
                                        totalMinutesGranted: 30, grantCount: 1, restoreUsageShield: false, opensAt: opens)
        // Two minutes later, another ten minutes: its own wait ends before the
        // scheduled access does, so it joins on the end and the opening stays.
        let later = now.addingTimeInterval(120)
        XCTAssertEqual(TimeAllowancePolicy.timing(existing: pending, duration: .tenMinutes, waitMinutes: 10, now: later),
                       .scheduled(opensAt: opens, expiresAt: pending.expiresAt.addingTimeInterval(600)))
        // A request whose wait would end after the scheduled access is refused:
        // one window cannot hold a gap, and running through it would shortcut the wait.
        let short = RuleTimeAllowance(ruleID: UUID(), expiresAt: opens.addingTimeInterval(60),
                                      totalMinutesGranted: 1, grantCount: 1, restoreUsageShield: false, opensAt: opens)
        XCTAssertEqual(TimeAllowancePolicy.timing(existing: short, duration: .tenMinutes, waitMinutes: 10, now: later),
                       .refused(existingEndsAt: short.expiresAt))
        // With no wait, stacking is today's extension.
        let open = RuleTimeAllowance(ruleID: UUID(), expiresAt: now.addingTimeInterval(300),
                                     totalMinutesGranted: 5, grantCount: 1, restoreUsageShield: false)
        XCTAssertEqual(TimeAllowancePolicy.timing(existing: open, duration: .tenMinutes, waitMinutes: 0, now: now),
                       .scheduled(opensAt: now, expiresAt: now.addingTimeInterval(900)))
        // An expired record is not joined: the new grant waits from now.
        XCTAssertEqual(TimeAllowancePolicy.timing(existing: open, duration: .tenMinutes, waitMinutes: 10, now: now.addingTimeInterval(400)),
                       .scheduled(opensAt: now.addingTimeInterval(1_000), expiresAt: now.addingTimeInterval(1_600)))
    }

    func testCloudBridgeCarriesTheWaitBothWays() {
        var rule = BlockingRule()
        rule.lockdownPolicy = RuleLockdownPolicy(allowsTimeExtensions: true, temporaryAccessWaitMinutes: 15)
        let cloud = CloudRuleBridge.cloudPreference(from: rule)
        XCTAssertEqual(cloud.lockdown.effectiveTemporaryAccessWaitMinutes, 15)
        XCTAssertEqual(CloudRuleBridge.applying(cloud, to: nil).lockdownPolicy.effectiveTemporaryAccessWaitMinutes, 15)
    }

    // Audit round 1, finding 2: an "App default" group synced through the
    // document reaches this iPhone as a native rule that inherits the app-wide
    // protection, instead of collapsing to an unlocked "none".
    func testAppDefaultGroupFromTheDocumentIsLockedByTheAppWideProtection() throws {
        var group = CloudBlockingGroup(name: "Inherits", isEnabled: true)
        group.targets = CloudBlockingTargets(domains: [CloudDomainPreference(domain: "news.example", category: "news", source: "user")])
        group.modificationPolicy = CloudRuleLockdownPreference(severity: "appDefault")
        let document = CloudPreferencesDocument(baseline: CloudBaseline(blockingGroups: [group]))
        var appLock = LockdownConfiguration()
        appLock.isEnabled = true
        appLock.unlockDelayDays = 3
        let cloud = try XCTUnwrap(document.compiledRulesResolvingAppDefaultLive(localAppDefault: AppModel.cloudPolicy(for: appLock)).first)
        let rule = CloudRuleBridge.applying(cloud, to: nil)
        XCTAssertEqual(rule.lockdownPolicy.severity, .appDefault)
        XCTAssertTrue(rule.lockdownPolicy.configuration(appDefault: appLock).isEnabled)
        XCTAssertEqual(rule.lockdownPolicy.configuration(appDefault: appLock).unlockDelayDays, 3)
        // With no app-wide protection the same group stays freely editable.
        XCTAssertFalse(rule.lockdownPolicy.configuration(appDefault: LockdownConfiguration()).isEnabled)
    }

    // Audit round 1, finding 5: clearing Screen Time restrictions is a
    // confirmation only while nothing holds.
    func testScreenTimeResetNeedsThePassageOrTheUnlockWhileAnythingHolds() {
        typealias Gate = ScreenTimeResetGate
        XCTAssertEqual(Gate.requirement(for: []), .confirmation)
        let passageLock = Gate.Hold(name: "News", passageWordCount: 60, hasWait: false, isUnlocked: false)
        let lockdown = Gate.Hold(name: "A lockdown", passageWordCount: 80, hasWait: false, isUnlocked: false)
        // The strictest passage of everything that holds.
        XCTAssertEqual(Gate.requirement(for: [passageLock, lockdown]), .passage(wordCount: 80))
        // A lock with a waiting period is never skipped by a bare passage.
        let waiting = Gate.Hold(name: "App-wide change protection", passageWordCount: 40, hasWait: true, isUnlocked: false)
        guard case .unlockFirst = Gate.requirement(for: [passageLock, waiting]) else {
            return XCTFail("A waiting lock must be unlocked first")
        }
        // Once that lock is in its unlocked phase it no longer holds.
        var unlocked = waiting; unlocked.isUnlocked = true
        XCTAssertEqual(Gate.requirement(for: [unlocked]), .confirmation)
        XCTAssertEqual(Gate.requirement(for: [unlocked, passageLock]), .passage(wordCount: 60))
        let event = Gate.bypassEvent(at: Date(timeIntervalSince1970: 1_000), whileLocked: true)
        XCTAssertTrue(event.isValid)
        XCTAssertEqual(event.source, .emergencyDisable)
    }
}

final class ShieldBlockerNamingTests: XCTestCase {
    private let work = UUID()
    private let social = UUID()
    private let news = UUID()
    private let games = UUID()

    func testStoreNamesParseToRuleAndReason() {
        let window = UUID(), session = UUID()
        XCTAssertEqual(ShieldBlockerNaming.parse(storeName: "ed.w.\(work.uuidString).\(window.uuidString)")?.ruleID, work)
        XCTAssertEqual(ShieldBlockerNaming.parse(storeName: "ed.w.\(work.uuidString).\(window.uuidString)")?.reason, .schedule)
        XCTAssertEqual(ShieldBlockerNaming.parse(storeName: "ed.u.\(social.uuidString)")?.reason, .usageLimit)
        XCTAssertEqual(ShieldBlockerNaming.parse(storeName: "ed.l.\(session.uuidString).\(news.uuidString)")?.ruleID, news)
        XCTAssertEqual(ShieldBlockerNaming.parse(storeName: "ed.l.\(session.uuidString).\(news.uuidString).current")?.reason, .lockdown)
        XCTAssertNil(ShieldBlockerNaming.parse(storeName: "ed.guard"))
        XCTAssertNil(ShieldBlockerNaming.parse(storeName: "ed.ub"))
        XCTAssertNil(ShieldBlockerNaming.parse(storeName: "ed.x.\(work.uuidString)"))
        XCTAssertNil(ShieldBlockerNaming.parse(storeName: "ed.w.not-a-uuid.x"))
    }

    func testCandidateStoresCoverWindowsUsageAndLockdowns() {
        var rule = BlockingRule()
        rule.id = work
        let session = UUID()
        let names = ShieldBlockerNaming.candidateStoreNames(rules: [rule], lockdowns: [(session, [social])])
        XCTAssertEqual(names.count, rule.windows.count + 1 + 2)
        XCTAssertTrue(names.contains("ed.u.\(work.uuidString)"))
        XCTAssertTrue(names.contains("ed.l.\(session.uuidString).\(social.uuidString).current"))
        XCTAssertTrue(names.allSatisfy { ShieldBlockerNaming.parse(storeName: $0) != nil })
    }

    func testOneGroupIsNamedPlainly() {
        let blockers = ShieldBlockerNaming.blockers(
            storeNames: ["ed.w.\(work.uuidString).\(UUID().uuidString)", "ed.w.\(work.uuidString).\(UUID().uuidString)"],
            ruleNames: [work: "Work focus"]
        )
        XCTAssertEqual(ShieldBlockerNaming.lead(blockers), "Blocked by Work focus")
    }

    func testUsageLimitIsDistinguishedAndOutranksSchedule() {
        let blockers = ShieldBlockerNaming.blockers(
            storeNames: ["ed.w.\(work.uuidString).\(UUID().uuidString)",
                         "ed.u.\(social.uuidString)", "ed.w.\(social.uuidString).\(UUID().uuidString)"],
            ruleNames: [work: "Work focus", social: "Social"]
        )
        XCTAssertEqual(ShieldBlockerNaming.lead(blockers), "Blocked by Social · daily limit reached and Work focus")
    }

    func testMoreThanTwoGroupsAreCapped() {
        let blockers = ShieldBlockerNaming.blockers(
            reasons: [work: .schedule, social: .schedule, news: .lockdown, games: .schedule],
            ruleNames: [work: "Work", social: "Social", news: "News", games: "Games"]
        )
        XCTAssertEqual(ShieldBlockerNaming.lead(blockers), "Blocked by Games, News · lockdown and 2 more")
    }

    func testNoBlockersGivesNoLeadAndUnknownNamesStayHonest() {
        XCTAssertNil(ShieldBlockerNaming.lead([]))
        let blockers = ShieldBlockerNaming.blockers(reasons: [work: .schedule], ruleNames: [:])
        XCTAssertEqual(ShieldBlockerNaming.lead(blockers), "Blocked by a Holdfast group")
        let long = ShieldBlockerNaming.blockers(reasons: [work: .schedule], ruleNames: [work: String(repeating: "x", count: 40)])
        XCTAssertLessThanOrEqual(ShieldBlockerNaming.lead(long)!.count, "Blocked by ".count + 28)
    }
}

/// The iPhone uses exactly the Mac's lockdown rules, 30 days included.
final class IOSLockdownRuleTests: XCTestCase {
    func testIPhoneOffersExactlyTheMacLengthsIncludingThirtyDays() {
        let ios = LockdownSessionRules.durationHours(for: .iOS)
        XCTAssertEqual(ios, LockdownSessionRules.durationHours(for: .macOS))
        XCTAssertTrue(ios.contains(720))
        XCTAssertEqual(LockdownSessionRules.snapshotOptions(for: .iOS)["hours"] as? [Int],
                       LockdownSessionRules.snapshotOptions(for: .macOS)["hours"] as? [Int])
        XCTAssertEqual(LockdownSessionRules.snapshotOptions(for: .iOS)["locks"] as? [String],
                       LockdownSessionRules.snapshotOptions(for: .macOS)["locks"] as? [String])
    }

    func testIPhoneHostAcceptsThirtyDaysAndRefusesUnofferedLocks() throws {
        XCTAssertEqual(try LockdownSessionRules.validate(hours: 720, lock: nil, platform: .iOS).get().duration, 30 * 86_400)
        guard case .failure(.lock) = LockdownSessionRules.validate(hours: 24,
            lock: ["kind": "none", "words": 80, "delayDays": 0], platform: .iOS) else {
            return XCTFail("An unlocked lockdown is never offered")
        }
        XCTAssertFalse(LockdownSessionRules.isOffered(CloudLockdownExitPolicy(severity: "none")))
    }
}

/// A lockdown longer than Screen Time's one-week schedule limit is enforced
/// on the iPhone by a chain of monitor segments. Pure date arithmetic only:
/// what Screen Time does with the schedules needs a real device.
final class LockdownMonitorChainTests: XCTestCase {
    private let day: TimeInterval = 86_400
    private let quarter: TimeInterval = 15 * 60
    /// On a 15-minute boundary, so the envelope equals the exact times.
    private let aligned = Date(timeIntervalSince1970: 1_800_000_000 - 1_800_000_000.truncatingRemainder(dividingBy: 900))

    private func session(start: Date, length: TimeInterval) -> TimedLockdownSession {
        TimedLockdownSession(rules: [], startedAt: start, endsAt: start.addingTimeInterval(length), earlyExitPassage: "p")
    }

    private func lengths(_ chain: LockdownMonitorChain) -> [TimeInterval] {
        chain.plannedSegments.map(\.duration)
    }

    func testSevenDaysOrLessKeepsItsSingleScheduleAsBefore() {
        for hours in [1, 4, 12, 24, 72, 168] {
            let s = session(start: aligned.addingTimeInterval(7 * 60), length: Double(hours) * 3_600)
            let chain = s.monitorChain
            XCTAssertFalse(chain.isChained, "\(hours) h")
            XCTAssertEqual(chain.plannedSegments, [s.monitoringInterval])
            XCTAssertEqual(chain.registrationSegment(at: s.startedAt), s.monitoringInterval)
            // The extension's reschedule is unchanged: wall now plus what
            // trusted time says is left, at least 15 minutes.
            let wall = s.startedAt.addingTimeInterval(3_600)
            XCTAssertEqual(chain.continuationSegment(wallNow: wall, trustedNow: wall.addingTimeInterval(-60)),
                           DateInterval(start: wall, duration: max(quarter, s.endsAt.timeIntervalSince(wall.addingTimeInterval(-60)))))
        }
    }

    func testEightThirteenAndThirtyDaysSplitIntoSixDaySegments() {
        XCTAssertEqual(lengths(session(start: aligned, length: 8 * day).monitorChain), [6 * day, 2 * day])
        XCTAssertEqual(lengths(session(start: aligned, length: 13 * day).monitorChain), [6 * day, 6 * day, day])
        XCTAssertEqual(lengths(session(start: aligned, length: 30 * day).monitorChain), Array(repeating: 6 * day, count: 5))
        for length in [8 * day, 13 * day, 30 * day] {
            let s = session(start: aligned, length: length)
            let segments = s.monitorChain.plannedSegments
            XCTAssertTrue(s.monitorChain.isChained)
            XCTAssertEqual(segments.first?.start, s.monitoringInterval.start)
            XCTAssertEqual(segments.last?.end, s.monitoringInterval.end, "The chain reaches the whole envelope")
            for (a, b) in zip(segments, segments.dropFirst()) { XCTAssertEqual(a.end, b.start, "No gap between links") }
            for segment in segments {
                XCTAssertLessThanOrEqual(segment.duration, LockdownMonitorChain.segmentLength)
                XCTAssertGreaterThanOrEqual(segment.duration, quarter)
                XCTAssertLessThan(segment.duration, 7 * day, "Every link is clear of Screen Time's limit")
            }
        }
    }

    func testRoundingWidensTheEnvelopeOutwardNeverInward() {
        // Starts 7 minutes past a boundary, ends 7 minutes past one too.
        let s = session(start: aligned.addingTimeInterval(7 * 60), length: 30 * day)
        let segments = s.monitorChain.plannedSegments
        XCTAssertEqual(segments.first?.start, aligned)
        XCTAssertEqual(segments.last?.end, aligned.addingTimeInterval(30 * day + quarter))
        XCTAssertGreaterThanOrEqual(segments.last!.end, s.endsAt)
        XCTAssertEqual(segments.count, 6, "Five whole links plus the rounded 15 minutes")
        XCTAssertEqual(segments.last?.duration, quarter)
    }

    func testEachSegmentEndRegistersTheNextOneUntilTheTrueEnd() {
        let s = session(start: aligned, length: 13 * day)
        let chain = s.monitorChain
        XCTAssertEqual(chain.registrationSegment(at: s.startedAt), chain.plannedSegments[0])
        var registered = chain.plannedSegments[0]
        var links = [registered]
        // The extension wakes at each segment's end, wall and trusted time agreeing.
        while let next = chain.continuationSegment(wallNow: registered.end, trustedNow: registered.end) {
            links.append(next)
            registered = next
            XCTAssertLessThan(links.count, 10)
        }
        XCTAssertEqual(links, chain.plannedSegments)
        XCTAssertGreaterThanOrEqual(registered.end, s.endsAt, "Shields lift only once the true end has passed")
        XCTAssertNil(chain.continuationSegment(wallNow: s.endsAt, trustedNow: s.endsAt))
    }

    func testALateOrEarlyCallbackContinuesFromWhereTrustedTimeIs() {
        let s = session(start: aligned, length: 30 * day)
        let chain = s.monitorChain
        // A callback days late (device off): starts now, at most six days.
        let late = aligned.addingTimeInterval(9 * day + 123)
        XCTAssertEqual(chain.continuationSegment(wallNow: late, trustedNow: late), DateInterval(start: late, duration: 6 * day))
        // A wall clock moved forward: trusted time still has 29 days left, so
        // the next link runs from the wall clock and the shields stay.
        let wall = aligned.addingTimeInterval(40 * day)
        let trusted = aligned.addingTimeInterval(day)
        XCTAssertEqual(chain.continuationSegment(wallNow: wall, trustedNow: trusted), DateInterval(start: wall, duration: 6 * day))
        // Near the end the last link covers what is left, never under 15 minutes.
        let nearEnd = s.endsAt.addingTimeInterval(-60)
        XCTAssertEqual(chain.continuationSegment(wallNow: nearEnd, trustedNow: nearEnd)?.duration, quarter)
    }

    func testTheAppReregistersAMissingSegmentFromNowAndNeverPastTheEnvelope() {
        let s = session(start: aligned, length: 30 * day)
        let chain = s.monitorChain
        let now = aligned.addingTimeInterval(20 * day + 3 * 3_600 + 7 * 60)
        let segment = chain.registrationSegment(at: now)
        XCTAssertEqual(segment?.start, aligned.addingTimeInterval(20 * day + 3 * 3_600))
        XCTAssertEqual(segment?.duration, 6 * day)
        let last = chain.registrationSegment(at: aligned.addingTimeInterval(28 * day))
        XCTAssertEqual(last?.end, s.monitoringInterval.end)
        XCTAssertNil(chain.registrationSegment(at: s.endsAt), "An ended session registers nothing")
    }

    func testAFailedRegistrationNeverReleasesAShieldedLockdown() {
        XCTAssertEqual(LockdownMonitorChain.onRegistrationFailure(shieldsApplied: true), .keepShields)
        XCTAssertEqual(LockdownMonitorChain.onRegistrationFailure(shieldsApplied: false), .applyNothing)
    }

    func testEarlyExitEndsTheChain() {
        // Ending early removes the saved session and stops its one monitor.
        // The extension continues only a session it still finds saved, so a
        // late callback for an ended one registers nothing.
        let ended = session(start: aligned, length: 30 * day)
        let other = session(start: aligned, length: 13 * day)
        let saved = [ended, other].filter { $0.id != ended.id }
        let wake = aligned.addingTimeInterval(6 * day)
        XCTAssertNil(saved.first { $0.id == ended.id }?.monitorChain.continuationSegment(wallNow: wake, trustedNow: wake))
        XCTAssertNotNil(saved.first { $0.id == other.id }?.monitorChain.continuationSegment(wallNow: wake, trustedNow: wake),
                        "Ending one lockdown never breaks another's chain")
        XCTAssertNotEqual(MonitorDescriptor.lockdown(sessionID: ended.id).activityName,
                          MonitorDescriptor.lockdown(sessionID: other.id).activityName)
    }

    func testSessionsSavedByOlderBuildsDecodeAndKeepTheirStrength() throws {
        let start = aligned
        let json = """
        {"id":"\(UUID().uuidString)","rules":[],"startedAt":\(start.timeIntervalSinceReferenceDate),
         "endsAt":\(start.addingTimeInterval(7 * day).timeIntervalSinceReferenceDate),"earlyExitPassage":"old"}
        """
        let old = try JSONDecoder().decode(TimedLockdownSession.self, from: Data(json.utf8))
        XCTAssertNil(old.sharedExitPolicy)
        XCTAssertFalse(old.monitorChain.isChained)
        XCTAssertEqual(old.monitorChain.registrationSegment(at: start), old.monitoringInterval)
        // A 30-day session synced from a Mac decodes and chains here.
        var synced = old
        synced.endsAt = start.addingTimeInterval(30 * day)
        let roundTrip = try JSONDecoder().decode(TimedLockdownSession.self, from: JSONEncoder().encode(synced))
        XCTAssertEqual(roundTrip, synced)
        XCTAssertTrue(roundTrip.monitorChain.isChained)
    }
}
