import CryptoKit
import XCTest

/// Delivering a policy without restarting the filter, and what becomes of a
/// grant the filter never confirmed.
final class MacPolicyDeliveryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let key = Data(repeating: 7, count: 32)
    private let group = UUID()

    private func rule(_ domains: Set<String> = ["social.example"], peekUntil: Date? = nil) -> DesktopEnforcementRule {
        var rule = DesktopEnforcementRule(
            id: group, name: "Social", isEnabled: true, enforcementMode: .blockList,
            windows: [DesktopTimeWindow(weekdays: [1, 2, 3, 4, 5, 6, 7], startMinutes: 0, endMinutes: 1_439)],
            domains: domains, macApplicationIdentifiers: [], windowsExecutablePaths: [], windowsPublisherRules: [],
            lockdown: DesktopLockdownPolicy(severity: "none", unlockDelayDays: 0, passageWordCount: 60,
                confirmationWindowHours: 12, editWindowHours: 12, allowsTimeExtensions: true, maximumTimeExtensionHours: 1))
        rule.peekStartedAt = peekUntil.map { $0.addingTimeInterval(-300) }
        rule.peekUntil = peekUntil
        return rule
    }

    private func policy(_ revision: UInt64, build: Int? = 129, rules: [DesktopEnforcementRule]? = nil) -> DesktopEnforcementPolicy {
        var policy = DesktopEnforcementPolicy(revision: revision, issuedAt: now, rules: rules ?? [rule()])
        policy.publisherBuild = build
        return policy
    }

    private func publicKey(_ key: Data) throws -> Data {
        try DesktopPolicyDirectDelivery.signingKey(policyKey: key).publicKey.rawRepresentation
    }

    // MARK: The message carries no authority of its own

    func testSealedPolicyOpensOnlyWithThePinnedKey() throws {
        let envelope = try DesktopPolicyDirectDelivery.seal(policy(5), policyKey: key)
        XCTAssertEqual(try DesktopPolicyDirectDelivery.open(envelope, publicKey: publicKey(key)).get().revision, 5)
        for (publicKey, refusal) in [
            (nil, DesktopPolicyDirectDelivery.Refusal.noSigningKey),
            (Data([1, 2]), .noSigningKey),
            (try publicKey(Data(repeating: 8, count: 32)), .badSignature)
        ] {
            guard case let .failure(failure) = DesktopPolicyDirectDelivery.open(envelope, publicKey: publicKey) else { return XCTFail() }
            XCTAssertEqual(failure.refusal, refusal)
        }
    }

    func testAnAlteredPolicyOrGarbageIsRefused() throws {
        var envelope = try JSONDecoder().decode(DesktopPolicyDirectDelivery.Envelope.self,
                                                from: DesktopPolicyDirectDelivery.seal(policy(5), policyKey: key))
        envelope.policyData = Data(String(decoding: envelope.policyData, as: UTF8.self)
            .replacingOccurrences(of: "social.example", with: "nothing.example").utf8)
        guard case let .failure(altered) = DesktopPolicyDirectDelivery.open(try JSONEncoder().encode(envelope), publicKey: try publicKey(key)),
              case let .failure(garbage) = DesktopPolicyDirectDelivery.open(Data("{}".utf8), publicKey: try publicKey(key)) else {
            return XCTFail()
        }
        XCTAssertEqual(altered.refusal, .badSignature)
        XCTAssertEqual(garbage.refusal, .malformed)
    }

    func testPublicKeyTravelsInTheSavedConfigurationAndTheRealKeyDoesNot() throws {
        let saved = try DesktopPolicyConfigurationTransport.vendorConfiguration(for: policy(5), directDeliveryPublicKey: publicKey(key))
        XCTAssertEqual(DesktopPolicyConfigurationTransport.directDeliveryPublicKey(from: saved), try publicKey(key))
        XCTAssertFalse(saved.values.contains { ($0 as? Data) == key })
        XCTAssertNil(DesktopPolicyConfigurationTransport.directDeliveryPublicKey(
            from: try DesktopPolicyConfigurationTransport.vendorConfiguration(for: policy(5))))
    }

    // MARK: The filter's own rules still apply

    func testDirectPolicyIsPersistedAndNeverRolledBack() throws {
        let store = InMemoryAcceptedPolicyStore()
        let loader = ResilientDesktopPolicyLoader(acceptedStore: store)
        let saved = try DesktopPolicyConfigurationTransport.vendorConfiguration(for: policy(10))
        XCTAssertEqual(loader.current(vendorConfiguration: saved).revision, 10)
        XCTAssertNil(loader.acceptDirect(policy(12), now: now))
        XCTAssertEqual(store.load()?.revision, 12)
        // The saved configuration is behind now, and stays without effect.
        XCTAssertEqual(loader.current(vendorConfiguration: saved).revision, 12)
        XCTAssertEqual(loader.acceptDirect(policy(11), now: now), .olderRevision)
        XCTAssertEqual(loader.acceptDirect(policy(13, build: 128), now: now), .olderPublisher)
        XCTAssertEqual(loader.currentRejection, .init(revision: 13, reason: "older-publisher"))
        XCTAssertEqual(loader.current(vendorConfiguration: saved).revision, 12)
        XCTAssertNil(loader.acceptDirect(policy(14), now: now))
        XCTAssertNil(loader.currentRejection)
    }

    func testAPolicyThatCannotBePersistedIsNotEnforced() {
        final class Failing: AcceptedPolicyPersisting, @unchecked Sendable {
            func load() -> DesktopEnforcementPolicy? { nil }
            func save(_ policy: DesktopEnforcementPolicy) throws { throw CocoaError(.fileWriteUnknown) }
        }
        let loader = ResilientDesktopPolicyLoader(acceptedStore: Failing())
        XCTAssertEqual(loader.acceptDirect(policy(3), now: now), .notPersisted)
        XCTAssertEqual(loader.current(vendorConfiguration: nil).revision, 0)
    }

    func testDirectPolicyCannotDropARunningLockdown() {
        let real = Date()
        let session = DesktopLockdownSession(id: UUID(), ruleIDs: [group], startedAt: real, endsAt: real.addingTimeInterval(3_600),
                                             lockdown: rule().lockdown, earlyExitPassage: "words")
        var held = policy(20)
        held.lockdownSessions = [session]
        let loader = ResilientDesktopPolicyLoader(acceptedStore: InMemoryAcceptedPolicyStore())
        XCTAssertNil(loader.acceptDirect(held, now: real))
        XCTAssertNil(loader.acceptDirect(policy(21, rules: [rule(peekUntil: real.addingTimeInterval(300))]), now: real))
        let current = loader.current(vendorConfiguration: nil)
        XCTAssertEqual(current.revision, 21)
        XCTAssertEqual(current.lockdownSessions?.map(\.id), [session.id])
        XCTAssertTrue(current.blocksDomain("social.example", at: real.addingTimeInterval(10)))
    }

    func testTheFilterWakesWhenAPeekEndsAndEveryMinute() {
        let start = Date(timeIntervalSince1970: 1_800_000_005)
        XCTAssertEqual(policy(1).nextEnforcementBoundary(after: start), Date(timeIntervalSince1970: 1_800_000_060))
        let end = start.addingTimeInterval(20)
        XCTAssertEqual(policy(1, rules: [rule(peekUntil: end)]).nextEnforcementBoundary(after: start), end)
    }

    func testRememberedAddressesOfAnOpenSiteDoNotReachItsPlan() {
        let plan = MacFilterInterceptionPlan.make(for: policy(1, rules: [rule(["blocked.example"])]), at: now)
        let known = MacFilterDomainAddressResolution(addressesByDomainSuffix: [
            "blocked.example": ["93.184.216.1"], "social.example": ["93.184.216.2"]])
        XCTAssertEqual(known.restricted(to: plan).addressesByDomainSuffix, ["blocked.example": ["93.184.216.1"]])
    }

    // MARK: Refused before anything is used

    private func status(_ revision: UInt64, build: Int? = 129, running: String? = nil, at date: Date? = nil) -> FilterEnforcementStatus {
        var status = FilterEnforcementStatus(policy: policy(revision, build: build), at: date ?? now)
        if let running {
            status.diagnostics = WebFilterDiagnosticsSnapshot(
                schemaVersion: 1, sessionID: "s", providerStartedAt: now, providerVersion: "0.1.0", providerBuild: running,
                lastEventAt: now, lastFlowAt: nil, policyRevision: revision, heartbeatSequence: 1, counters: [:],
                decisionReasons: [:], currentInspections: 0, peakInspections: 0, maximumInspectedBytes: 0,
                failOpenActive: false, failOpenUntil: nil, failOpenTrips: 0, unidentifiedDropsInWindow: 0, recentAnomalies: [])
        }
        return status
    }

    private func refusal(_ status: FilterEnforcementStatus?, hold: MacFilterReplacementHandoff.Hold? = nil,
                         health: FilterEnforcementSummary.Health = .idle(revision: 1), awaiting: Bool = false, own: String = "129") -> String? {
        DesktopGrantDeliveryGate.refusal(hold: hold, status: status, health: health, isAwaitingApproval: awaiting, ownBuild: own, now: now)
    }

    func testAnAppOlderThanTheFilterSaysSoAndUsesNothing() throws {
        let newer = status(912, build: 127, running: "127")
        let text = try XCTUnwrap(refusal(newer, own: "123"))
        XCTAssertTrue(text.contains("build 123") && text.contains("build 127") && text.hasSuffix("Nothing was used."), text)
        XCTAssertNotNil(DesktopGrantDeliveryGate.olderAppNotice(hold: nil, status: newer, ownBuild: "123", now: now))
        // The running filter may match while its rules came from a newer app.
        XCTAssertNotNil(DesktopGrantDeliveryGate.olderAppNotice(hold: nil, status: status(912, build: 127, running: "123"), ownBuild: "123", now: now))
        XCTAssertNotNil(DesktopGrantDeliveryGate.olderAppNotice(
            hold: .installedFilterKept(runningBuild: "127", reason: .newerThanApp), status: nil, ownBuild: "123", now: now))
        // An old file proves nothing, and neither does the same build.
        XCTAssertNil(DesktopGrantDeliveryGate.olderAppNotice(
            hold: nil, status: status(912, build: 127, running: "127", at: now.addingTimeInterval(-60)), ownBuild: "123", now: now))
        XCTAssertNil(refusal(status(5, running: "129")))
    }

    func testGrantsWaitForTheFilterUpdateAndForAFilterThatIsBehind() {
        XCTAssertNotNil(refusal(status(5, build: 128, running: "128")), "new app, old filter still running")
        XCTAssertNotNil(refusal(status(5, running: "129"), hold: .replacementUnfinished(runningBuild: "128", failures: 1, finishesAfterRestart: true)))
        XCTAssertNotNil(refusal(status(5, running: "129"), health: .behind(published: 9, enforcing: 5)))
        XCTAssertNotNil(refusal(status(5, running: "129"), awaiting: true))
        XCTAssertNil(refusal(status(5, running: "129"), health: .catchingUp(published: 6, enforcing: 5)))
    }

    /// The app reads the status through a tolerant decoder; a field missing
    /// there would silently switch the older-app check off.
    func testPublisherBuildAndRejectionSurviveTheStatusFile() throws {
        var original = status(5, build: 129)
        original.rejectedRevision = 6
        original.rejectionReason = "older-publisher"
        let decoded = try JSONDecoder().decode(FilterEnforcementStatus.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded.acceptedPublisherBuild, 129)
        XCTAssertEqual(decoded.rejectedRevision, 6)
        XCTAssertEqual(decoded.rejectionReason, "older-publisher")
    }

    // MARK: Given back only on the filter's own evidence

    private func record(_ revision: UInt64 = 915, kind: LocalPassKind = .peek, minutes: Double = 5) -> UnconfirmedLocalPass {
        UnconfirmedLocalPass(
            pass: LocalPass(kind: kind, ruleIDs: [group], startedAt: now, endsAt: now.addingTimeInterval(minutes * 60)),
            revision: revision, publishedAt: now)
    }

    private func outcome(_ status: FilterEnforcementStatus?, after seconds: TimeInterval, root: Bool = true,
                         inFlight: Bool = false, resolves: Bool = true, record: UnconfirmedLocalPass? = nil) -> LocalPassConfirmation.Outcome {
        LocalPassConfirmation.outcome(for: record ?? self.record(), status: status, statusIsRootOwned: root,
                                      deliveryInFlight: inFlight, sitesResolve: resolves, now: now.addingTimeInterval(seconds))
    }

    private func report(_ revision: UInt64, after seconds: TimeInterval) -> FilterEnforcementStatus {
        status(revision, at: now.addingTimeInterval(seconds))
    }

    func testAPeekTheLiveFilterNeverReachedIsGivenBack() {
        XCTAssertEqual(outcome(report(912, after: 20), after: 20), .waiting)
        XCTAssertEqual(outcome(report(912, after: 50), after: 50), .giveBack)
        XCTAssertEqual(outcome(report(912, after: 700), after: 700), .giveBack, "also once its time has run out")
    }

    func testInDoubtTheUseIsKept() {
        XCTAssertEqual(outcome(nil, after: 60), .waiting, "no status: the filter was quit or the file removed")
        XCTAssertEqual(outcome(report(912, after: 5), after: 60), .waiting, "stale status")
        XCTAssertEqual(outcome(report(912, after: 40), after: 50), .waiting, "written before the wait was over")
        XCTAssertEqual(outcome(report(912, after: 60), after: 60, root: false), .waiting, "a file anyone could write")
        XCTAssertEqual(outcome(report(912, after: 60), after: 60, inFlight: true), .waiting, "may still arrive")
        XCTAssertEqual(outcome(report(0, after: 60), after: 60), .waiting, "a filter without a policy blocks nothing")
        XCTAssertEqual(outcome(nil, after: 25 * 3_600), .keepUse)
        XCTAssertEqual(outcome(report(915, after: 60), after: 60), .opened)
        XCTAssertEqual(outcome(report(940, after: 25 * 3_600), after: 25 * 3_600), .opened, "reopening the app a day later")
    }

    func testAPeekIsNotOpenBeforeRulesAndAddressesAreReady() {
        XCTAssertEqual(outcome(report(915, after: 2), after: 2, resolves: false), .applying)
        XCTAssertEqual(outcome(report(915, after: 60), after: 60, resolves: false), .applying, "the filter opened it: never given back")
        XCTAssertEqual(outcome(report(915, after: 301), after: 301, resolves: false), .keepUse)
        var installing = report(915, after: 2)
        installing.macFilterSettings = MacFilterSettingsStatus(isReady: false, planMode: "domainRules", appliedPolicyRevision: 914,
            requiredRetryGuardDomainCount: 0, coveredRetryGuardDomainCount: 0, coveredRetryGuardDomainSuffixes: [], correlatedAddressCount: 0)
        XCTAssertEqual(outcome(installing, after: 2), .applying)
    }

    func testOnlySitesNothingElseBlocksAreExpectedToLoad() {
        let open = policy(1, rules: [rule(["www.social.example", "news.example", "video.example"])])
        XCTAssertEqual(LocalPassConfirmation.openedSites([group], in: open, stillBlocked: ["news.example"]),
                       ["social.example", "video.example"])
        XCTAssertEqual(LocalPassConfirmation.openedSites([UUID()], in: open, stillBlocked: []), [])
    }

    func testRecordsSurviveQuitting() {
        let storage = InMemoryKeyValueLedger()
        var bonus = record()
        bonus.penaltyID = UUID()
        bonus.bonusCostMinutes = 2
        LocalPassConfirmation.save([bonus], to: storage)
        XCTAssertEqual(LocalPassConfirmation.load(from: storage), [bonus])
        LocalPassConfirmation.save([], to: storage)
        XCTAssertTrue(LocalPassConfirmation.load(from: storage).isEmpty)
    }

    func testGivingBackRestoresOneUseAndEndsThePass() {
        let start = peekAmnestyCutoff.addingTimeInterval(3_600)
        for kind in LocalPassKind.allCases {
            let ledger = LocalPassLedger(storage: InMemoryKeyValueLedger(), kind: kind)
            let earlier = LocalPass(kind: kind, ruleIDs: [UUID()], startedAt: start.addingTimeInterval(-600), endsAt: start.addingTimeInterval(-300), reason: "x")
            let pass = LocalPass(kind: kind, ruleIDs: [group], startedAt: start, endsAt: start.addingTimeInterval(300), reason: "x")
            ledger.start(earlier)
            let before = ledger.uses()
            ledger.start(pass)
            ledger.giveBack(pass)
            XCTAssertEqual(ledger.uses(), before, "\(kind)")
            XCTAssertFalse(ledger.activePasses().contains { $0.id == pass.id })
            ledger.giveBack(pass)
            XCTAssertEqual(ledger.uses(), before, "twice gives nothing more")
        }
    }

    func testAnUnconfirmedBonusCostCountsHereButIsNotSent() {
        final class Cloud: LockdownCloudTransport {
            var values: [String: Any] = [:]
            func set(_ data: Data, forKey key: String) { values[key] = data }
            func remove(_ key: String) { values[key] = nil }
            func synchronize() {}
        }
        let at = peekAmnestyCutoff.addingTimeInterval(3_600)
        let cloud = Cloud()
        let store = ICloudPeekPenaltyStore(ledger: InMemoryKeyValueLedger(), cloud: cloud)
        let cost = PeekPenalty(id: UUID(), startedAt: at, minutes: 2, expiresAt: at.addingTimeInterval(86_400), deviceID: UUID())
        store.unconfirmedIDs = [cost.id]
        store.record(cost, at: at, publish: false)
        XCTAssertEqual(store.reconcile(at: at).unexpired(at: at).map(\.id), [cost.id])
        XCTAssertTrue(cloud.values.keys.allSatisfy { !$0.contains(cost.id.uuidString) })
        store.unconfirmedIDs = []
        store.reconcile(at: at)
        XCTAssertTrue(cloud.values.keys.contains { $0.contains(cost.id.uuidString) })
        store.withdraw(cost.id, at: at)
        XCTAssertTrue(store.reconcile(at: at).unexpired(at: at).isEmpty)
    }

    // MARK: A filter left off

    private func off(_ change: (inout MacFilterOffRecovery.Observation) -> Void = { _ in }) -> MacFilterOffRecovery.Observation {
        var value = MacFilterOffRecovery.Observation(wantsEnabled: true, heartbeatIsFresh: false, reachedActive: false, preferenceEnabled: false)
        change(&value)
        return value
    }

    func testAFilterLeftOffIsStartedAgainWithGrowingPauses() {
        var recovery = MacFilterOffRecovery()
        var restarts: [Int] = []
        for second in stride(from: 0, through: 2_400, by: 5) where recovery.decide(off(), at: now.addingTimeInterval(Double(second))) == .restart {
            restarts.append(second)
        }
        XCTAssertEqual(restarts, [0, 60, 180, 480, 1_080, 1_680, 2_280], "never gives up, at most every ten minutes")
        XCTAssertEqual(recovery.decide(off { $0.heartbeatIsFresh = true }, at: now), .clear)
        XCTAssertEqual(recovery, MacFilterOffRecovery())
    }

    /// Every way the preference can be saved as disabled, and what follows.
    func testOnlyAnUnintendedOffIsUndone() {
        let cases: [(String, MacFilterOffRecovery.Observation, MacFilterOffRecovery.Action)] = [
            ("delivery step never followed by an enable", off(), .restart),
            ("enabled, but the filter never got ready", off { $0.preferenceEnabled = true }, .restart),
            ("owner's pause, removal, reset or safety latch", off { $0.wantsEnabled = false }, .clear),
            ("update or downgrade hold, or approval pending", off { $0.isHeldOrAwaitingApproval = true }, .none),
            ("delivery still under way", off { $0.transitionInProgress = true }, .none),
            ("save under way", off { $0.mutationInFlight = true }, .none),
            ("switched off in System Settings: 15 minute rule", off { $0.reachedActive = true }, .none),
            ("preference unreadable", off { $0.preferenceEnabled = nil }, .none)
        ]
        for (name, observation, expected) in cases {
            var recovery = MacFilterOffRecovery()
            XCTAssertEqual(recovery.decide(observation, at: now), expected, name)
        }
    }
}

