import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class CloudLockdownTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private final class Transport: LockdownCloudTransport {
        var values: [String: Any] = [:]
        var writes = 0
        func set(_ data: Data, forKey key: String) { values[key] = data; writes += 1 }
        func remove(_ key: String) { values.removeValue(forKey: key) }
        func synchronize() {}
    }
    private func defaults() -> UserDefaults {
        let name = "lockdown-sync-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }
    private func session() -> CloudLockdownSession {
        CloudLockdownSession(id: UUID(), rules: [CloudRulePreference(name: "News", domains: [
            CloudDomainPreference(domain: "example.com", category: "other", source: "user")
        ])], startedAt: now, endsAt: now.addingTimeInterval(3_600),
           exitPolicy: CloudLockdownExitPolicy(severity: "repeatedConfirmations", unlockDelayDays: 3, passageWordCount: 80),
           earlyExitPassage: "saved passage")
    }

    func testSecondDeviceReceivesIdenticalTargetsDeadlineAndExitPolicy() throws {
        let cloud = Transport()
        let first = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        let second = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        let session = session()
        try first.reconcile(localSessions: [session], at: now)
        XCTAssertEqual(try second.reconcile(localSessions: [], at: now).active(at: now), [session])
    }

    func testConcurrentOfflineStartsAreAdditiveAfterDelivery() throws {
        let cloudA = Transport(), cloudB = Transport()
        let a = ICloudLockdownStore(defaults: defaults(), cloud: cloudA)
        let b = ICloudLockdownStore(defaults: defaults(), cloud: cloudB)
        let first = session(), second = session()
        try a.reconcile(localSessions: [first], at: now)
        try b.reconcile(localSessions: [second], at: now)
        let delivered = cloudA.values.merging(cloudB.values) { first, _ in first }
        cloudA.values = delivered; cloudB.values = delivered
        XCTAssertEqual(Set(try a.reconcile(localSessions: [], at: now).active(at: now).map(\.id)), [first.id, second.id])
        XCTAssertEqual(Set(try b.reconcile(localSessions: [], at: now).active(at: now).map(\.id)), [first.id, second.id])
    }

    func testEmptyCloudAndAppRestartDoNotEndLocalCommitment() throws {
        let cloud = Transport(), disk = defaults(), held = session()
        try ICloudLockdownStore(defaults: disk, cloud: cloud).reconcile(localSessions: [held], at: now)
        cloud.values = [:]
        let restarted = ICloudLockdownStore(defaults: disk, cloud: cloud)
        XCTAssertEqual(try restarted.reconcile(localSessions: [], at: now).active(at: now), [held])
    }

    func testCancellationArrivingBeforeSessionPreventsResurrection() throws {
        let cloud = Transport(), held = session()
        let a = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        try a.recordAuthorizedCancellation(id: held.id, endsAt: held.endsAt)
        try a.reconcile(localSessions: [], at: now)
        let b = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        XCTAssertTrue(try b.reconcile(localSessions: [held], at: now).active(at: now).isEmpty)
        XCTAssertTrue(try a.reconcile(localSessions: [held], at: now).active(at: now).isEmpty)
    }

    func testCancellationReleasesOnlySelectedSession() throws {
        let cloud = Transport()
        let first = session(), second = session()
        // A new receiving replica must not require the origin's local state.
        let origin = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        try origin.reconcile(localSessions: [first, second], at: now)
        try origin.recordAuthorizedCancellation(id: first.id, endsAt: first.endsAt)
        try origin.reconcile(localSessions: [second], at: now)
        let receiver = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        XCTAssertEqual(try receiver.reconcile(localSessions: [], at: now).active(at: now), [second])
    }

    func testStaleOfflineDeviceCannotUndoDeliveredCancellation() throws {
        let cloud = Transport(), stale = Transport(), held = session()
        let origin = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        try origin.reconcile(localSessions: [held], at: now)
        stale.values = cloud.values
        let offline = ICloudLockdownStore(defaults: defaults(), cloud: stale)
        try offline.reconcile(localSessions: [], at: now)
        try origin.recordAuthorizedCancellation(id: held.id, endsAt: held.endsAt)
        try origin.reconcile(localSessions: [], at: now)
        cloud.values.merge(stale.values) { current, _ in current }
        stale.values = cloud.values
        XCTAssertTrue(try offline.reconcile(localSessions: [held], at: now).active(at: now).isEmpty)
    }

    func testLegacyPreferencesWriteDoesNotRemoveSessionKeys() throws {
        let cloud = Transport(), held = session()
        let origin = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        try origin.reconcile(localSessions: [held], at: now)
        cloud.values[ICloudPreferencesStore.documentKey] = try JSONEncoder().encode(CloudPreferencesDocument())
        XCTAssertEqual(try origin.reconcile(localSessions: [], at: now).active(at: now), [held])
    }

    func testRepeatedReconcileDoesNotWriteOrGenerateNotificationLoop() throws {
        let cloud = Transport(), held = session()
        let store = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        try store.reconcile(localSessions: [held], at: now)
        let writes = cloud.writes
        for _ in 0..<10 { try store.reconcile(localSessions: [held], at: now) }
        XCTAssertEqual(cloud.writes, writes)
    }

    func testExpiredSessionCannotBeReimportedAndTombstoneIsEventuallyPruned() throws {
        let cloud = Transport(), held = session()
        let store = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        try store.reconcile(localSessions: [held], at: now)
        try store.recordAuthorizedCancellation(id: held.id, endsAt: held.endsAt)
        XCTAssertTrue(try store.reconcile(localSessions: [held], at: held.endsAt).active(at: held.endsAt).isEmpty)
        let later = held.endsAt.addingTimeInterval(86_401)
        let replica = try store.reconcile(localSessions: [held], at: later)
        XCTAssertTrue(replica.sessions.isEmpty)
        XCTAssertTrue(replica.cancellations.isEmpty)
        XCTAssertTrue(cloud.values.isEmpty)
    }

    func testQuotaRetainsOutboxAndStillAppliesReceivedCommitment() throws {
        let cloud = Transport(), held = session()
        cloud.values["other-large-document"] = Data(repeating: 0, count: 1_000_000)
        let store = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        XCTAssertEqual(try store.reconcile(localSessions: [held], at: now).active(at: now), [held])
        XCTAssertNotNil(store.pendingMessage)
        XCTAssertEqual(try store.load().active(at: now), [held])
        cloud.values = [:]
        try store.reconcile(localSessions: [], at: now)
        XCTAssertNil(store.pendingMessage)
        XCTAssertNotNil(cloud.values[ICloudLockdownStore.sessionPrefix + held.id.uuidString])
    }

    func testSnapshotCannotBeReplacedByLaterLocalRuleProjection() throws {
        let cloud = Transport(), held = session()
        let store = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        try store.reconcile(localSessions: [held], at: now)
        var edited = held
        edited.rules = []; edited.endsAt = now.addingTimeInterval(1)
        XCTAssertEqual(try store.reconcile(localSessions: [edited], at: now).active(at: now), [held])
    }

    func testExpiredKeysArePrunedBeforeQuotaCheck() throws {
        let cloud = Transport(), held = session()
        for _ in 0..<1_000 {
            var expired = session()
            expired.endsAt = now
            cloud.values[ICloudLockdownStore.sessionPrefix + expired.id.uuidString] = try JSONEncoder().encode(expired)
        }
        let store = ICloudLockdownStore(defaults: defaults(), cloud: cloud)
        XCTAssertEqual(try store.reconcile(localSessions: [held], at: now).active(at: now), [held])
        XCTAssertNil(store.pendingMessage)
        XCTAssertEqual(cloud.values.count, 1)
    }

    /// Audit round 2, finding 1: a cancellation added to the old plist copy of
    /// the replica while the app was quit must not end the session, and must
    /// not be flushed to iCloud for other devices to obey.
    func testForgedPlistCancellationIsNotImportedIntoProtectedReplica() throws {
        let cloud = Transport(), plist = defaults(), held = session()
        var forged = CloudLockdownReplica()
        forged.sessions[held.id] = held
        forged.cancellations[held.id] = CloudLockdownCancellation(sessionID: held.id, endsAt: held.endsAt)
        plist.set(try JSONEncoder().encode(forged), forKey: ICloudLockdownStore.cacheKey)
        let ledger = InMemoryKeyValueLedger()
        let store = ICloudLockdownStore(ledger: ledger, legacyDefaults: plist, cloud: cloud)
        let replica = try store.reconcile(localSessions: [], at: now)
        XCTAssertEqual(replica.active(at: now).map(\.id), [held.id])
        XCTAssertNil(cloud.values[ICloudLockdownStore.cancellationPrefix + held.id.uuidString])
        XCTAssertNil(plist.data(forKey: ICloudLockdownStore.cacheKey))
        // A later plist edit has no effect either: the plist is no longer read.
        plist.set(try JSONEncoder().encode(forged), forKey: ICloudLockdownStore.cacheKey)
        let relaunched = ICloudLockdownStore(ledger: ledger, legacyDefaults: nil, cloud: cloud)
        XCTAssertEqual(try relaunched.reconcile(localSessions: [], at: now).active(at: now).map(\.id), [held.id])
    }

    func testProtectedReplicaStillAcceptsOwnAndCloudCancellations() throws {
        let cloud = Transport(), ledger = InMemoryKeyValueLedger()
        let mine = session(), theirs = session()
        let store = ICloudLockdownStore(ledger: ledger, legacyDefaults: defaults(), cloud: cloud)
        try store.reconcile(localSessions: [mine, theirs], at: now)
        try store.recordAuthorizedCancellation(id: mine.id, endsAt: mine.endsAt)
        cloud.values[ICloudLockdownStore.cancellationPrefix + theirs.id.uuidString] =
            try JSONEncoder().encode(CloudLockdownCancellation(sessionID: theirs.id, endsAt: theirs.endsAt))
        XCTAssertEqual(try store.reconcile(localSessions: [], at: now).active(at: now), [])
    }

    func testLegacyPlistSessionsCarryOverToProtectedReplica() throws {
        let cloud = Transport(), plist = defaults(), held = session()
        try ICloudLockdownStore(defaults: plist, cloud: Transport()).reconcile(localSessions: [held], at: now)
        let store = ICloudLockdownStore(ledger: InMemoryKeyValueLedger(), legacyDefaults: plist, cloud: cloud)
        XCTAssertEqual(try store.reconcile(localSessions: [], at: now).active(at: now), [held])
    }

    // MARK: - One rule set for iPhone and Mac

    func testBothHostsOfferExactlyTheSameDurationsIncludingThirtyDays() {
        XCTAssertEqual(LockdownSessionRules.durationHours(for: .macOS), [1, 4, 12, 24, 72, 168, 720])
        XCTAssertEqual(LockdownSessionRules.durationHours(for: .iOS), [1, 4, 12, 24, 72, 168, 720])
        for platform in [LockdownSessionRules.Platform.iOS, .macOS] {
            let options = LockdownSessionRules.snapshotOptions(for: platform)
            XCTAssertEqual(options["locks"] as? [String], ["passage", "delay", "checkpoints"])
            XCTAssertEqual(options["hours"] as? [Int], LockdownSessionRules.durationHours(for: platform))
        }
    }

    func testEveryExitLockIsAcceptedOnBothHostsAndSavedExactly() throws {
        for platform in [LockdownSessionRules.Platform.iOS, .macOS] {
            let passage = try LockdownSessionRules.validate(hours: 24,
                lock: ["kind": "passage", "words": 120, "delayDays": 9], platform: platform).get()
            XCTAssertEqual(passage.exitPolicy, CloudLockdownExitPolicy(severity: "passageOnly", unlockDelayDays: 0, passageWordCount: 120))
            let delay = try LockdownSessionRules.validate(hours: 168,
                lock: ["kind": "delay", "words": 20, "delayDays": 30], platform: platform).get()
            XCTAssertEqual(delay.exitPolicy, CloudLockdownExitPolicy(severity: "delayed", unlockDelayDays: 30, passageWordCount: 20))
            XCTAssertEqual(delay.duration, 7 * 86_400)
            let checkpoints = try LockdownSessionRules.validate(hours: 72,
                lock: ["kind": "checkpoints", "words": 300, "delayDays": 2], platform: platform).get()
            XCTAssertEqual(checkpoints.exitPolicy.severity, "repeatedConfirmations")
            XCTAssertEqual(checkpoints.exitPolicy.unlockDelayDays, 2)
            // No lock: the 80-word passage both hosts used before.
            let none = try LockdownSessionRules.validate(hours: 1, lock: nil, platform: platform).get()
            XCTAssertEqual(none.exitPolicy, CloudLockdownExitPolicy())
            XCTAssertEqual(try LockdownSessionRules.validate(hours: 1, lock: NSNull(), platform: platform).get().exitPolicy,
                           CloudLockdownExitPolicy())
            for policy in [passage, delay, checkpoints, none].map(\.exitPolicy) {
                XCTAssertTrue(LockdownSessionRules.isOffered(policy))
            }
        }
    }

    func testHostRefusesAnythingOutsideTheRuleSet() {
        func problem(_ hours: Int, _ lock: Any?, _ platform: LockdownSessionRules.Platform) -> LockdownSessionRules.Problem? {
            if case let .failure(problem) = LockdownSessionRules.validate(hours: hours, lock: lock, platform: platform) { return problem }
            return nil
        }
        XCTAssertNil(problem(720, nil, .iOS), "The iPhone chains a 30-day lockdown's monitor")
        XCTAssertNil(problem(720, nil, .macOS))
        for hours in [0, 2, 169, 721, -1] {
            XCTAssertEqual(problem(hours, nil, .macOS), .duration)
            XCTAssertEqual(problem(hours, nil, .iOS), .duration)
        }
        let bad: [Any] = [
            ["kind": "none", "words": 80, "delayDays": 0],
            ["kind": "inherited", "words": 80, "delayDays": 0],
            ["kind": "delay", "words": 19, "delayDays": 1],
            ["kind": "delay", "words": 301, "delayDays": 1],
            ["kind": "delay", "words": 80, "delayDays": 31],
            ["kind": "delay", "words": 80, "delayDays": -1],
            ["kind": "delay", "words": 80],
            ["kind": "passage", "words": 80.5, "delayDays": 0],
            ["kind": "passage", "words": true, "delayDays": 0],
            ["kind": "passage", "words": "80", "delayDays": 0],
            "passage", 3
        ]
        for lock in bad {
            XCTAssertEqual(problem(24, lock, .iOS), .lock, "\(lock)")
            XCTAssertEqual(problem(24, lock, .macOS), .lock, "\(lock)")
        }
        XCTAssertFalse(LockdownSessionRules.isOffered(CloudLockdownExitPolicy(severity: "none")))
        XCTAssertFalse(LockdownSessionRules.isOffered(CloudLockdownExitPolicy(passageWordCount: 10)))
        XCTAssertFalse(LockdownSessionRules.isOffered(CloudLockdownExitPolicy(confirmationWindowHours: 48)))
        XCTAssertFalse(LockdownSessionRules.isOffered(CloudLockdownExitPolicy(editWindowHours: 72)))
        XCTAssertFalse(LockdownSessionRules.isOffered(CloudLockdownExitPolicy(severity: "passageOnly", unlockDelayDays: 3)))
    }

    // MARK: - Payloads written by older builds

    /// Exactly what builds before the shared rule set wrote to iCloud for an
    /// iPhone-started lockdown: the fixed 80-word passage policy.
    func testOldIPhoneSessionPayloadStillDecodesAtFullStrength() throws {
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","rules":[],"startedAt":\(now.timeIntervalSinceReferenceDate),
         "endsAt":\(now.timeIntervalSinceReferenceDate + 604_800),
         "exitPolicy":{"severity":"passageOnly","unlockDelayDays":0,"passageWordCount":80,"confirmationWindowHours":24,"editWindowHours":1},
         "earlyExitPassage":"one two three"}
        """
        let session = try JSONDecoder().decode(CloudLockdownSession.self, from: Data(json.utf8))
        XCTAssertEqual(session.id, id)
        XCTAssertEqual(session.exitPolicy, CloudLockdownExitPolicy())
        XCTAssertEqual(session.endsAt, now.addingTimeInterval(604_800))
        XCTAssertEqual(session.earlyExitPassage, "one two three")
    }

    /// A Mac-started 30-day lockdown with a wait, as older Macs wrote it.
    func testOldMacSessionPayloadKeepsItsWaitAndLength() throws {
        let json = """
        {"id":"\(UUID().uuidString)","rules":[],"startedAt":\(now.timeIntervalSinceReferenceDate),
         "endsAt":\(now.timeIntervalSinceReferenceDate + 30 * 86_400),
         "exitPolicy":{"severity":"delayed","unlockDelayDays":5,"passageWordCount":200,"confirmationWindowHours":24,"editWindowHours":1},
         "earlyExitPassage":"a b"}
        """
        let session = try JSONDecoder().decode(CloudLockdownSession.self, from: Data(json.utf8))
        XCTAssertEqual(session.exitPolicy.severity, "delayed")
        XCTAssertEqual(session.exitPolicy.unlockDelayDays, 5)
        XCTAssertEqual(session.exitPolicy.passageWordCount, 200)
        XCTAssertEqual(session.endsAt.timeIntervalSince(session.startedAt), 30 * 86_400)
    }

    /// A lockdown started under the new rules travels to an older build as
    /// the same keys it already reads: no new field it could drop.
    func testNewSessionEncodesOnlyTheKeysOlderBuildsRead() throws {
        let choice = try LockdownSessionRules.validate(hours: 72,
            lock: ["kind": "checkpoints", "words": 60, "delayDays": 3], platform: .iOS).get()
        let session = CloudLockdownSession(id: UUID(), rules: [], startedAt: now, endsAt: now.addingTimeInterval(choice.duration),
            exitPolicy: choice.exitPolicy, earlyExitPassage: "x")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "rules", "startedAt", "endsAt", "exitPolicy", "earlyExitPassage"])
        XCTAssertEqual(Set((object["exitPolicy"] as? [String: Any] ?? [:]).keys),
                       ["severity", "unlockDelayDays", "passageWordCount", "confirmationWindowHours", "editWindowHours"])
    }
}
