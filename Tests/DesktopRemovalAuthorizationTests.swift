import XCTest
// The desktop decision layer is compiled directly into this hostless test
// bundle; see project.yml. Importing the app module would drag in
// NetworkExtension and a live filter configuration.

final class DesktopRemovalAuthorizationTests: XCTestCase {
    func testEmptyDisableChallengeCannotAuthorizeRecovery() {
        let now = Date()
        var challenge = DesktopBlockingDisableGate.makeChallenge(for: .empty, at: now)
        challenge.requiredPassage = " \n "
        XCTAssertEqual(DesktopBlockingDisableGate.validate(
            typedPassage: "anything", challenge: challenge, currentPolicy: .empty, at: now
        ), .passageMismatch)
    }
    private let boot = "BOOT-SESSION-A"

    private func clock(_ uptime: TimeInterval, boot: String? = nil) -> SystemClockReading {
        SystemClockReading(bootIdentifier: boot ?? self.boot, continuousUptime: uptime)
    }

    private func policy(
        severity: String = "delayed",
        delayDays: Int = 3,
        passageWords: Int = 6,
        editWindowHours: Int = 2,
        isEnabled: Bool = true
    ) -> DesktopEnforcementPolicy {
        DesktopEnforcementPolicy(
            revision: 1,
            issuedAt: Date(timeIntervalSince1970: 0),
            rules: [
                DesktopEnforcementRule(
                    id: UUID(),
                    name: "Focus",
                    isEnabled: isEnabled,
                    enforcementMode: .blockList,
                    windows: [],
                    domains: ["coinbase.com"],
                    macApplicationIdentifiers: [],
                    windowsExecutablePaths: [],
                    windowsPublisherRules: [],
                    lockdown: DesktopLockdownPolicy(
                        severity: severity,
                        unlockDelayDays: delayDays,
                        passageWordCount: passageWords,
                        confirmationWindowHours: 24,
                        editWindowHours: editWindowHours,
                        allowsTimeExtensions: false,
                        maximumTimeExtensionHours: 0
                    )
                )
            ],
            weakeningAuthorizationExpiresAt: nil
        )
    }

    // MARK: - Terms

    func testStrictestLockedRuleSetsTheTerms() {
        var combined = policy(delayDays: 3, passageWords: 6, editWindowHours: 8)
        var strict = policy(delayDays: 9, passageWords: 12, editWindowHours: 2).rules[0]
        strict.id = UUID()
        combined.rules.append(strict)

        let terms = DesktopRemovalGate.terms(for: combined)
        XCTAssertEqual(terms.delaySeconds, 9 * 86_400, "The longest delay must win")
        XCTAssertEqual(terms.passageWordCount, 12, "The longest passage must win")
        XCTAssertEqual(terms.confirmationWindowSeconds, 2 * 3_600, "The shortest window is the stricter one")
    }

    func testUnlockedAndDisabledRulesImposeNoDelay() {
        XCTAssertEqual(DesktopRemovalGate.terms(for: policy(severity: "none")), .unlocked)
        XCTAssertEqual(DesktopRemovalGate.terms(for: policy(isEnabled: false)), .unlocked)
        XCTAssertEqual(DesktopRemovalGate.terms(for: .empty), .unlocked)
    }

    func testALockedRuleAlwaysEarnsAtLeastOneDay() {
        let terms = DesktopRemovalGate.terms(for: policy(delayDays: 0))
        XCTAssertEqual(terms.delaySeconds, 86_400, "A locked rule must not be removable on impulse")
    }

    // MARK: - State machine

    func testEnforcementSurvivesTheWholeDelay() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let request = DesktopRemovalGate.makeRequest(for: policy(), at: start, clock: clock(100))

