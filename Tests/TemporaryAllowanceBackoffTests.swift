import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class TemporaryAllowanceBackoffTests: XCTestCase {
    func testSessionFloorSurvivesPeriodicReset() {
        let now = Date()
        XCTAssertEqual(TemporaryAllowanceBackoff.wordCount(base: 40,
            history: .init(startedAt: now.addingTimeInterval(-86_400), grants: 3), resetDays: 1,
            at: now, sessionWordCount: 320), 320)
    }

    func testChangePolicyWarningForEqualWeakerDelayedAndDisabledAccess() {
        var change = CloudRuleLockdownPreference(severity: "passageOnly", passageWordCount: 40)
        var access = CloudRuleLockdownPreference(allowsTimeExtensions: true, temporaryAccessPassageWordCount: 40)
        XCTAssertNotNil(TemporaryAccessPolicyComparison.warning(changePolicy: change, temporaryPolicy: access))
        change.passageWordCount = 20
        XCTAssertNotNil(TemporaryAccessPolicyComparison.warning(changePolicy: change, temporaryPolicy: access))
        change.passageWordCount = 80
        XCTAssertNil(TemporaryAccessPolicyComparison.warning(changePolicy: change, temporaryPolicy: access))
        access.temporaryAllowanceResetDays = 7
        XCTAssertNotNil(TemporaryAccessPolicyComparison.warning(changePolicy: change, temporaryPolicy: access))
        change.severity = "delayed"
        change.unlockDelayDays = 1
        XCTAssertNil(TemporaryAccessPolicyComparison.warning(changePolicy: change, temporaryPolicy: access))
        change.severity = "none"
        XCTAssertNotNil(TemporaryAccessPolicyComparison.warning(changePolicy: change, temporaryPolicy: access))
        access.allowsTimeExtensions = false
        XCTAssertNil(TemporaryAccessPolicyComparison.warning(changePolicy: change, temporaryPolicy: access))
    }

    func testIndependentPassageMigrationAndPortableTargets() throws {
        let old = try JSONDecoder().decode(CloudRuleLockdownPreference.self, from: Data("{\"passageWordCount\":80}".utf8))
        XCTAssertNil(old.temporaryAccessPassageWordCount)
        XCTAssertEqual(old.effectiveTemporaryAccessPassageWordCount, 80)
        var explicit = old
        explicit.allowsTimeExtensions = true
        explicit.temporaryAccessPassageWordCount = 30
        let effective = CloudRuleLockdownPreference.restrictiveMaximum([explicit])
        XCTAssertEqual(effective.effectiveTemporaryAccessPassageWordCount, 30)
        var rule = CloudRulePreference()
        rule.macApplicationIdentifiers = ["com.example.app"]
        var renamed = rule
        renamed.name = "New label"
        XCTAssertTrue(CloudPortableTargetRestriction.canReplace(rule, with: renamed))
        renamed.macApplicationIdentifiers = []
        XCTAssertFalse(CloudPortableTargetRestriction.canReplace(rule, with: renamed))
    }
    func testLinearSequencePersistsAcrossReloadAndResetsAtFixedBoundary() throws {
        let suite = "backoff-tests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID(), other = UUID()
        let start = Date(timeIntervalSince1970: 1_000_000)
        for index in 0..<4 {
            let now = start.addingTimeInterval(Double(index) * 3_600)
            let reloaded = try XCTUnwrap(UserDefaults(suiteName: suite))
            XCTAssertEqual(TemporaryAllowanceBackoff.wordCount(base: 30,
                history: TemporaryAllowanceBackoff.history(for: id, defaults: reloaded), resetDays: 2, at: now), 30 * (index + 1))
            TemporaryAllowanceBackoff.recordGrant(for: id, resetDays: 2, at: now, defaults: defaults)
        }
        let history = try XCTUnwrap(TemporaryAllowanceBackoff.history(for: id, defaults: defaults))
        XCTAssertEqual(history.startedAt, start)
        XCTAssertNil(TemporaryAllowanceBackoff.history(for: other, defaults: defaults))
        XCTAssertEqual(history.count(at: start.addingTimeInterval(172_799), resetDays: 2), 4)
        XCTAssertEqual(history.count(at: start.addingTimeInterval(172_800), resetDays: 2), 0)
        XCTAssertEqual(history.count(at: start.addingTimeInterval(-3_600), resetDays: 2), 4)
        let next = start.addingTimeInterval(172_800)
        TemporaryAllowanceBackoff.recordGrant(for: id, resetDays: 2, at: next, defaults: defaults)
        XCTAssertEqual(TemporaryAllowanceBackoff.history(for: id, defaults: defaults), .init(startedAt: next, grants: 1))
    }

    func testDecodingOldPoliciesKeepsFeatureOffAndBoundsDays() throws {
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(CloudRuleLockdownPreference.self, from: Data("{}".utf8)).temporaryAllowanceResetDays)
        XCTAssertNil(try decoder.decode(RuleLockdownPolicy.self, from: Data("{}".utf8)).temporaryAllowanceResetDays)
        XCTAssertEqual(try decoder.decode(CloudRuleLockdownPreference.self,
            from: Data("{\"temporaryAllowanceResetDays\":9999}".utf8)).temporaryAllowanceResetDays, 365)
        let policy = CloudRuleLockdownPreference(severity: "passageOnly", allowsTimeExtensions: true, temporaryAllowanceResetDays: 7)
        XCTAssertEqual(try decoder.decode(CloudRuleLockdownPreference.self, from: JSONEncoder().encode(policy)), policy)
        XCTAssertEqual(CloudRuleLockdownPreference.restrictiveMaximum([policy,
            .init(severity: "passageOnly", allowsTimeExtensions: true, temporaryAllowanceResetDays: 14)]).temporaryAllowanceResetDays, 14)
    }

    func testLargeCountersCannotOverflowOrCreateUnboundedPassages() {
        XCTAssertEqual(TemporaryAllowanceBackoff.wordCount(base: Int.max,
            history: .init(startedAt: .distantFuture, grants: Int.max), resetDays: 7, at: Date()), TemporaryAllowanceBackoff.maximumWords)
    }

    func testUnlockedGroupKeepsExplicitAllowanceBackoffWithoutWeakeningInheritedDenial() {
        let group = CloudRuleLockdownPreference(severity: "none", allowsTimeExtensions: true,
            maximumTimeExtensionHours: 1, temporaryAllowanceResetDays: 7)
        let result = CloudRuleLockdownPreference.restrictiveMaximum([.init(severity: "none"), group])
        XCTAssertEqual(result.severity, "none")
        XCTAssertTrue(result.allowsTimeExtensions)
        XCTAssertEqual(result.temporaryAllowanceResetDays, 7)
        XCTAssertEqual(result.maximumTimeExtensionHours, 1)
        var inherited = group
        inherited.severity = "appDefault"
        let inheritedResult = CloudRuleLockdownPreference.restrictiveMaximum([inherited])
        XCTAssertTrue(inheritedResult.allowsTimeExtensions)
        XCTAssertEqual(inheritedResult.temporaryAllowanceResetDays, 7)
        let denied = CloudRuleLockdownPreference.restrictiveMaximum([group,
            .init(severity: "passageOnly", allowsTimeExtensions: false)])
        XCTAssertFalse(denied.allowsTimeExtensions)
    }

    // MARK: Batch access

    private typealias Batch = TemporaryAccessBatch
    private func need(_ words: Int?, _ wait: Int?) -> Batch.Requirement { .init(words: words, waitMinutes: wait) }
    private let batchNow = Date(timeIntervalSince1970: 1_799_676_800)

    func testStrictlyWeakerNeedsNoMoreOfEitherAndLessOfOne() {
        let anchor = need(80, 10)
        XCTAssertTrue(Batch.isStrictlyWeaker(need(40, 10), than: anchor), "Shorter passage, same wait")
        XCTAssertTrue(Batch.isStrictlyWeaker(need(80, 5), than: anchor), "Same passage, shorter wait")
        XCTAssertTrue(Batch.isStrictlyWeaker(need(40, 0), than: anchor))
        XCTAssertFalse(Batch.isStrictlyWeaker(need(80, 10), than: anchor), "Equal is not strictly weaker")
        XCTAssertTrue(Batch.isWeakerOrEqual(need(80, 10), than: anchor))
        XCTAssertFalse(Batch.isStrictlyWeaker(need(81, 0), than: anchor), "One more word")
        XCTAssertFalse(Batch.isStrictlyWeaker(need(20, 11), than: anchor), "One more minute")
        XCTAssertFalse(Batch.isWeakerOrEqual(need(20, 11), than: anchor), "Incomparable is not weaker")
        XCTAssertFalse(Batch.isWeakerOrEqual(anchor, than: need(20, 11)), "In either direction")
        XCTAssertFalse(Batch.isStrictlyWeaker(need(nil, 0), than: anchor), "Unknown is never weaker")
        XCTAssertFalse(Batch.isStrictlyWeaker(need(20, nil), than: anchor))
        XCTAssertFalse(Batch.isStrictlyWeaker(need(20, 0), than: need(nil, 10)))
        XCTAssertFalse(Batch.isStrictlyWeaker(need(20, 0), than: need(20, 0)), "Nothing is weaker than the weakest")
    }

    func testEachRefusalSaysWhichPartIsNotWeaker() {
        let anchor = need(80, 10)
        XCTAssertNil(Batch.notWeakerReason(need(40, 10), than: anchor, anchorName: "Social"))
        XCTAssertEqual(Batch.notWeakerReason(need(160, 0), than: anchor, anchorName: "Social"),
                       "Needs a 160-word passage; Social took 80.")
        XCTAssertEqual(Batch.notWeakerReason(need(40, 30), than: anchor, anchorName: "Social"),
                       "Waits 30 min; Social waited 10 min.")
        XCTAssertEqual(Batch.notWeakerReason(need(40, 30), than: need(80, 0), anchorName: "Social"),
                       "Waits 30 min; Social waited none.")
        XCTAssertEqual(Batch.notWeakerReason(need(80, 10), than: anchor, anchorName: "Social"),
                       "Same requirement as Social. Only weaker groups can be added.")
        XCTAssertNotNil(Batch.notWeakerReason(need(nil, 0), than: anchor, anchorName: "Social"))
    }

    func testOneChallengeForSeveralIsTheLongestPassageAndTheLongestWait() throws {
        let a = UUID(), b = UUID(), c = UUID()
        let combined = try XCTUnwrap(Batch.combined([.init(id: a, requirement: need(40, 30)),
                                                     .init(id: b, requirement: need(160, 0)),
                                                     .init(id: c, requirement: need(80, 10))]))
        XCTAssertEqual(combined.words, 160)
        XCTAssertEqual(combined.waitMinutes, 30)
        XCTAssertEqual(combined.wordsSetBy, b)
        XCTAssertEqual(combined.waitSetBy, a)
        // The anchor is the group with the longest passage, judged afterwards
        // by its own requirement, not by the combined one.
        XCTAssertEqual(combined.anchorID, b)
        XCTAssertEqual(combined.anchorRequirement, need(160, 0))
        // Never weaker than any one group's own challenge.
        for member in [need(40, 30), need(160, 0), need(80, 10)] {
            XCTAssertTrue(Batch.isWeakerOrEqual(member, than: need(combined.words, combined.waitMinutes)))
        }
        let tie = try XCTUnwrap(Batch.combined([.init(id: a, requirement: need(80, 0)), .init(id: b, requirement: need(80, 20))]))
        XCTAssertEqual(tie.anchorID, b, "Equal passages: the longer wait is the stronger")
        XCTAssertEqual(tie.waitSetBy, b)
        XCTAssertNil(try XCTUnwrap(Batch.combined([.init(id: a, requirement: need(80, 0))])).waitSetBy)
        XCTAssertNil(Batch.combined([]))
        XCTAssertNil(Batch.combined([.init(id: a, requirement: need(80, 0)), .init(id: b, requirement: need(nil, 0))]),
                     "A group whose requirement cannot be read is never batched")
    }

    func testAnAddedGroupNeverOutlastsItsAnchorOrItsOwnSession() {
        let end = batchNow.addingTimeInterval(25 * 60 + 20)
        func offer(gate: String? = nil, live: Batch.LiveAccess = .none, _ requirement: Batch.Requirement = .init(words: 40, waitMinutes: 0),
                   budget: Int = 120, until: Date? = nil) -> Batch.AddOnOffer {
            Batch.addOnOffer(gate: gate, live: live, requirement: requirement, remainingBudgetMinutes: budget,
                             anchorName: "Social", anchor: need(80, 0), anchorEndsAt: until ?? end, now: batchNow)
        }
        let whole = offer()
        XCTAssertTrue(whole.ok)
        XCTAssertEqual(whole.until, end, "Until the anchor ends, to the second, never later")
        XCTAssertEqual(whole.minutes, 26, "Charged in whole minutes, rounded up")
        let capped = offer(budget: 10)
        XCTAssertTrue(capped.ok)
        XCTAssertEqual(capped.until, batchNow.addingTimeInterval(600), "Its own session limit ends it earlier")
        XCTAssertLessThan(capped.until, end)
        XCTAssertEqual(offer(budget: 0), .init(ok: false, reason: "No time is left in this group's session.", minutes: 0, until: batchNow))
        XCTAssertEqual(offer(until: batchNow).reason, "Social is about to end.")
        XCTAssertFalse(offer(until: batchNow.addingTimeInterval(-5)).ok)
    }

    func testAddingIsRefusedByAnyGateAnyLiveAccessAndAnythingNotStrictlyWeaker() {
        let end = batchNow.addingTimeInterval(1_800)
        func offer(gate: String? = nil, live: Batch.LiveAccess = .none, _ requirement: Batch.Requirement) -> Batch.AddOnOffer {
            Batch.addOnOffer(gate: gate, live: live, requirement: requirement, remainingBudgetMinutes: 120,
                             anchorName: "Social", anchor: need(80, 10), anchorEndsAt: end, now: batchNow)
        }
        XCTAssertTrue(offer(need(40, 10)).ok)
        XCTAssertEqual(offer(gate: "Held by a lockdown.", need(40, 10)).reason, "Held by a lockdown.")
        XCTAssertEqual(offer(gate: "Temporary access is off for this group.", need(20, 0)).reason, "Temporary access is off for this group.")
        XCTAssertEqual(offer(live: .open, need(40, 10)).reason, "Already open.")
        XCTAssertEqual(offer(live: .pending, need(40, 10)).reason, "Access is already scheduled.")
        XCTAssertFalse(offer(need(80, 10)).ok, "Equal")
        XCTAssertFalse(offer(need(160, 0)).ok, "Backoff or session doubling made its passage longer")
        XCTAssertFalse(offer(need(20, 15)).ok, "A longer wait is never skipped")
        XCTAssertFalse(offer(need(nil, 0)).ok)
    }

    func testOnlyAGroupWhoseChallengeWasPerformedIsAnAnchorSoAddingNeverChains() {
        let ledger = InMemoryKeyValueLedger()
        let strong = UUID(), weak = UUID()
        let end = batchNow.addingTimeInterval(1_800)
        var anchors = Batch.recordingChallenge(in: Batch.load(defaults: ledger), groupID: strong, requirement: need(80, 0),
                                               policy: "p", previousEndsAt: nil, endsAt: end)
        anchors[strong]?.added.append(.init(groupID: weak, until: end))
        Batch.save(anchors, defaults: ledger)
        let stored = Batch.load(defaults: ledger)
        XCTAssertEqual(Array(stored.keys), [strong], "The added group has no record of its own")
        XCTAssertNil(stored[weak], "So nothing can be judged against it")
        XCTAssertEqual(stored[strong]?.requirement, need(80, 0))
        XCTAssertEqual(stored[strong]?.added, [.init(groupID: weak, until: end)])
        // Whatever is added next is still judged against the anchor's own challenge.
        XCTAssertTrue(Batch.isStrictlyWeaker(need(20, 0), than: stored[strong]!.requirement))
        // A requirement that cannot be read records nothing.
        XCTAssertEqual(Batch.recordingChallenge(in: [:], groupID: strong, requirement: need(nil, 0), policy: "p",
                                                previousEndsAt: nil, endsAt: end), [:])
        // Unreadable storage is no anchors: nothing can be added.
        ledger.set(Data("nonsense".utf8), forKey: Batch.defaultsKey)
        XCTAssertTrue(Batch.load(defaults: ledger).isEmpty)
    }

    func testExtendingKeepsTheSmallerChallengeAndANewSessionStartsAfresh() {
        let group = UUID(), added = UUID()
        let end = batchNow.addingTimeInterval(1_800), later = end.addingTimeInterval(600)
        var anchors = Batch.recordingChallenge(in: [:], groupID: group, requirement: need(40, 10), policy: "p",
                                               previousEndsAt: nil, endsAt: end)
        anchors[group]?.added = [.init(groupID: added, until: end)]
        // The second request of a session costs twice the words: the anchor
        // is still only as strong as the weakest challenge performed for it.
        let extended = Batch.recordingChallenge(in: anchors, groupID: group, requirement: need(80, 10), policy: "p",
                                                previousEndsAt: end, endsAt: later)
        XCTAssertEqual(extended[group]?.requirement, need(40, 10))
        XCTAssertEqual(extended[group]?.endsAt, later)
        XCTAssertEqual(extended[group]?.added, [.init(groupID: added, until: end)], "Added groups keep the end they were given")
        // A challenge after the old access ended is a new anchor.
        let fresh = Batch.recordingChallenge(in: anchors, groupID: group, requirement: need(80, 10), policy: "p",
                                             previousEndsAt: nil, endsAt: later)
        XCTAssertEqual(fresh[group], .init(groupID: group, words: 80, waitMinutes: 10, policy: "p", endsAt: later))
        // An added group that performs its own challenge stops being an add-on.
        let own = Batch.recordingChallenge(in: anchors, groupID: added, requirement: need(20, 0), policy: "q",
                                           previousEndsAt: end, endsAt: later)
        XCTAssertEqual(own[group]?.added, [])
        XCTAssertEqual(own[added]?.requirement, need(20, 0))
    }

    func testAGroupJoinsAnAnchorOncePerPassage() throws {
        let anchor = UUID(), weak = UUID()
        let end = batchNow.addingTimeInterval(8 * 3_600), first = batchNow.addingTimeInterval(600)
        var anchors = Batch.recordingChallenge(in: [:], groupID: anchor, requirement: need(80, 0), policy: "p",
                                               previousEndsAt: nil, endsAt: end)
        XCTAssertEqual(anchors[anchor]?.hasUsed(weak), false)
        anchors[anchor]?.recordAdd(weak, until: first)
        // Its ten minutes end while the anchor runs on: still used up.
        anchors = Batch.reconciled(anchors, liveEndsAt: { $0 == anchor ? end : nil }, now: first).anchors
        let ledger = InMemoryKeyValueLedger()
        Batch.save(anchors, defaults: ledger)
        let stored = try XCTUnwrap(Batch.load(defaults: ledger)[anchor])
        XCTAssertEqual(stored.added, [])
        XCTAssertTrue(stored.hasUsed(weak))
        let offer = Batch.addOnOffer(gate: nil, live: .none, alreadyAdded: true, requirement: need(20, 0), remainingBudgetMinutes: 10,
                                     anchorName: "Social", anchor: stored.requirement, anchorEndsAt: end, now: first)
        XCTAssertFalse(offer.ok)
        // Another passage typed for the anchor buys one more join.
        let extended = Batch.recordingChallenge(in: [anchor: stored], groupID: anchor, requirement: need(160, 0), policy: "p",
                                                previousEndsAt: end, endsAt: end.addingTimeInterval(600))
        XCTAssertEqual(extended[anchor]?.hasUsed(weak), false)
        // A record written by an earlier version still reads.
        let old = Data(#"{"groupID":"\#(anchor.uuidString)","words":80,"waitMinutes":0,"policy":"p","endsAt":0,"added":[]}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(Batch.Anchor.self, from: old).hasUsed(weak))
    }

    func testOtherDevicesGrantsDoNotLapseWithThisDevicesOldFirstUse() {
        let old = TemporaryAllowanceBackoff.History(startedAt: batchNow.addingTimeInterval(-8 * 86_400), grants: 3)
        let lapsed = TemporaryAllowanceBackoff.combined(local: old, otherDeviceGrants: 2, resetDays: 7, at: batchNow)
        XCTAssertEqual(TemporaryAllowanceBackoff.wordCount(base: 40, history: lapsed, resetDays: 7, at: batchNow), 120)
        let recent = TemporaryAllowanceBackoff.History(startedAt: batchNow.addingTimeInterval(-86_400), grants: 3)
        let both = TemporaryAllowanceBackoff.combined(local: recent, otherDeviceGrants: 2, resetDays: 7, at: batchNow)
        XCTAssertEqual(both.grants, 5)
    }

    func testEndingAnAnchorEarlyEndsWhatWasAddedToItAndNothingElse() {
        let anchor = UUID(), added = UUID(), extendedSince = UUID(), other = UUID()
        let end = batchNow.addingTimeInterval(1_800)
        let record = Batch.Anchor(groupID: anchor, words: 80, waitMinutes: 0, policy: "p", endsAt: end,
                                  added: [.init(groupID: added, until: end), .init(groupID: extendedSince, until: end)])
        var live: [UUID: Date] = [anchor: end, added: end, extendedSince: end.addingTimeInterval(600), other: end]
        XCTAssertEqual(Batch.state(of: record, liveEndsAt: end, now: batchNow), .current)
        XCTAssertEqual(Batch.state(of: record, liveEndsAt: end.addingTimeInterval(60), now: batchNow), .extendedElsewhere)
        XCTAssertEqual(Batch.state(of: record, liveEndsAt: nil, now: batchNow), .endedEarly)
        XCTAssertEqual(Batch.state(of: record, liveEndsAt: end.addingTimeInterval(-60), now: batchNow), .endedEarly)
        XCTAssertEqual(Batch.state(of: record, liveEndsAt: nil, now: end), .finished)

        var result = Batch.reconciled([anchor: record], liveEndsAt: { live[$0] }, now: batchNow)
        XCTAssertTrue(result.end.isEmpty)
        XCTAssertEqual(result.anchors[anchor]?.added.map(\.groupID), [added], "A group since extended by its own challenge is let go")
        live[anchor] = nil // cancelled
        result = Batch.reconciled([anchor: record], liveEndsAt: { live[$0] }, now: batchNow.addingTimeInterval(60))
        XCTAssertEqual(result.end, [added], "Only the group still holding the access it was given")
        XCTAssertTrue(result.anchors.isEmpty)
        // An anchor that ran its course ends nothing: the added groups had the same end.
        result = Batch.reconciled([anchor: record], liveEndsAt: { _ in nil }, now: end)
        XCTAssertTrue(result.end.isEmpty)
        XCTAssertTrue(result.anchors.isEmpty)
    }

    func testIPhoneRefusesClearlyWhenScreenTimeHasNoMonitorsLeft() {
        XCTAssertNil(Batch.monitorRefusal(required: 17, adding: 3, maximum: 20))
        XCTAssertNil(Batch.monitorRefusal(required: 20, adding: 0, maximum: 20))
        XCTAssertEqual(Batch.monitorRefusal(required: 18, adding: 3, maximum: 20),
                       "Screen Time allows 20 monitors and only 2 are free, so these 3 groups cannot be opened now. Open fewer, or remove or combine a time block first.")
        XCTAssertEqual(Batch.monitorRefusal(required: 20, adding: 1, maximum: 20),
                       "Screen Time allows 20 monitors and none is free, so this group cannot be opened now. Open fewer, or remove or combine a time block first.")
        XCTAssertNotNil(Batch.monitorRefusal(required: 19, adding: 2, maximum: 20))
    }

    func testAnAddOnsPassageIsJudgedForTheTimeLeftOnTheAnchor() {
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 40, forMinutes: 60), 40)
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 40, forMinutes: 61), 80, "Over an hour costs twice")
        XCTAssertEqual(TimeAllowancePolicy.passageWordCount(oneHour: 40, forMinutes: 61),
                       TimeAllowancePolicy.passageWordCount(oneHour: 40, for: .twoHours))
        XCTAssertEqual(Batch.remainingMinutes(until: batchNow.addingTimeInterval(61), now: batchNow), 2)
        XCTAssertEqual(Batch.remainingMinutes(until: batchNow, now: batchNow), 0)
    }
}
