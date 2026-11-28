import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class TamperJournalTests: XCTestCase {
    func testMergeIsOrderedUniqueAndBounded() {
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        let a = TamperEvent(id: UUID(), kind: TamperEventKind.emergencyDisable.rawValue, detail: "", at: base, origin: "mac-app")
        let b = TamperEvent(id: UUID(), kind: "someFutureKind", detail: "", at: base.addingTimeInterval(-10), origin: "mac-filter")
        let merged = TamperJournal.merged([a], [b, a])
        XCTAssertEqual(merged, [b, a])
        XCTAssertEqual(b.title, "someFutureKind", "Unknown kinds from newer builds stay readable")

        let many = (0..<(TamperJournal.maximumEvents + 20)).map {
            TamperEvent(id: UUID(), kind: "x", detail: "", at: base.addingTimeInterval(Double($0)), origin: "t")
        }
        let bounded = TamperJournal.merged([], many)
        XCTAssertEqual(bounded.count, TamperJournal.maximumEvents)
        XCTAssertEqual(bounded.last, many.last)
    }

    func testInstalledJournalPersistsToItsLedger() {
        let ledger = InMemoryKeyValueLedger()
        let journal = TamperJournal()
        journal.install(storage: ledger, origin: "mac-app")
        journal.record(.clockTamperDetected, detail: "offset_seconds=3600")

        let reloaded = TamperJournal()
        reloaded.install(storage: ledger, origin: "mac-app")
        XCTAssertEqual(reloaded.events().map(\.kind), [TamperEventKind.clockTamperDetected.rawValue])
        XCTAssertEqual(reloaded.events().first?.origin, "mac-app")
    }

    // MARK: - Audit round 2, finding 8: trusted time across a restart

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func anchorFromOtherBoot() -> TrustedTimeAnchor {
        TrustedClock.evaluate(wall: t0, clock: SystemClockReading(bootIdentifier: "boot-A", continuousUptime: 5_000), anchor: nil).anchor
    }
    private let newBoot = SystemClockReading(bootIdentifier: "boot-B", continuousUptime: 600)

    func testClockForwardAcrossRestartWithoutConfirmationDoesNotJump() {
        let wall = t0.addingTimeInterval(21 * 86_400)
        let evaluation = TrustedClock.evaluate(wall: wall, clock: newBoot, anchor: anchorFromOtherBoot())
        XCTAssertEqual(evaluation.trustedNow, t0.addingTimeInterval(600), "last trusted time + uptime, never wall")
        XCTAssertTrue(evaluation.tampered)
        XCTAssertTrue(evaluation.awaitingConfirmation)
        // Later in the same boot it keeps counting from the lower bound.
        let later = TrustedClock.evaluate(wall: wall.addingTimeInterval(60),
            clock: SystemClockReading(bootIdentifier: "boot-B", continuousUptime: 660), anchor: evaluation.anchor)
        XCTAssertEqual(later.trustedNow, t0.addingTimeInterval(660))
        XCTAssertTrue(later.awaitingConfirmation)
    }

    func testNetworkConfirmationAdoptsTheWallClock() {
        let wall = t0.addingTimeInterval(21 * 86_400)
        let confirmed = TrustedClock.evaluate(wall: wall, clock: newBoot, anchor: anchorFromOtherBoot(),
                                              confirmedNetworkTime: wall.addingTimeInterval(20))
        XCTAssertEqual(confirmed.trustedNow, wall)
        XCTAssertFalse(confirmed.tampered)
        // Confirmation that arrives later in the boot re-anchors at the wall.
        let pending = TrustedClock.evaluate(wall: wall, clock: newBoot, anchor: anchorFromOtherBoot())
        let late = TrustedClock.evaluate(wall: wall.addingTimeInterval(30),
            clock: SystemClockReading(bootIdentifier: "boot-B", continuousUptime: 630), anchor: pending.anchor,
            confirmedNetworkTime: wall.addingTimeInterval(30))
        XCTAssertEqual(late.trustedNow, wall.addingTimeInterval(30))
        XCTAssertFalse(late.tampered)
    }

    func testNetworkThatDisagreesMovesTrustedTimeOnlyToTheNetworkTime() {
        let wall = t0.addingTimeInterval(21 * 86_400)
        let network = t0.addingTimeInterval(86_400)
        let evaluation = TrustedClock.evaluate(wall: wall, clock: newBoot, anchor: anchorFromOtherBoot(), confirmedNetworkTime: network)
        XCTAssertEqual(evaluation.trustedNow, network)
        XCTAssertTrue(evaluation.tampered)
    }

    func testWallBehindTheLowerBoundIsTamperingAsBefore() {
        let evaluation = TrustedClock.evaluate(wall: t0.addingTimeInterval(-86_400), clock: newBoot, anchor: anchorFromOtherBoot())
        XCTAssertTrue(evaluation.tampered)
        XCTAssertEqual(evaluation.trustedNow, t0.addingTimeInterval(600))
        XCTAssertFalse(evaluation.awaitingConfirmation)
    }

    func testWallThatAgreesWithTheLowerBoundNeedsNoNetwork() {
        let evaluation = TrustedClock.evaluate(wall: t0.addingTimeInterval(660), clock: newBoot, anchor: anchorFromOtherBoot())
        XCTAssertEqual(evaluation.trustedNow, t0.addingTimeInterval(660))
        XCTAssertFalse(evaluation.tampered)
        XCTAssertFalse(evaluation.awaitingConfirmation)
    }

    func testFirstLaunchTrustsTheWall() {
        let evaluation = TrustedClock.evaluate(wall: t0, clock: newBoot, anchor: nil)
        XCTAssertEqual(evaluation.trustedNow, t0)
        XCTAssertFalse(evaluation.tampered)
    }

    /// An unreadable boot id (seen as "") never assumes a fresh boot's whole
    /// uptime has passed since the anchor when it may be the same boot.
    func testEmptyBootIdentifierUsesOnlyUptimeGainedSinceTheAnchor() {
        let anchor = TrustedClock.evaluate(wall: t0, clock: SystemClockReading(bootIdentifier: "", continuousUptime: 5_000), anchor: nil).anchor
        let evaluation = TrustedClock.evaluate(wall: t0.addingTimeInterval(86_400),
            clock: SystemClockReading(bootIdentifier: "", continuousUptime: 5_100), anchor: anchor)
        XCTAssertEqual(evaluation.trustedNow, t0.addingTimeInterval(100))
    }

    func testNetworkDatesMustBothArriveAndAgree() {
        XCTAssertNil(NetworkTimeConfirmation.agreedTime([t0, nil]))
        XCTAssertNil(NetworkTimeConfirmation.agreedTime([t0]))
        XCTAssertNil(NetworkTimeConfirmation.agreedTime([t0, t0.addingTimeInterval(600)]))
        XCTAssertEqual(NetworkTimeConfirmation.agreedTime([t0, t0.addingTimeInterval(10)]), t0.addingTimeInterval(5))
        XCTAssertEqual(NetworkTimeConfirmation.parseHTTPDate("Sun, 06 Nov 1994 08:49:37 GMT"), Date(timeIntervalSince1970: 784_111_777))
    }

    func testDiagnosticsSentenceSaysCommitmentsRunLate() {
        XCTAssertNil(TrustedTimeDiagnostics.sentence(awaitingNetwork: false, secondsBehind: 30))
        XCTAssertTrue(TrustedTimeDiagnostics.sentence(awaitingNetwork: true, secondsBehind: 3_600)?.contains("never earlier") == true)
    }

    func testFilterModeKeepsTheEarlierRuleAfterARestart() {
        let wall = t0.addingTimeInterval(8 * 3_600)
        let evaluation = TrustedClock.evaluate(wall: wall, clock: newBoot, anchor: anchorFromOtherBoot(), trustsWallAheadAfterRestart: true)
        XCTAssertEqual(evaluation.trustedNow, wall)
        XCTAssertFalse(evaluation.tampered)
        // A clock moved back is still caught in filter mode.
        XCTAssertTrue(TrustedClock.evaluate(wall: t0.addingTimeInterval(-86_400), clock: newBoot, anchor: anchorFromOtherBoot(),
                                            trustsWallAheadAfterRestart: true).tampered)
    }
}