/// The hosts helper's resolver logic, with a fake resolver and fake commands.
/// Nothing here runs a command or looks anything up.
final class HostsDNSReconcilerTests: XCTestCase {
    private typealias Command = HostsDNSReconciler.Command
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private final class Mac {
        var reconciler = HostsDNSReconciler()
        var answers: [String: Set<String>] = [:]
        var commands: [(at: Int, command: HostsDNSReconciler.Command)] = []
        var onRun: (HostsDNSReconciler.Command) -> Void = { _ in }
        var lookups = 0
        func restarts() -> [Int] { commands.filter { $0.command == .restartResolver }.map(\.at) }
        func run(from: Int, to: Int, start: Date) {
            for second in from...to {
                reconciler.step(at: start.addingTimeInterval(Double(second)),
                                resolve: { _ in self.lookups += 1; return self.answers },
                                run: { self.commands.append((second, $0)); self.onRun($0); return true })
            }
        }
    }

    func testNothingHappensWithoutAChange() {
        let mac = Mac()
        mac.reconciler.hostsChanged(from: ["a.example"], to: ["a.example"])
        mac.run(from: 0, to: 100, start: start)
        XCTAssertTrue(mac.commands.isEmpty)
        XCTAssertEqual(mac.lookups, 0)
    }

    func testAFlushThatWorksNeedsNoRestart() {
        let mac = Mac()
        mac.answers = ["a.example": ["127.0.0.1"]]
        mac.onRun = { if $0 == .hangUpResolver { mac.answers = ["a.example": ["93.184.216.34"]] } }
        mac.reconciler.hostsChanged(from: ["a.example"], to: [])
        mac.run(from: 0, to: 60, start: start)
        XCTAssertEqual(mac.commands.map(\.command), [.flushCache, .hangUpResolver])
        XCTAssertEqual(mac.reconciler.state, .settled)
    }

