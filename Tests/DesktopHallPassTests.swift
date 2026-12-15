import XCTest

/// The Mac web filter's side of hall passes and peeks: what it honours, for
/// how long, and what it never lets them lift.
final class DesktopHallPassTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_799_676_800) // after `peekAmnestyCutoff`; same weekday and time as 1_790_000_000
    private let ruleID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private func lockdown(allowsHallPasses: Bool = true) -> DesktopLockdownPolicy {
        DesktopLockdownPolicy(severity: "delayed", unlockDelayDays: 3, passageWordCount: 40, confirmationWindowHours: 24,
                              editWindowHours: 24, allowsTimeExtensions: false, maximumTimeExtensionHours: 3,
                              allowsHallPasses: allowsHallPasses ? nil : false)
    }

    /// Blocks example.com all day, every day.
    private func rule(allowsHallPasses: Bool = true) -> DesktopEnforcementRule {
        DesktopEnforcementRule(id: ruleID, name: "Social", isEnabled: true, enforcementMode: .blockList,
                               windows: [DesktopTimeWindow(weekdays: Set(1...7), startMinutes: 0, endMinutes: 1_440)],
                               domains: ["example.com"], macApplicationIdentifiers: [], windowsExecutablePaths: [],
                               windowsPublisherRules: [], lockdown: lockdown(allowsHallPasses: allowsHallPasses), pausedUntil: nil)
    }

    private func policy(_ rules: [DesktopEnforcementRule], sessions: [DesktopLockdownSession]? = nil) -> DesktopEnforcementPolicy {
        DesktopEnforcementPolicy(revision: 2, issuedAt: now, rules: rules, weakeningAuthorizationExpiresAt: nil, lockdownSessions: sessions)
    }

    private func hallPassed(_ base: DesktopEnforcementRule? = nil, from start: Date? = nil, until end: Date) -> DesktopEnforcementRule {
        var value = base ?? rule()
        value.hallPassStartedAt = start ?? now
        value.hallPassUntil = end
        return value
    }

    func testHallPassOpensTheRuleOnlyFromItsStartToItsEnd() {
        let p = policy([hallPassed(until: now.addingTimeInterval(3_600))])
        XCTAssertTrue(p.blocksDomain("example.com", at: now.addingTimeInterval(-1)))
        XCTAssertFalse(p.blocksDomain("example.com", at: now))
        XCTAssertFalse(p.blocksDomain("example.com", at: now.addingTimeInterval(3_599)))
        XCTAssertTrue(p.blocksDomain("example.com", at: now.addingTimeInterval(3_600)), "Blocks again at the end, app or no app")
    }

    func testFilterCapsAHallPassAtEightHoursAndAPeekAtThirtyMinutesFromTheStart() {
        let forged = policy([hallPassed(until: now.addingTimeInterval(5 * 86_400))])
        XCTAssertFalse(forged.blocksDomain("example.com", at: now.addingTimeInterval(8 * 3_600 - 1)))
        XCTAssertTrue(forged.blocksDomain("example.com", at: now.addingTimeInterval(8 * 3_600)))
        var peeked = rule()
        peeked.peekStartedAt = now
        peeked.peekUntil = now.addingTimeInterval(86_400)
        let peek = policy([peeked])
        XCTAssertFalse(peek.blocksDomain("example.com", at: now.addingTimeInterval(29 * 60)))
        XCTAssertTrue(peek.blocksDomain("example.com", at: now.addingTimeInterval(30 * 60)))
        XCTAssertNil(hallPassed(until: now.addingTimeInterval(-1)).hallPassBoundedEnd, "An end before the start honours nothing")
    }

    func testHallPassNeverLiftsALockdownSession() {
        let session = DesktopLockdownSessionGate.makeSession(ruleIDs: [ruleID], duration: 3_600 * 4, lockdown: lockdown(), at: now)
        let p = policy([hallPassed(until: now.addingTimeInterval(3_600))], sessions: [session])
        XCTAssertTrue(p.blocksDomain("example.com", at: now.addingTimeInterval(60)))
    }

    func testHallPassIsNeverHonouredOnARetreatCopyOrWhenTheGroupTurnedThemOff() {
        var copy = hallPassed(until: now.addingTimeInterval(3_600))
        copy.activeFrom = now.addingTimeInterval(-3_600)
        copy.activeUntil = now.addingTimeInterval(86_400)
        XCTAssertTrue(policy([copy]).blocksDomain("example.com", at: now.addingTimeInterval(60)))
        let off = hallPassed(rule(allowsHallPasses: false), until: now.addingTimeInterval(3_600))
        XCTAssertTrue(policy([off]).blocksDomain("example.com", at: now.addingTimeInterval(60)))
    }

    func testOtherRulesKeepBlocking() {
        var other = rule()
        other.id = UUID()
        other.domains = ["news.com"]
        let p = policy([hallPassed(until: now.addingTimeInterval(3_600)), other])
        XCTAssertFalse(p.blocksDomain("example.com", at: now.addingTimeInterval(60)))
        XCTAssertTrue(p.blocksDomain("news.com", at: now.addingTimeInterval(60)))
    }

    func testConcurrentPeeksOnTwoRulesEachBoundIndependently() {
        var social = rule()
        social.peekStartedAt = now
        social.peekUntil = now.addingTimeInterval(86_400)
        var news = rule()
        news.id = UUID()
        news.name = "News"
        news.domains = ["news.example"]
        news.peekStartedAt = now.addingTimeInterval(10 * 60)
        news.peekUntil = now.addingTimeInterval(15 * 60)
        let p = policy([social, news])
        XCTAssertTrue(p.blocksDomain("news.example", at: now.addingTimeInterval(5 * 60)), "News's peek has not started")
        XCTAssertFalse(p.blocksDomain("example.com", at: now.addingTimeInterval(5 * 60)))
        XCTAssertFalse(p.blocksDomain("news.example", at: now.addingTimeInterval(12 * 60)))
        XCTAssertFalse(p.blocksDomain("example.com", at: now.addingTimeInterval(12 * 60)))
        XCTAssertTrue(p.blocksDomain("news.example", at: now.addingTimeInterval(15 * 60)), "News ends at its own end")
        XCTAssertFalse(p.blocksDomain("example.com", at: now.addingTimeInterval(29 * 60)))
        XCTAssertTrue(p.blocksDomain("example.com", at: now.addingTimeInterval(30 * 60)), "Social capped 30 min from its own start")
    }

    func testProfilePublishesEachConcurrentPeekOnItsOwnRule() {
        var social = CloudRulePreference(id: ruleID)
        social.name = "Social"
        var news = CloudRulePreference(id: UUID())
        news.name = "News"
        let a = LocalPass(kind: .peek, ruleIDs: [social.id], startedAt: now, endsAt: now.addingTimeInterval(480))
        let b = LocalPass(kind: .peek, ruleIDs: [news.id], startedAt: now.addingTimeInterval(120), endsAt: now.addingTimeInterval(420))
        let profile = DesktopBlockProfile(cloudRules: [social, news], localPasses: [a, b], now: now.addingTimeInterval(180))
        XCTAssertEqual(profile.rules[0].peekStartedAt, now)
        XCTAssertEqual(profile.rules[0].peekUntil, now.addingTimeInterval(480))
        XCTAssertEqual(profile.rules[1].peekStartedAt, now.addingTimeInterval(120))
        XCTAssertEqual(profile.rules[1].peekUntil, now.addingTimeInterval(420))
        let later = DesktopBlockProfile(cloudRules: [social, news], localPasses: [a, b], now: now.addingTimeInterval(450))
        XCTAssertNil(later.rules[1].peekStartedAt, "A finished peek drops off its rule")
        XCTAssertEqual(later.rules[0].peekUntil, now.addingTimeInterval(480), "The other keeps running")
    }

    func testBonusPeekIsPublishedAsAPeekAndBoundedByItsLengthAndThirtyMinutes() {
        var social = CloudRulePreference(id: ruleID)
        social.name = "Social"
        let bonus = LocalPass(kind: .peek, ruleIDs: [social.id], startedAt: now, endsAt: now.addingTimeInterval(6 * 60), bonus: true)
        let profile = DesktopBlockProfile(cloudRules: [social], localPasses: [bonus], now: now.addingTimeInterval(60))
        XCTAssertEqual(profile.rules[0].peekStartedAt, now)
        XCTAssertEqual(profile.rules[0].peekUntil, now.addingTimeInterval(6 * 60))
        var peeked = rule()
        peeked.peekStartedAt = now
        peeked.peekUntil = now.addingTimeInterval(6 * 60)
        XCTAssertFalse(policy([peeked]).blocksDomain("example.com", at: now.addingTimeInterval(5 * 60)))
        XCTAssertTrue(policy([peeked]).blocksDomain("example.com", at: now.addingTimeInterval(6 * 60)), "Ends at its length")
        // A stored end past 30 minutes is capped by the filter.
        let tampered = LocalPass(kind: .peek, ruleIDs: [social.id], startedAt: now, endsAt: now.addingTimeInterval(86_400), bonus: true)
        XCTAssertEqual(tampered.boundedEnd, now.addingTimeInterval(30 * 60))
        peeked.peekUntil = now.addingTimeInterval(86_400)
        XCTAssertTrue(policy([peeked]).blocksDomain("example.com", at: now.addingTimeInterval(30 * 60)))
    }

    func testProfilePublishesPassesOnlyOnRulesThatAllowThemAndOnlyWhileRunning() {
        var allowed = CloudRulePreference(id: ruleID)
        allowed.name = "Social"
        var refused = CloudRulePreference(id: UUID())
        refused.lockdown.setAllowsHallPasses(false)
        let pass = LocalPass(ruleIDs: [allowed.id, refused.id], startedAt: now, endsAt: now.addingTimeInterval(30 * 86_400), reason: "x")
        let peek = LocalPass(kind: .peek, ruleIDs: [allowed.id], startedAt: now, endsAt: now.addingTimeInterval(480))
        let profile = DesktopBlockProfile(cloudRules: [allowed, refused], localPasses: [pass, peek], now: now.addingTimeInterval(60))
        XCTAssertEqual(profile.rules[0].hallPassUntil, now.addingTimeInterval(8 * 3_600), "Published already bounded")
        XCTAssertEqual(profile.rules[0].peekUntil, now.addingTimeInterval(480))
        XCTAssertNil(profile.rules[1].hallPassStartedAt)
        XCTAssertFalse(profile.rules[1].lockdown.effectiveAllowsHallPasses)
        let finished = DesktopBlockProfile(cloudRules: [allowed], localPasses: [peek], now: now.addingTimeInterval(600))
        XCTAssertNil(finished.rules[0].peekStartedAt)
        XCTAssertNil(DesktopBlockProfile(cloudRules: [allowed]).rules[0].hallPassStartedAt)
    }

    /// The HMAC covers the policy as the filter re-encodes it. A filter built
    /// before hall passes drops the keys it does not know, so its re-encoding
    /// no longer matches and it refuses the whole policy (keeping its last
    /// one); from the unauthenticated provider configuration it decodes the
    /// policy without them and the rule simply keeps blocking.
    func testAnOlderFilterThatDropsTheKeysKeepsBlocking() throws {
        let key = Data(repeating: 7, count: 32)
        var current = policy([hallPassed(until: now.addingTimeInterval(3_600))])
        current.publisherBuild = 122
        let envelope = AuthenticatedDesktopPolicy(policy: current,
            authenticationCode: try DesktopPolicyAuthenticator.authenticationCode(for: current, key: key))
        XCTAssertNoThrow(try DesktopPolicyAuthenticator.authenticate(envelope, key: key))

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(current)) as? [String: Any])
        var rules = try XCTUnwrap(json["rules"] as? [[String: Any]])
        for index in rules.indices {
            for key in ["hallPassStartedAt", "hallPassUntil", "peekStartedAt", "peekUntil"] { rules[index][key] = nil }
            var lock = try XCTUnwrap(rules[index]["lockdown"] as? [String: Any])
            lock["allowsHallPasses"] = nil
            rules[index]["lockdown"] = lock
        }
        json["rules"] = rules
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let asOlderFilterSeesIt = try decoder.decode(DesktopEnforcementPolicy.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertThrowsError(try DesktopPolicyAuthenticator.authenticate(
            AuthenticatedDesktopPolicy(policy: asOlderFilterSeesIt, authenticationCode: envelope.authenticationCode), key: key))
        XCTAssertTrue(asOlderFilterSeesIt.blocksDomain("example.com", at: now.addingTimeInterval(60)))
    }

    func testTurningHallPassesOnForALockedGroupIsALoosening() {
        let off = rule(allowsHallPasses: false), on = rule()
        XCTAssertFalse(DesktopPolicyRestrictionEvaluator.isSameOrStricter(old: off, new: on))
        XCTAssertTrue(DesktopPolicyRestrictionEvaluator.isSameOrStricter(old: on, new: off))
        XCTAssertFalse(DesktopPolicyRestrictionEvaluator.canReplace(existing: policy([off]), with: policy([on]), at: now))
        // A running hall pass is not a policy change the stronger-only check refuses.
        XCTAssertTrue(DesktopPolicyRestrictionEvaluator.canReplace(
            existing: policy([on]), with: policy([hallPassed(until: now.addingTimeInterval(3_600))]), at: now))
    }

    func testWeakeningHoldKeepsTheOldSwitchSoTheFilterStillRefusesThePass() {
        let off = rule(allowsHallPasses: false)
        let proposed = hallPassed(until: now.addingTimeInterval(3_600))
        let held = RemoteWeakeningHold.apply(previous: [off], proposed: [proposed], exempt: [], holds: [:], now: now)
        XCTAssertEqual(held.held.map(\.id), [ruleID])
        XCTAssertFalse(held.rules[0].lockdown.effectiveAllowsHallPasses)
        XCTAssertEqual(held.rules[0].hallPassUntil, proposed.hallPassUntil, "Carried, like pauses")
        XCTAssertTrue(policy(held.rules).blocksDomain("example.com", at: now.addingTimeInterval(60)))
    }
}