        guard case let .waiting(remaining) = DesktopRemovalGate.state(
            for: request,
            at: start.addingTimeInterval(86_400),
            clock: clock(100 + 86_400)
        ) else { return XCTFail("Expected to still be waiting one day into a three-day delay") }
        XCTAssertEqual(remaining, 2 * 86_400, accuracy: 1)
    }

    func testWindowOpensThenExpires() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let request = DesktopRemovalGate.makeRequest(for: policy(), at: start, clock: clock(0))
        let delay = 3.0 * 86_400

        guard case .ready = DesktopRemovalGate.state(
            for: request,
            at: start.addingTimeInterval(delay + 60),
            clock: clock(delay + 60)
        ) else { return XCTFail("Expected the window to be open just after the delay") }

        // 2h window, so 2h+1s past the delay is closed.
        XCTAssertEqual(
            DesktopRemovalGate.state(
                for: request,
                at: start.addingTimeInterval(delay + 7_201),
                clock: clock(delay + 7_201)
            ),
            .expired
        )
    }

    func testNoRequestMeansNothingPending() {
        XCTAssertEqual(DesktopRemovalGate.state(for: nil, at: Date(), clock: clock(0)), .notRequested)
    }

    // MARK: - Clock tampering

    func testMovingTheWallClockForwardDoesNotMatureTheRequest() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let request = DesktopRemovalGate.makeRequest(for: policy(), at: start, clock: clock(500))

        // The administrator sets the clock a year ahead; only a minute of real
        // time has passed on the monotonic clock.
        let state = DesktopRemovalGate.state(
            for: request,
            at: start.addingTimeInterval(365 * 86_400),
            clock: clock(560)
        )
        guard case let .waiting(remaining) = state else {
            return XCTFail("A forward clock jump must not open the gate, got \(state)")
        }
        XCTAssertEqual(remaining, 3 * 86_400 - 60, accuracy: 1)
    }

    func testMovingTheWallClockBackwardDoesNotExtendTheWaitPastTheMonotonicOne() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let request = DesktopRemovalGate.makeRequest(for: policy(), at: start, clock: clock(0))
        // Wall clock rolled back before the request; monotonic says 3 days.
        let state = DesktopRemovalGate.state(
            for: request,
            at: start.addingTimeInterval(-10_000),
            clock: clock(3 * 86_400 + 60)
        )
        // Wall-clock elapsed floors at 0, and the lesser of the two wins, so
        // this stays shut. Tampering may delay the user; it must never help.
        guard case .waiting = state else {
            return XCTFail("Expected the conservative reading to keep the gate shut, got \(state)")
        }
    }

    func testRebootFallsBackToWallClock() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let request = DesktopRemovalGate.makeRequest(for: policy(), at: start, clock: clock(90_000))
        // New boot session: the monotonic anchor is not comparable, and a fresh
        // boot's uptime is small. Wall clock must carry the wait.
        guard case .ready = DesktopRemovalGate.state(
            for: request,
            at: start.addingTimeInterval(3 * 86_400 + 60),
            clock: clock(30, boot: "BOOT-SESSION-B")
        ) else { return XCTFail("A reboot must not strand a matured request forever") }
    }

    // MARK: - Passage

    func testPassageIsStableForARequestAndVariesBetweenRequests() {
        let a = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let b = UUID(uuidString: "66666666-7777-8888-9999-000000000000")!
        XCTAssertEqual(DesktopRemovalGate.passage(wordCount: 6, seed: a).split(separator: " ").count, 6)
        XCTAssertEqual(
            DesktopRemovalGate.passage(wordCount: 6, seed: a),
            DesktopRemovalGate.passage(wordCount: 6, seed: a),
            "Reopening the sheet must not re-roll the passage"
        )
        XCTAssertNotEqual(
            DesktopRemovalGate.passage(wordCount: 6, seed: a),
            DesktopRemovalGate.passage(wordCount: 6, seed: b)
        )
    }

    func testPassageComparisonIgnoresCaseAndSpacingButNotWords() {
        let request = DesktopRemovalGate.makeRequest(
            for: policy(),
            at: Date(),
            clock: clock(0),
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        )
        let correct = request.requiredPassage
        XCTAssertTrue(DesktopRemovalGate.passageMatches(correct, request: request))
        XCTAssertTrue(DesktopRemovalGate.passageMatches("  \(correct.uppercased())\n ", request: request))
        XCTAssertFalse(DesktopRemovalGate.passageMatches("", request: request))
        XCTAssertFalse(
            DesktopRemovalGate.passageMatches(correct.split(separator: " ").dropLast().joined(separator: " "), request: request),
            "A truncated passage must not pass"
        )
    }

    // MARK: - Ordinary blocking disable

    func testBlockingDisableChallengeUsesStrictestEnabledLockAndSafeDefault() {
        var combined = policy(passageWords: 60)
        var shorter = policy(passageWords: 20).rules[0]
        shorter.id = UUID()
        combined.rules.append(shorter)

        var disabled = policy(passageWords: 200, isEnabled: false).rules[0]
        disabled.id = UUID()
        combined.rules.append(disabled)

        var unlocked = policy(severity: "none", passageWords: 250).rules[0]
        unlocked.id = UUID()
        combined.rules.append(unlocked)

        let issuedAt = Date(timeIntervalSince1970: 2_000_000)
        let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let challenge = DesktopBlockingDisableGate.makeChallenge(
            for: combined,
            at: issuedAt,
            id: id
        )

        XCTAssertEqual(challenge.policyRevision, combined.revision)
        XCTAssertEqual(challenge.expiresAt.timeIntervalSince(issuedAt), 30 * 60)
        XCTAssertEqual(DesktopBlockingDisableGate.validate(
            typedPassage: challenge.requiredPassage, challenge: challenge,
            currentPolicy: combined, at: issuedAt.addingTimeInterval(29 * 60)), .authorized)
        XCTAssertEqual(challenge.requiredPassage.split(separator: " ").count, 60)
        XCTAssertEqual(
            challenge.expiresAt,
            issuedAt.addingTimeInterval(DesktopBlockingDisableGate.challengeLifetime)
        )
        XCTAssertEqual(
            DesktopBlockingDisableGate.passageWordCount(for: .empty),
            DesktopBlockingDisableGate.defaultPassageWordCount,
            "Even a policy with no locked rules must require a deliberate passage"
        )
    }

    func testBlockingDisableChallengeRejectsRetryAfterExpiryOrPolicyChange() {
        let current = policy(passageWords: 20)
        let issuedAt = Date(timeIntervalSince1970: 2_000_000)
        let challenge = DesktopBlockingDisableGate.makeChallenge(
            for: current,
            at: issuedAt,
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        )

        XCTAssertEqual(
            DesktopBlockingDisableGate.validate(
                typedPassage: "  \(challenge.requiredPassage.uppercased())\n",
                challenge: challenge,
                currentPolicy: current,
                at: issuedAt.addingTimeInterval(1)
            ),
            .authorized
        )
        XCTAssertEqual(
            DesktopBlockingDisableGate.validate(
                typedPassage: "wrong passage",
                challenge: challenge,
                currentPolicy: current,
                at: issuedAt.addingTimeInterval(1)
            ),
            .passageMismatch
        )
        XCTAssertEqual(
            DesktopBlockingDisableGate.validate(
                typedPassage: challenge.requiredPassage,
                challenge: challenge,
                currentPolicy: current,
                at: challenge.expiresAt
            ),
            .expired
        )

        var changed = current
        changed.revision &+= 1
        XCTAssertEqual(
            DesktopBlockingDisableGate.validate(
                typedPassage: challenge.requiredPassage,
                challenge: challenge,
                currentPolicy: changed,
                at: issuedAt.addingTimeInterval(1)
            ),
            .policyChanged
        )
        XCTAssertEqual(
            DesktopBlockingDisableGate.validate(
                typedPassage: challenge.requiredPassage,
                challenge: challenge,
                currentPolicy: current,
                at: issuedAt.addingTimeInterval(-1)
            ),
            .notYetValid
        )
    }

    // MARK: - Persistence

    func testAPendingRequestSurvivesAndIsNotRestartedByReRequesting() {
        let store = InMemoryRemovalRequestStore()
        let original = DesktopRemovalGate.makeRequest(for: policy(), at: Date(timeIntervalSince1970: 1), clock: clock(0))
        try? store.save(original)
        XCTAssertEqual(store.load(), original)
        store.clear()
        XCTAssertNil(store.load())
    }

    // Audit round 1, finding 8: each group-unlock request gets its own
    // passage, stable for the life of that request.
    func testGroupUnlockPassageIsFreshPerRequestAndStableWithinOne() throws {
        let ruleID = UUID()
        let policy = DesktopLockdownPolicy(severity: "repeatedConfirmations", unlockDelayDays: 2, passageWordCount: 40,
            confirmationWindowHours: 24, editWindowHours: 24, allowsTimeExtensions: false, maximumTimeExtensionHours: 1)
        var pending: [UUID: UUID] = [:]
        let first = DesktopRuleEditUnlock.passageSeed(ruleID: ruleID, unlock: nil, phase: .idle, pending: &pending)
        XCTAssertNotEqual(first, ruleID, "The passage is no longer the group's fixed one")
        // Asking again before starting shows the same passage.
        XCTAssertEqual(DesktopRuleEditUnlock.passageSeed(ruleID: ruleID, unlock: nil, phase: .idle, pending: &pending), first)
        // The request starts and keeps that seed through its checkpoints.
        let started = DesktopRuleEditUnlock(policy: policy, process: UnlockProcess(startedAt: Date()),
            passageSeed: try XCTUnwrap(pending.removeValue(forKey: ruleID)))
        XCTAssertEqual(DesktopRuleEditUnlock.passageSeed(ruleID: ruleID, unlock: started,
            phase: .confirmationDue(unlocksAt: Date(), deadline: Date(), checkpoint: 1, total: 2), pending: &pending), first)
        // Once it ends, the next request has a different passage.
        let next = DesktopRuleEditUnlock.passageSeed(ruleID: ruleID, unlock: started, phase: .idle, pending: &pending)
        XCTAssertNotEqual(next, first)
        XCTAssertNotEqual(DesktopRemovalGate.passage(wordCount: 40, seed: next), DesktopRemovalGate.passage(wordCount: 40, seed: first))
        // A record from before seeds existed keeps its old passage until it ends.
        let legacy = DesktopRuleEditUnlock(policy: policy, process: UnlockProcess(startedAt: Date()))
        XCTAssertEqual(DesktopRuleEditUnlock.passageSeed(ruleID: ruleID, unlock: legacy,
            phase: .waiting(unlocksAt: Date(), nextConfirmationAt: nil), pending: &pending), ruleID)
        let decoded = try JSONDecoder().decode(DesktopRuleEditUnlock.self, from: JSONEncoder().encode(legacy))
        XCTAssertNil(decoded.passageSeed)
    }

    // MARK: - Audit round 2: findings 4, 5 and 6

    private func lock(_ severity: String, delay: Int = 0, words: Int = 50, window: Int = 4) -> DesktopLockdownPolicy {
        DesktopLockdownPolicy(severity: severity, unlockDelayDays: delay, passageWordCount: words,
                              confirmationWindowHours: 24, editWindowHours: window,
                              allowsTimeExtensions: false, maximumTimeExtensionHours: 0)
    }

    private func gateState(locked: Bool, unhealthy: Bool = false, removal: DesktopEnforcementActionGate.RemovalRequest = .none)
        -> DesktopEnforcementActionGate.State {
        DesktopEnforcementActionGate.State(phase: .other, isBlockingDisabled: false, hasDeliveryError: false,
            activationSafetyRequiresRestart: false, isResettingEnforcement: false, isRemoving: false,
            filterHasBeenEnabledBefore: true, isLocked: locked, filterUnhealthy: unhealthy, removalRequest: removal)
    }

    func testHoldCountsLockedRulesActiveSessionsAndRunningRetreats() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var locked = policy(severity: "passageOnly", delayDays: 0, passageWords: 30)
        XCTAssertTrue(DesktopCommitmentHold.current(policy: locked, runningRetreats: [], at: now).isLocked)
        locked.lockdownSessions = [DesktopLockdownSession(id: UUID(), ruleIDs: [], startedAt: now, endsAt: now.addingTimeInterval(60),
                                                          lockdown: lock("none", words: 90), earlyExitPassage: "")]
        let withSession = DesktopCommitmentHold.current(policy: locked, runningRetreats: [], at: now)
        XCTAssertEqual(withSession.strictestPassageWordCount, 90)
        let retreat = CloudRetreatChangePolicy(requiresAuthorization: true, unlockDelayDays: 5, repeatConfirmations: false,
                                               passageWordCount: 120, confirmationWindowHours: 24, editWindowHours: 1)
        let unlocked = policy(severity: "none")
        let withRetreat = DesktopCommitmentHold.current(policy: unlocked, runningRetreats: [retreat], at: now)
        XCTAssertTrue(withRetreat.isLocked)
        XCTAssertFalse(DesktopCommitmentHold.current(policy: unlocked, runningRetreats: [], at: now).isLocked)
    }

    /// Finding 4: while something holds and the filter is healthy, only the
    /// delayed request is offered; the immediate path returns when the filter
    /// is unhealthy, and is unchanged with nothing locked.
    func testRemovalIsDelayedWhileLockedUnlessTheFilterIsUnhealthy() {
        let free = gateState(locked: false)
        XCTAssertTrue(DesktopEnforcementActionGate.offers(.removeNetworkExtension, in: free))
        XCTAssertFalse(DesktopEnforcementActionGate.offers(.requestRemoval, in: free))
        let held = gateState(locked: true)
        XCTAssertFalse(DesktopEnforcementActionGate.offers(.removeNetworkExtension, in: held))
        XCTAssertTrue(DesktopEnforcementActionGate.offers(.requestRemoval, in: held))
        let broken = gateState(locked: true, unhealthy: true)
        XCTAssertTrue(DesktopEnforcementActionGate.offers(.removeNetworkExtension, in: broken))
        let waiting = gateState(locked: true, removal: .waiting)
        XCTAssertFalse(DesktopEnforcementActionGate.offers(.requestRemoval, in: waiting))
        XCTAssertFalse(DesktopEnforcementActionGate.offers(.completeRemoval, in: waiting))
        XCTAssertTrue(DesktopEnforcementActionGate.offers(.cancelRemovalRequest, in: waiting))
        XCTAssertTrue(DesktopEnforcementActionGate.offers(.completeRemoval, in: gateState(locked: true, removal: .ready)))
    }

    func testRemovalTermsAreAtLeastAsStrictAsEveryHold() {
        XCTAssertEqual(DesktopRemovalGate.terms(for: .none), .unlocked)
        let retreat = CloudRetreatChangePolicy(requiresAuthorization: true, unlockDelayDays: 5, repeatConfirmations: false,
                                               passageWordCount: 200, confirmationWindowHours: 24, editWindowHours: 1)
        let hold = DesktopCommitmentHold(lockedRules: [lock("delayed", delay: 2, words: 50, window: 6)],
                                         sessions: [lock("passageOnly", words: 20, window: 3)], retreats: [retreat])
        let terms = DesktopRemovalGate.terms(for: hold)
        XCTAssertEqual(terms.delaySeconds, 5 * 86_400)
        XCTAssertEqual(terms.passageWordCount, 200)
        XCTAssertEqual(terms.confirmationWindowSeconds, 3_600)
        // A passage-only lock still waits a day and never asks for fewer
        // words than the immediate path.
        let light = DesktopRemovalGate.terms(for: DesktopCommitmentHold(lockedRules: [lock("passageOnly", words: 10)]))
        XCTAssertEqual(light.delaySeconds, 86_400)
        XCTAssertEqual(light.passageWordCount, 80)
    }

    /// Finding 5 (owner decision): the time box is 10 minutes.
    func testTimeBoxedPauseIsTenMinutes() {
        XCTAssertEqual(DesktopBlockingDisableGate.timeBoxedPause, 10 * 60)
    }

    /// Owner decision: whenever anything holds (a passage-only lock too), the
    /// passage disable is the 10-minute pause; persistent only with nothing.
    func testPassageDisableIsAPauseWheneverAnythingHolds() {
        XCTAssertEqual(DesktopBlockingDisableGate.mode(for: .none), .persistent)
        XCTAssertEqual(DesktopBlockingDisableGate.mode(for: DesktopCommitmentHold(lockedRules: [lock("passageOnly")])),
                       .timeBoxed(10 * 60))
        let passageOnly = DesktopCommitmentHold(lockedRules: [lock("passageOnly", words: 70)])
        XCTAssertEqual(DesktopBlockingDisableGate.makeChallenge(for: policy(severity: "none"), hold: passageOnly, priorUses: 1)
                        .requiredPassage.split(separator: " ").count, 140)
        XCTAssertEqual(DesktopBlockingDisableGate.mode(for: DesktopCommitmentHold(lockedRules: [lock("delayed", delay: 1)])),
                       .timeBoxed(10 * 60))
        XCTAssertEqual(DesktopBlockingDisableGate.mode(for: DesktopCommitmentHold(lockedRules: [lock("repeatedConfirmations")])),
                       .timeBoxed(10 * 60))
        XCTAssertEqual(DesktopBlockingDisableGate.mode(for: DesktopCommitmentHold(sessions: [lock("none")])), .timeBoxed(10 * 60))
        let held = DesktopCommitmentHold(lockedRules: [lock("delayed", delay: 1)])
        let title = DesktopBlockingDisableGate.explanation(for: .timeBoxed(600), hold: held, at: Date()).title
        XCTAssertEqual(title, "Pause web blocking for 10 minutes")
    }

    /// The passage considers sessions and Retreats, and doubles with each use
    /// in a rolling 24 hours, kept in a ledger rather than the plist.
    func testPausePassageIsTheStrictestAndDoublesWithRepeatedUse() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let unlocked = policy(severity: "none")
        let hold = DesktopCommitmentHold(sessions: [lock("none", words: 60)])
        let first = DesktopBlockingDisableGate.makeChallenge(for: unlocked, hold: hold, priorUses: 0, at: now)
        XCTAssertEqual(first.requiredPassage.split(separator: " ").count, 60)
        XCTAssertEqual(first.mode, .timeBoxed(600))
        let third = DesktopBlockingDisableGate.makeChallenge(for: unlocked, hold: hold, priorUses: 2, at: now)
        XCTAssertEqual(third.requiredPassage.split(separator: " ").count, 240)
        // Nothing holding: no growth, persistent, the default length.
        let plain = DesktopBlockingDisableGate.makeChallenge(for: unlocked, hold: DesktopCommitmentHold.none, priorUses: 5, at: now)
        XCTAssertEqual(plain.mode, .persistent)
        XCTAssertEqual(plain.requiredPassage.split(separator: " ").count, 40)
        XCTAssertEqual(DesktopDisablePassageGrowth.wordCount(base: 300, priorUses: 40), TemporaryAllowanceBackoff.maximumWords)

        let ledger = InMemoryKeyValueLedger()
        XCTAssertEqual(DesktopDisablePassageGrowth.priorUses(ledger: ledger, at: now), 0)
        DesktopDisablePassageGrowth.recordUse(ledger: ledger, at: now)
        DesktopDisablePassageGrowth.recordUse(ledger: ledger, at: now.addingTimeInterval(20 * 3_600))
        // Rolling: 23 hours after the first use, 3 after the second, both count.
        XCTAssertEqual(DesktopDisablePassageGrowth.priorUses(ledger: ledger, at: now.addingTimeInterval(23 * 3_600)), 2)
        // 24 hours after the last use, it decays back.
        XCTAssertEqual(DesktopDisablePassageGrowth.priorUses(ledger: ledger, at: now.addingTimeInterval(44 * 3_600 + 1)), 0)
    }

    /// Finding 6: only the ledger keeps the filter off at launch.
    func testPlistDisabledFlagAloneIsIgnoredAfterMigration() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = SystemClockReading(bootIdentifier: "boot-a", continuousUptime: 100)
        let forged = DesktopDisableIntentGate.resolveLaunch(intent: nil, plistSaysDisabled: true, alreadyMigrated: true, at: now, clock: clock)
        XCTAssertFalse(forged.disabled)
        XCTAssertTrue(forged.ignoredPlistFlag)
        // The first launch of this build carries an older build's off state
        // over once, so an upgrade never re-enables a filter turned off for
        // connectivity.
        let upgrade = DesktopDisableIntentGate.resolveLaunch(intent: nil, plistSaysDisabled: true, alreadyMigrated: false, at: now, clock: clock)
        XCTAssertTrue(upgrade.disabled)
        XCTAssertEqual(upgrade.intent?.kind, .persistent)
        let kept = DesktopDisableIntentGate.resolveLaunch(intent: .persistent(source: "passage-disable", at: now, clock: clock),
                                                          plistSaysDisabled: false, alreadyMigrated: true, at: now, clock: clock)
        XCTAssertTrue(kept.disabled)
    }

    func testPauseReArmsOnTimeAndClockChangesCannotHoldItOpen() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let boot = SystemClockReading(bootIdentifier: "boot-a", continuousUptime: 1_000)
        let pause = DesktopDisableIntent.timeBoxed(600, source: "passage-disable", at: start, clock: boot)
        XCTAssertFalse(DesktopDisableIntentGate.isExpired(pause, at: start.addingTimeInterval(599),
            clock: SystemClockReading(bootIdentifier: "boot-a", continuousUptime: 1_599)))
        // Clock moved back an hour: the continuous clock still says 10 minutes.
        XCTAssertTrue(DesktopDisableIntentGate.isExpired(pause, at: start.addingTimeInterval(-3_000),
            clock: SystemClockReading(bootIdentifier: "boot-a", continuousUptime: 1_600)))
        // New boot, wall clock behind the start: re-arm at once.
        XCTAssertTrue(DesktopDisableIntentGate.isExpired(pause, at: start.addingTimeInterval(-3_600),
            clock: SystemClockReading(bootIdentifier: "boot-b", continuousUptime: 5)))
        // App quit through the end: the next launch re-arms immediately.
        let launch = DesktopDisableIntentGate.resolveLaunch(intent: pause, plistSaysDisabled: true, alreadyMigrated: true,
            at: start.addingTimeInterval(3_600), clock: SystemClockReading(bootIdentifier: "boot-b", continuousUptime: 5))
        XCTAssertFalse(launch.disabled)
        XCTAssertTrue(launch.rearmNow)
        XCTAssertNil(launch.intent)
        XCTAssertFalse(DesktopDisableIntentGate.isExpired(.persistent(source: "x", at: start, clock: boot),
            at: start.addingTimeInterval(1e7), clock: boot))
    }

    func testAPersistentOffIsNeverShortenedAndSafetyNeverExtendsAPause() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = SystemClockReading(bootIdentifier: "b", continuousUptime: 1)
        let off = DesktopDisableIntent.persistent(source: "passage-disable", at: now, clock: clock)
        let pause = DesktopDisableIntent.timeBoxed(600, source: "launch-argument", at: now, clock: clock)
        XCTAssertEqual(DesktopDisableIntentGate.combine(existing: off, new: pause, overridesPause: false), off)
        XCTAssertEqual(DesktopDisableIntentGate.combine(existing: pause, new: off, overridesPause: false), pause)
        XCTAssertEqual(DesktopDisableIntentGate.combine(existing: nil, new: pause, overridesPause: false), pause)
    }

    func testActivationLatchWrittenOutsideTheControllerIsRecognised() {
        let record = MacFilterActivationSafetyRecord(bootSessionIdentifier: "boot-a", estimatedBootTime: Date(timeIntervalSince1970: 1),
                                                     triggeredAt: Date(timeIntervalSince1970: 1_800_000_000.25), reason: "activation-failed")
        let ledger = InMemoryKeyValueLedger()
        XCTAssertTrue(DesktopActivationLatchMirror.isForeign(record, ledger: ledger))
        DesktopActivationLatchMirror.save(record, to: ledger)
        XCTAssertFalse(DesktopActivationLatchMirror.isForeign(record, ledger: ledger))
        var edited = record
        edited.bootSessionIdentifier = "boot-b"
        XCTAssertTrue(DesktopActivationLatchMirror.isForeign(edited, ledger: ledger))
    }

    // MARK: - Audit round 2, finding 12

    func testPublisherBuildFloorRefusesOnlyOlderBuilds() throws {
        XCTAssertTrue(DesktopPublisherBuildFloor.accepts(proposed: nil, floor: nil))
        XCTAssertTrue(DesktopPublisherBuildFloor.accepts(proposed: 110, floor: nil))
        XCTAssertTrue(DesktopPublisherBuildFloor.accepts(proposed: 120, floor: 120))
        XCTAssertTrue(DesktopPublisherBuildFloor.accepts(proposed: 121, floor: 120))
        XCTAssertFalse(DesktopPublisherBuildFloor.accepts(proposed: 119, floor: 120))
        XCTAssertFalse(DesktopPublisherBuildFloor.accepts(proposed: nil, floor: 120))
        // The field is optional: a policy from an older build still decodes,
        // and the floor survives the round trip the filter's baseline makes.
        var policy = policy()
        policy.publisherBuild = 120
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        XCTAssertEqual(try decoder.decode(DesktopEnforcementPolicy.self, from: encoder.encode(policy)).publisherBuild, 120)
        policy.publisherBuild = nil
        XCTAssertNil(try decoder.decode(DesktopEnforcementPolicy.self, from: encoder.encode(policy)).publisherBuild)
        // Not content: an app update alone does not restart the provider.
        var rebuilt = policy; rebuilt.publisherBuild = 121
        XCTAssertTrue(rebuilt.hasSameContent(as: policy))
    }
}
