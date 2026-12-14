import DeviceActivity
import XCTest
@testable import Holdfast

final class TimedLockdownSessionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testSharedMacExitPolicyRetainsDelayAndCheckpointsOnIOS() throws {
        let session = TimedLockdownSession(rules: [BlockingRule()], startedAt: now, endsAt: now.addingTimeInterval(604_800),
            earlyExitPassage: "saved passage", sharedExitPolicy: CloudLockdownExitPolicy(
                severity: "repeatedConfirmations", unlockDelayDays: 3, passageWordCount: 120))
        let decoded = try JSONDecoder().decode(TimedLockdownSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded.exitConfiguration.unlockDelayDays, 3)
        XCTAssertTrue(decoded.exitConfiguration.repeatConfirmations)
        guard case .waiting = Lockdown.phase(of: UnlockProcess(startedAt: now), configuration: decoded.exitConfiguration, at: now) else {
            return XCTFail("Import must not allow immediate passage-only exit")
        }
    }

    func testScreenTimeResetRespectsImportedSessionWait() {
        var session = TimedLockdownSession(rules: [], startedAt: now, endsAt: now.addingTimeInterval(604_800),
                                          earlyExitPassage: "saved passage")
        XCTAssertEqual(ScreenTimeResetGate.requirement(for: [ScreenTimeResetGate.hold(for: session)]), .passage(wordCount: 80))
        for severity in ["delayed", "repeatedConfirmations"] {
            session.sharedExitPolicy = CloudLockdownExitPolicy(severity: severity, unlockDelayDays: 3, passageWordCount: 120)
            let hold = ScreenTimeResetGate.hold(for: session)
            XCTAssertEqual(hold.passageWordCount, 120)
            guard case .unlockFirst = ScreenTimeResetGate.requirement(for: [hold]) else {
                return XCTFail("Reset must not skip the saved exit wait")
            }
        }
    }

    func testLegacySessionStillUsesPassageOnlyExit() throws {
        let session = TimedLockdownSession(rules: [], startedAt: now, endsAt: now.addingTimeInterval(3600), earlyExitPassage: "a")
        XCTAssertEqual(session.exitConfiguration.passageWordCount, 80)
        guard case .unlocked = Lockdown.phase(of: UnlockProcess(startedAt: now), configuration: session.exitConfiguration, at: now) else {
            return XCTFail("Legacy exit should not acquire a new waiting period")
        }
    }

    func testDisabledUnscheduledRuleSnapshotSurvivesRoundTrip() throws {
        var rule = BlockingRule()
        rule.isEnabled = false
        rule.windows = []
        rule.classifiedDomains = [ClassifiedDomain(domain: "x.com", category: .social, source: .user)]
        let session = TimedLockdownSession(rules: [rule], startedAt: now, endsAt: now.addingTimeInterval(3_600), earlyExitPassage: "passage")
        let decoded = try JSONDecoder().decode(TimedLockdownSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded, session)
        XCTAssertEqual(TimedLockdownSession.expirations([decoded], at: now)[rule.id], session.endsAt)
        XCTAssertTrue(decoded.isActive(at: now))
        XCTAssertFalse(decoded.isActive(at: session.endsAt))
    }

    func testOverlappingSessionsKeepLatestEndAndIndependentShieldStores() {
        let rule = BlockingRule()
        let first = TimedLockdownSession(rules: [rule], startedAt: now, endsAt: now.addingTimeInterval(3_600), earlyExitPassage: "a")
        let second = TimedLockdownSession(rules: [rule], startedAt: now, endsAt: now.addingTimeInterval(7_200), earlyExitPassage: "b")
        XCTAssertNotEqual(first.storeName(for: rule.id), second.storeName(for: rule.id))
        XCTAssertEqual(TimedLockdownSession.expirations([first, second], at: first.endsAt)[rule.id], second.endsAt)
        XCTAssertTrue(TimedLockdownSession.expirations([first, second], at: second.endsAt).isEmpty)
    }

    func testMonitorRoundTripHasSessionIdentityNotRuleIdentity() {
        let descriptor = MonitorDescriptor.lockdown(sessionID: UUID())
        XCTAssertEqual(MonitorDescriptor.parse(descriptor.activityName), descriptor)
        XCTAssertNil(descriptor.ruleID)
        XCTAssertNil(MonitorDescriptor.parse(DeviceActivityName("ed.l.invalid")))
    }

    func testCoarseMonitorEnclosesExactDeadlineWithoutChangingIt() {
        let start = now.addingTimeInterval(127)
        let end = start.addingTimeInterval(3_600)
        let session = TimedLockdownSession(rules: [], startedAt: start, endsAt: end, earlyExitPassage: "a")
        XCTAssertLessThanOrEqual(session.monitoringInterval.start, start)
        XCTAssertGreaterThanOrEqual(session.monitoringInterval.end, end)
        XCTAssertLessThan(session.monitoringInterval.end.timeIntervalSince(end), 900)
        XCTAssertFalse(session.isActive(at: end))
        XCTAssertTrue(session.isActive(at: end.addingTimeInterval(-1)))
    }

    func testStoreBudgetIncludesSnapshotsAndCurrentTargetsButNotExpiredSessions() {
        let rules = (0..<10).map { _ in BlockingRule() }
        let session = TimedLockdownSession(rules: rules, startedAt: now, endsAt: now.addingTimeInterval(3_600), earlyExitPassage: "a")
        XCTAssertEqual(RuleScheduler.estimatedStoreCount(rules: rules, sessions: [session], at: now), 31)
        XCTAssertEqual(RuleScheduler.estimatedStoreCount(rules: rules, sessions: [session], at: session.endsAt), 11)
    }

    // MARK: - Exit locks chosen on the iPhone

    func testPassageLockReleasesOnTheFirstCorrectPassage() {
        let session = TimedLockdownSession(rules: [], startedAt: now, endsAt: now.addingTimeInterval(3_600),
            earlyExitPassage: "a", sharedExitPolicy: CloudLockdownExitPolicy(passageWordCount: 20))
        XCTAssertTrue(session.advancingExit(nil, at: now).releases)
    }

    func testLegacySessionWithoutPolicyStillReleasesOnItsPassage() {
        let session = TimedLockdownSession(rules: [], startedAt: now, endsAt: now.addingTimeInterval(3_600), earlyExitPassage: "a")
        XCTAssertTrue(session.advancingExit(nil, at: now).releases)
    }

    func testDelayLockRecordsTheRequestAndReleasesOnlyAfterTheWait() {
        let session = TimedLockdownSession(rules: [], startedAt: now, endsAt: now.addingTimeInterval(7 * 86_400),
            earlyExitPassage: "a", sharedExitPolicy: CloudLockdownExitPolicy(severity: "delayed", unlockDelayDays: 2))
        let first = session.advancingExit(nil, at: now)
        XCTAssertFalse(first.releases)
        XCTAssertEqual(first.process?.startedAt, now)
        // Typing again early neither releases nor restarts the wait.
        let again = session.advancingExit(first.process, at: now.addingTimeInterval(86_400))
        XCTAssertFalse(again.releases)
        XCTAssertEqual(again.process, first.process)
        XCTAssertTrue(session.advancingExit(again.process, at: now.addingTimeInterval(2 * 86_400)).releases)
    }

    func testCheckpointLockNeedsEveryCheckpointAndCancelsWhenOneIsMissed() {
        let session = TimedLockdownSession(rules: [], startedAt: now, endsAt: now.addingTimeInterval(7 * 86_400),
            earlyExitPassage: "a", sharedExitPolicy: CloudLockdownExitPolicy(severity: "repeatedConfirmations", unlockDelayDays: 2))
        var step = session.advancingExit(nil, at: now)
        XCTAssertFalse(step.releases)
        step = session.advancingExit(step.process, at: now.addingTimeInterval(86_400 + 60))
        XCTAssertFalse(step.releases, "One of two checkpoints is not enough")
        step = session.advancingExit(step.process, at: now.addingTimeInterval(2 * 86_400 + 60))
        XCTAssertTrue(step.releases)

        // Missing the second checkpoint's window starts over from the beginning.
        var missed = session.advancingExit(nil, at: now)
        missed = session.advancingExit(missed.process, at: now.addingTimeInterval(86_400 + 60))
        let late = now.addingTimeInterval(3 * 86_400 + 60)
        let restarted = session.advancingExit(missed.process, at: late)
        XCTAssertFalse(restarted.releases)
        XCTAssertEqual(restarted.process?.startedAt, late)
    }

    /// A session saved on the phone by an older build: no `sharedExitPolicy`
    /// key at all. It decodes and keeps the 80-word passage exit.
    func testLocalSessionSavedByOlderBuildStillDecodes() throws {
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","rules":[],"startedAt":\(now.timeIntervalSinceReferenceDate),
         "endsAt":\(now.timeIntervalSinceReferenceDate + 168 * 3_600),"earlyExitPassage":"old eighty words"}
        """
        let session = try JSONDecoder().decode(TimedLockdownSession.self, from: Data(json.utf8))
        XCTAssertEqual(session.id, id)
        XCTAssertNil(session.sharedExitPolicy)
        XCTAssertEqual(session.exitConfiguration.passageWordCount, 80)
        XCTAssertFalse(session.exitConfiguration.repeatConfirmations)
        XCTAssertEqual(session.exitConfiguration.unlockDelayDays, 0)
        XCTAssertEqual(session.endsAt, now.addingTimeInterval(168 * 3_600))
    }

    func testNewIPhoneSessionKeepsItsChosenLockThroughSaveAndScreenTimeReset() throws {
        let choice = try LockdownSessionRules.validate(hours: 72,
            lock: ["kind": "delay", "words": 150, "delayDays": 1], platform: .iOS).get()
        let session = TimedLockdownSession(rules: [], startedAt: now, endsAt: now.addingTimeInterval(choice.duration),
            earlyExitPassage: CommitmentPassage.generate(wordCount: choice.exitPolicy.passageWordCount),
            sharedExitPolicy: choice.exitPolicy)
        let decoded = try JSONDecoder().decode(TimedLockdownSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded.sharedExitPolicy, choice.exitPolicy)
        XCTAssertGreaterThanOrEqual(decoded.earlyExitPassage.split(separator: " ").count, 150)
        guard case .unlockFirst = ScreenTimeResetGate.requirement(for: [ScreenTimeResetGate.hold(for: decoded)]) else {
            return XCTFail("Clearing Screen Time must not skip the chosen wait")
        }
    }
}