    /// The owner's Mac: flush and HUP changed nothing, a restart did.
    func testAStaleAnswerRestartsTheResolverOnce() {
        let mac = Mac()
        mac.answers = ["x.example": ["127.0.0.1"]]
        mac.onRun = { if $0 == .restartResolver { mac.answers = ["x.example": ["93.184.216.34"]] } }
        mac.reconciler.hostsChanged(from: ["x.example"], to: [])
        mac.run(from: 0, to: 1, start: start)
        XCTAssertEqual(mac.reconciler.state, .settling)
        XCTAssertEqual(mac.reconciler.wrongNames, ["x.example"])
        mac.run(from: 2, to: 60, start: start)
        XCTAssertEqual(mac.restarts(), [2])
        XCTAssertEqual(mac.reconciler.state, .settled)
    }

    func testIPv6LoopbackIsStaleToo() {
        let mac = Mac()
        mac.answers = ["x.example": ["::1"]]
        mac.reconciler.hostsChanged(from: ["x.example"], to: [])
        mac.run(from: 0, to: 2, start: start)
        XCTAssertEqual(mac.restarts(), [2])
    }

    func testAnAnswerThatStaysWrongIsReportedNotLooped() {
        let mac = Mac()
        mac.answers = ["x.example": ["127.0.0.1"]]
        mac.reconciler.hostsChanged(from: ["x.example"], to: [])
        mac.run(from: 0, to: 1_000, start: start)
        XCTAssertEqual(mac.restarts(), [2])
        XCTAssertEqual(mac.reconciler.state, .failed)
        XCTAssertEqual(mac.reconciler.wrongNames, ["x.example"])
        XCTAssertLessThan(mac.lookups, 60, "looked at again only every 30 s")
        mac.answers = ["x.example": ["93.184.216.34"]]
        mac.run(from: 1_001, to: 1_040, start: start)
        XCTAssertEqual(mac.reconciler.state, .settled)
    }

