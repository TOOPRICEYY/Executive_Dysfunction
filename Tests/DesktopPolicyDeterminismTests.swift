import XCTest

/// The Mac app publishes a new policy revision only when the content changes,
/// because each revision restarts the web filter and reads as "Filter is
/// behind" until it catches up. These pin down that the same state always
/// yields the same policy, and that the published file reads back as itself.
final class DesktopPolicyDeterminismTests: XCTestCase {
    /// A Thursday, 22:00:00.123456 UTC: sub-millisecond on purpose, like `Date()`.
    private let now = Date(timeIntervalSince1970: 1_797_372_000.123456)
    private let key = Data(repeating: 0x5A, count: 32)
    private let social = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let video = UUID(uuidString: "66666666-7777-8888-9999-AAAAAAAAAAAA")!
    private let retreat = UUID(uuidString: "BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF")!

    // MARK: - Fixtures

    private func cloudRule(_ id: UUID, _ name: String, domains: [String], pauses: Bool = false) -> CloudRulePreference {
        var rule = CloudRulePreference()
        rule.id = id
        rule.name = name
        rule.modifiedAt = now
        var window = CloudTimeWindow()
        window.weekdays = [1, 2, 3, 4, 5, 6, 7]
        window.startMinutes = 0
        window.endMinutes = 1_440
        rule.windows = [window]
        rule.domains = domains.map { CloudDomainPreference(domain: $0, category: "other", source: "user") }
        rule.macApplicationIdentifiers = ["com.example.one", "com.example.two", "com.example.three"]
        rule.lockdown.severity = "delayed"
        rule.lockdown.allowsTimeExtensions = pauses
        rule.lockdown.maximumTemporaryAccessMinutes = pauses ? 30 : nil
        return rule
    }

    private var rules: [CloudRulePreference] {
        [cloudRule(social, "Social", domains: ["facebook.com", "instagram.com", "reddit.com", "x.com", "tiktok.com"], pauses: true),
         cloudRule(video, "Youtube", domains: ["youtube.com", "youtu.be", "ytimg.com", "googlevideo.com"])]
    }

    /// One fixed state: an open pause, a running peek, a Retreat starting
    /// later and a lockdown, every date with sub-millisecond parts.
    private struct State {
        var ledger = InMemoryKeyValueLedger()
        var peek: LocalPass
        var session: DesktopLockdownSession
        var retreatEntry: CloudPreferencesDocument.ScheduledRetreatRule
    }

    private func makeState() -> State {
        let ledger = InMemoryKeyValueLedger()
        MacTemporaryPauseStore.save([
            social: RuleTimeAllowance(ruleID: social, expiresAt: now.addingTimeInterval(20 * 60 + 0.4567),
                                      totalMinutesGranted: 20, grantCount: 1, restoreUsageShield: false)
        ], defaults: ledger)
        let peek = LocalPass(kind: .peek, ruleIDs: [video], startedAt: now.addingTimeInterval(-30.25),
                             endsAt: now.addingTimeInterval(-30.25 + 25 * 60))
        let lockdown = DesktopLockdownPolicy(severity: "delayed", unlockDelayDays: 3, passageWordCount: 40,
                                             confirmationWindowHours: 24, editWindowHours: 24,
                                             allowsTimeExtensions: false, maximumTimeExtensionHours: 1)
        let session = DesktopLockdownSession(id: UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!,
                                             ruleIDs: [social, video, retreat], startedAt: now.addingTimeInterval(-600.789),
                                             endsAt: now.addingTimeInterval(7_200.321), lockdown: lockdown,
                                             earlyExitPassage: "words words words",
                                             ruleSnapshots: DesktopBlockProfile(cloudRules: rules).rules)
        let entry = CloudPreferencesDocument.ScheduledRetreatRule(
            rule: cloudRule(retreat, "Retreat copy", domains: ["news.example", "sports.example"]),
            start: now.addingTimeInterval(3_600.5), end: now.addingTimeInterval(7_200.5))
        return State(ledger: ledger, peek: peek, session: session, retreatEntry: entry)
    }

    /// What `MacAppModel.publishDesktopPolicy` composes, reading every store at `at`.
    private func compose(_ state: State, at date: Date, revision: UInt64 = 904) -> DesktopEnforcementPolicy {
        let inputs = DesktopPolicyComposer.Inputs(
            cloudRules: rules,
            temporaryPauses: MacTemporaryPauseStore.activeExpirations(at: date, defaults: state.ledger),
            temporaryPauseAuthorizationIDs: MacTemporaryPauseStore.activeAuthorizationIDs(at: date, defaults: state.ledger),
            pendingTemporaryPauses: MacTemporaryPauseStore.pendingIntervals(at: date, defaults: state.ledger),
            localPasses: [state.peek].filter { $0.isActive(at: date) },
            scheduledRetreats: [state.retreatEntry],
            baselineIDs: [social, video]
        )
        let profile = DesktopPolicyComposer.blockProfile(inputs, now: date)
        let cancellation = DesktopPolicyComposer.cancellation(previous: nil, cancelledLockdownEnds: [:], now: date)
        return DesktopPolicyComposer.policy(profile: profile, revision: revision, issuedAt: date,
                                            weakeningAuthorizationExpiresAt: nil,
                                            lockdownSessions: [state.session], cancellation: cancellation)
    }

