import XCTest

final class ClockTamperGuardTests: XCTestCase {
    private let boot = "boot-A"
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    override func tearDown() {
        ClockTamperGuard.shared.setOffsetForTesting(0)
        super.tearDown()
    }

    func testFastWallClockCannotPruneLockdownBeforeTrustedDeadline() {
        let wall = Date()
        ClockTamperGuard.shared.setOffsetForTesting(-7_200)
        let session = DesktopLockdownSessionGate.makeSession(ruleIDs: [UUID()], duration: 3_600,
            lockdown: DesktopLockdownPolicy(severity: "delayed", unlockDelayDays: 1, passageWordCount: 40,
                confirmationWindowHours: 24, editWindowHours: 24, allowsTimeExtensions: false,
                maximumTimeExtensionHours: 1), at: wall.addingTimeInterval(-7_200))
        XCTAssertFalse(session.isActive(at: wall))
        XCTAssertEqual(DesktopLockdownSessionGate.unexpired([session]), [session])
        XCTAssertTrue(DesktopLockdownSessionGate.unexpired([session], at: session.endsAt).isEmpty)
    }

    func testSameBootTracksContinuousClock() {
        let first = TrustedClock.evaluate(wall: start, clock: reading(100), anchor: nil)
        let later = TrustedClock.evaluate(
            wall: start.addingTimeInterval(3_600),
            clock: reading(3_700),
            anchor: first.anchor
        )
        XCTAssertFalse(later.tampered)
        XCTAssertEqual(later.trustedNow, start.addingTimeInterval(3_600))
    }

    func testForwardJumpWithinBootIsDetected() {
        let first = TrustedClock.evaluate(wall: start, clock: reading(100), anchor: nil)
        let jumped = TrustedClock.evaluate(
            wall: start.addingTimeInterval(10 * 3_600),
            clock: reading(160),
            anchor: first.anchor
        )
        XCTAssertTrue(jumped.tampered)
        XCTAssertEqual(jumped.trustedNow, start.addingTimeInterval(60))
    }

    func testSmallStepsCannotWalkTheClock() {
        var anchor = TrustedClock.evaluate(wall: start, clock: reading(0), anchor: nil).anchor
        var wall = start
        var tampered = false
        for step in 1...10 {
            wall = wall.addingTimeInterval(100)   // each step inside tolerance
            let evaluation = TrustedClock.evaluate(wall: wall, clock: reading(TimeInterval(step)), anchor: anchor)
            anchor = evaluation.anchor
            tampered = tampered || evaluation.tampered
        }
        XCTAssertTrue(tampered, "The anchor never moves within a boot, so steps accumulate")
    }

    func testBackwardMoveAcrossRebootIsDetected() {
        let first = TrustedClock.evaluate(wall: start, clock: reading(100), anchor: nil)
        let afterReboot = TrustedClock.evaluate(
            wall: start.addingTimeInterval(-86_400),
            clock: SystemClockReading(bootIdentifier: "boot-B", continuousUptime: 30),
            anchor: first.anchor
        )
        XCTAssertTrue(afterReboot.tampered)
        // The lower bound: last trusted time plus this boot's 30 s of uptime.
        XCTAssertEqual(afterReboot.trustedNow, start.addingTimeInterval(30))
    }

    func testTamperedEvaluationEnforcesUnionOfBothInstants() {
        let calendar = Calendar(identifier: .gregorian)
        let noon = calendar.date(from: DateComponents(year: 2026, month: 7, day: 20, hour: 12))!
        let weekday = calendar.component(.weekday, from: noon)
        let policy = DesktopEnforcementPolicy(
            revision: 1,
            issuedAt: noon,
            rules: [DesktopEnforcementRule(
                id: UUID(), name: "Work", isEnabled: true, enforcementMode: .blockList,
                windows: [.init(weekdays: [weekday], startMinutes: 9 * 60, endMinutes: 17 * 60)],
                domains: ["example.com"], macApplicationIdentifiers: [], windowsExecutablePaths: [],
                windowsPublisherRules: [],
                lockdown: DesktopLockdownPolicy(severity: "delayed", unlockDelayDays: 3, passageWordCount: 40,
                    confirmationWindowHours: 24, editWindowHours: 24, allowsTimeExtensions: false,
                    maximumTimeExtensionHours: 1)
            )],
            weakeningAuthorizationExpiresAt: nil
        )
        // Wall clock moved to 20:00; trusted time is still noon.
        let evening = noon.addingTimeInterval(8 * 3_600)
        XCTAssertTrue(policy.activeRules(at: evening, calendar: calendar).isEmpty)
        ClockTamperGuard.shared.setOffsetForTesting(-8 * 3_600)
        XCTAssertEqual(policy.activeRules(at: evening, calendar: calendar).count, 1)
    }

    // Audit round 1, finding 6: moving the clock forward past a Retreat's end
    // must not let the next policy drop its copies in the filter.
    func testFilterKeepsARetreatCopyWhileTrustedTimeIsInsideItsRun() {
        let end = start.addingTimeInterval(3_600)
        var copy = DesktopEnforcementRule(
            id: UUID(), name: "Retreat copy", isEnabled: true, enforcementMode: .blockList,
            windows: [.init(weekdays: [1, 2, 3, 4, 5, 6, 7], startMinutes: 0, endMinutes: 1_440)],
            domains: ["example.com"], macApplicationIdentifiers: [], windowsExecutablePaths: [],
            windowsPublisherRules: [],
            lockdown: DesktopLockdownPolicy(severity: "delayed", unlockDelayDays: 3, passageWordCount: 40,
                confirmationWindowHours: 24, editWindowHours: 24, allowsTimeExtensions: false,
                maximumTimeExtensionHours: 1))
        copy.activeFrom = start
        copy.activeUntil = end
        let previous = DesktopEnforcementPolicy(revision: 1, issuedAt: start, rules: [copy], weakeningAuthorizationExpiresAt: nil)
        let next = DesktopEnforcementPolicy(revision: 2, issuedAt: start, rules: [], weakeningAuthorizationExpiresAt: nil)
        let wall = end.addingTimeInterval(600)

        // Clocks agree: the Retreat really ended, nothing is carried.
        XCTAssertTrue(next.carryingForwardRetreatRulesUnderClockTamper(from: previous, at: wall).rules.isEmpty)
        // Wall clock moved 30 minutes forward: trusted time is inside the run.
        ClockTamperGuard.shared.setOffsetForTesting(-1_800)
        let kept = next.carryingForwardRetreatRulesUnderClockTamper(from: previous, at: wall)
        XCTAssertEqual(kept.rules.map(\.id), [copy.id])
        XCTAssertEqual(kept.activeRules(at: wall).map(\.id), [copy.id])
        // A sanctioned early end (authorized weakening) is not overridden.
        var authorized = next
        authorized.weakeningAuthorizationExpiresAt = wall.addingTimeInterval(120)
        XCTAssertTrue(authorized.carryingForwardRetreatRulesUnderClockTamper(from: previous, at: wall).rules.isEmpty)
    }

    private func reading(_ uptime: TimeInterval) -> SystemClockReading {
        SystemClockReading(bootIdentifier: boot, continuousUptime: uptime)
    }
}