    func testABurstOfChangesSharesARestartAndRestartsKeepTheirDistance() {
        let mac = Mac()
        mac.answers = ["a.example": ["127.0.0.1"], "b.example": ["127.0.0.1"]]
        mac.reconciler.hostsChanged(from: ["a.example", "b.example"], to: ["b.example"])
        mac.reconciler.hostsChanged(from: ["b.example"], to: [])
        mac.onRun = { if $0 == .restartResolver { mac.answers = [:]; mac.answers["a.example"] = ["93.184.216.34"] } }
        mac.run(from: 0, to: 5, start: start)
        XCTAssertEqual(mac.restarts(), [2])
        // Blocked again, then opened again, seconds later.
        mac.reconciler.hostsChanged(from: [], to: ["a.example"])
        mac.reconciler.hostsChanged(from: ["a.example"], to: [])
        mac.answers = ["a.example": ["127.0.0.1"]]
        mac.run(from: 6, to: 60, start: start)
        XCTAssertEqual(mac.restarts(), [2, 32])
    }

    func testABlockedNameThatStillAnswersTheRealAddressIsRefreshed() {
        let mac = Mac()
        mac.answers = ["a.example": ["93.184.216.34"]]
        mac.onRun = { if $0 == .restartResolver { mac.answers = ["a.example": ["127.0.0.1"]] } }
        mac.reconciler.hostsChanged(from: [], to: ["a.example"])
        mac.run(from: 0, to: 10, start: start)
        XCTAssertEqual(mac.restarts(), [2])
        XCTAssertEqual(mac.reconciler.state, .settled)
    }