    /// The encoder `DesktopPolicyFileStore.publish` writes the envelope with.
    private func fileBytes(_ envelope: AuthenticatedDesktopPolicy) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    /// What `DesktopPolicyFileStore.loadVerified` does with those bytes.
    private func loadVerified(_ data: Data) throws -> DesktopEnforcementPolicy {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try DesktopPolicyAuthenticator.authenticate(
            decoder.decode(AuthenticatedDesktopPolicy.self, from: data), key: key)
    }

    private func publishedFile(_ policy: DesktopEnforcementPolicy) throws -> Data {
        try fileBytes(AuthenticatedDesktopPolicy(
            policy: policy, authenticationCode: DesktopPolicyAuthenticator.authenticationCode(for: policy, key: key)))
    }

    /// Bytes of the content only: revision and issue time pinned.
    private func contentBytes(_ policy: DesktopEnforcementPolicy) throws -> Data {
        var value = policy
        value.revision = 1
        value.issuedAt = Date(timeIntervalSince1970: 0)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    // MARK: - Encoding

    /// Every decode builds new sets, whose order differs from the original's.
    /// The HMAC is over a re-encoding, so the bytes must not depend on it.
    func testPolicyBytesSurviveDecodeRoundTripsUnchanged() throws {
        let policy = compose(makeState(), at: now)
        let first = try contentBytes(policy)
        var current = policy
        for _ in 0..<25 {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            current = try decoder.decode(DesktopEnforcementPolicy.self, from: contentBytes(current))
            XCTAssertEqual(try contentBytes(current), first)
        }
    }

    /// The launch path: before sorted encoding, `loadVerified` failed at
    /// random for any rule with two or more domains, the app lost its
    /// baseline and republished an unchanged policy on every launch.
    func testPublishedFileVerifiesWhenReadBack() throws {
        let policy = compose(makeState(), at: now)
        for _ in 0..<25 {
            XCTAssertNoThrow(try loadVerified(publishedFile(policy)))
        }
    }

    /// Sorted arrays, same keys: an older build decodes the new bytes.
    func testSortedEncodingKeepsTheSynthesizedShape() throws {
        var rule = DesktopBlockProfile(cloudRules: rules).rules[0]
        rule.pausedUntil = now; rule.pauseSessionStartedAt = now; rule.pauseAuthorizationID = "a"
        rule.activeFrom = now; rule.activeUntil = now; rule.pendingPauseOpensAt = now; rule.pendingPauseUntil = now
        rule.hallPassStartedAt = now; rule.hallPassUntil = now; rule.peekStartedAt = now; rule.peekUntil = now
        rule.browserPausesVoidBefore = now
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(rule)) as? [String: Any])
        let properties = Set(Mirror(reflecting: rule).children.compactMap(\.label))
        XCTAssertEqual(Set(object.keys), properties, "Every stored property is encoded, under its own name")
        XCTAssertEqual(object["domains"] as? [String], rule.domains.sorted())
        let windows = try XCTUnwrap(object["windows"] as? [[String: Any]])
        XCTAssertEqual(windows.first?["weekdays"] as? [Int], [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(try JSONDecoder().decode(DesktopEnforcementRule.self, from: encoder.encode(rule)), rule)
    }

    // MARK: - Same state, later clock

    /// Minutes apart, no pause, peek, Retreat or lockdown boundary crossed:
    /// identical bytes, so no new revision.
    func testSameStateComposesIdenticalPolicyMinutesApart() throws {
        let state = makeState()
        let first = compose(state, at: now)
        for minutes in [1.0, 3.0, 7.5] {
            let later = compose(state, at: now.addingTimeInterval(minutes * 60))
            XCTAssertEqual(try contentBytes(later), try contentBytes(first), "\(minutes) min later")
            XCTAssertFalse(DesktopPolicyComposer.needsNewRevision(later, lastPublished: first))
        }
    }

    /// The loop as the app runs it: publish, then refresh again and again
    /// (iCloud notifications, the 5-second timer, a relaunch reading the file
    /// back). Only a real change makes a new revision.
    func testRepeatedRefreshesPublishOneRevisionUntilSomethingChanges() throws {
        let state = makeState()
        var revision: UInt64 = 903
        var lastPublished: DesktopEnforcementPolicy?
        var file = Data()
        func refresh(at date: Date) throws {
            let candidate = compose(state, at: date, revision: revision)
            guard DesktopPolicyComposer.needsNewRevision(candidate, lastPublished: lastPublished) else { return }
            revision += 1
            let policy = compose(state, at: date, revision: revision)
            file = try publishedFile(policy)
            lastPublished = policy
        }
        try refresh(at: now)
        XCTAssertEqual(revision, 904)
        for tick in 1...60 {
            try refresh(at: now.addingTimeInterval(Double(tick) * 5))
            if tick == 30 {
                // Relaunch: the in-memory baseline is gone; the file is all there is.
                lastPublished = try loadVerified(file)
            }
        }
        XCTAssertEqual(revision, 904, "Five minutes of refreshes and a relaunch republished nothing")
        // The peek ends (25 minutes after it started): that is a real change.
        try refresh(at: state.peek.boundedEnd.addingTimeInterval(1))
        XCTAssertEqual(revision, 905)
    }

    /// A relaunch compares the rebuilt state with the file's millisecond
    /// dates; sub-millisecond parts must not count as a change.
    func testRelaunchedBaselineMatchesTheRebuiltState() throws {
        let state = makeState()
        let published = compose(state, at: now)
        let reloaded = try loadVerified(publishedFile(published))
        let rebuilt = compose(state, at: now.addingTimeInterval(120))
        XCTAssertFalse(DesktopPolicyComposer.needsNewRevision(rebuilt, lastPublished: reloaded))
    }
}