    func testOfflineNeverRestartsAndSilenceAfterARestartIsReported() {
        let offline = Mac()
        offline.reconciler.hostsChanged(from: ["a.example"], to: [])
        offline.run(from: 0, to: 60, start: start)
        XCTAssertTrue(offline.restarts().isEmpty)
        XCTAssertEqual(offline.reconciler.state, .settled)

        let silent = Mac()
        silent.answers = ["a.example": ["127.0.0.1"]]
        silent.onRun = { if $0 == .restartResolver { silent.answers = [:] } }
        silent.reconciler.hostsChanged(from: ["a.example"], to: [])
        silent.run(from: 0, to: 11, start: start)
        XCTAssertEqual(silent.reconciler.state, .settling)
        silent.run(from: 12, to: 20, start: start)
        XCTAssertEqual(silent.reconciler.state, .resolverSilent)
        XCTAssertEqual(silent.restarts().count, 1)
    }

    func testAnswersLeftByAnOlderHelperAreClearedOnLaunchOnlyIfWrong() {
        let clean = Mac()
        clean.answers = ["a.example": ["93.184.216.34"]]
        clean.reconciler.verifyReleased(["a.example"])
        clean.run(from: 0, to: 10, start: start)
        XCTAssertTrue(clean.commands.isEmpty)
        XCTAssertEqual(clean.reconciler.state, .settled)

        let stale = Mac()
        stale.answers = ["a.example": ["127.0.0.1"]]
        stale.onRun = { if $0 == .restartResolver { stale.answers = ["a.example": ["93.184.216.34"]] } }
        stale.reconciler.verifyReleased(["a.example"])
        stale.run(from: 0, to: 10, start: start)
        XCTAssertEqual(stale.commands.map(\.command), [.flushCache, .hangUpResolver, .restartResolver])
        XCTAssertEqual(stale.reconciler.state, .settled)
    }

    func testManagedNamesAreReadOnlyFromHoldfastsOwnBlock() {
        let hosts = "127.0.0.1 localhost\n127.0.0.1 mine.example\n" + BlockPageHostPolicy.markerBegin
            + "\n127.0.0.1 a.example\n127.0.0.1 www.a.example\n" + BlockPageHostPolicy.markerEnd + "\n::1 other.example\n"
        XCTAssertEqual(BlockPageHostPolicy.managedDomains(in: hosts), ["a.example", "www.a.example"])
    }

    func testAnOutdatedHelperIsNamedWithItsUpdateCommand() throws {
        let status = BlockPageHelperStatus(processIdentifier: 1, startedAt: start, dns: .settled, wrongNames: [])
        XCTAssertNil(BlockPageHelperStatus.problem(BlockPageHelperStatus.assess(isInstalled: false, status: nil)))
        XCTAssertNil(BlockPageHelperStatus.problem(BlockPageHelperStatus.assess(isInstalled: true, status: status)))
        let outdated = try XCTUnwrap(BlockPageHelperStatus.problem(BlockPageHelperStatus.assess(isInstalled: true, status: nil)))
        XCTAssertTrue(outdated.contains("update-block-page-helper.sh"))
        var failed = status
        failed.dns = .failed
        failed.wrongNames = ["x.example"]
        XCTAssertTrue(try XCTUnwrap(BlockPageHelperStatus.problem(.current(failed))).contains("x.example"))
    }
}
