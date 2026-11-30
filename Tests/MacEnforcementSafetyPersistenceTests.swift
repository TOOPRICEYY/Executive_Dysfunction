import Foundation
import XCTest

final class MacEnforcementSafetyPersistenceTests: XCTestCase {
    func testReceiptRoundTripsAsOneCoherentValue() throws {
        let receipt = MacEnforcementSameBootResetReceipt(
            attemptIdentifier: "reset-123",
            bootSessionIdentifier: "boot-456",
            completedAt: Date(timeIntervalSince1970: 1_800_000_000.25)
        )

        let decoded = MacEnforcementSafetyPersistence.decodeReceipt(
            from: try MacEnforcementSafetyPersistence.encode(receipt)
        )

        XCTAssertEqual(decoded, receipt)
    }

    func testMalformedReceiptIsRejected() throws {
        let malformed = MacEnforcementSameBootResetReceipt(
            attemptIdentifier: "   ",
            bootSessionIdentifier: "boot-456",
            completedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )

        XCTAssertThrowsError(try MacEnforcementSafetyPersistence.encode(malformed))
        XCTAssertNil(
            MacEnforcementSafetyPersistence.decodeReceipt(
                from: Data("not-json".utf8)
            )
        )
    }

    func testSnapshotReportsDisabledLatchAndReceiptTogether() throws {
        let suiteName = "MacEnforcementSafetyPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let receipt = MacEnforcementSameBootResetReceipt(
            attemptIdentifier: "reset-123",
            bootSessionIdentifier: "boot-456",
            completedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        defaults.set(true, forKey: MacEnforcementSafetyPersistence.blockingDisabledKey)
        defaults.set(
            "boot-456",
            forKey: MacEnforcementSafetyPersistence.activationSafetyBootSessionKey
        )
        try MacEnforcementSafetyPersistence.persist(receipt, defaults: defaults)
        defaults.set("preference-operation-timeout", forKey: MacEnforcementSafetyPersistence.activationSafetyReasonKey)
        defaults.set(1_800_000_001.0, forKey: MacEnforcementSafetyPersistence.activationSafetyTriggeredAtKey)

        let snapshot = MacEnforcementSafetyPersistence.snapshot(defaults: defaults)

        XCTAssertTrue(snapshot.blockingDisabled)
        XCTAssertTrue(snapshot.activationSafetyLatchSet)
        XCTAssertEqual(snapshot.activationSafetyBootSessionIdentifier, "boot-456")
        XCTAssertEqual(snapshot.sameBootResetReceipt, receipt)
        XCTAssertEqual(snapshot.activationSafetyReason, "preference-operation-timeout")
        XCTAssertEqual(snapshot.activationSafetyTriggeredAt, Date(timeIntervalSince1970: 1_800_000_001))
    }

    // MARK: - Cancel enable and enforcement actions (audit round 1, findings 1 and 3)

    private func gateState(
        phase: DesktopEnforcementActionGate.Phase,
        disabled: Bool = false,
        deliveryError: Bool = false,
        latched: Bool = false,
        resetting: Bool = false,
        removing: Bool = false,
        enabledBefore: Bool
    ) -> DesktopEnforcementActionGate.State {
        DesktopEnforcementActionGate.State(
            phase: phase, isBlockingDisabled: disabled, hasDeliveryError: deliveryError,
            activationSafetyRequiresRestart: latched, isResettingEnforcement: resetting,
            isRemoving: removing, filterHasBeenEnabledBefore: enabledBefore
        )
    }

    func testCancelEnableIsFreeOnlyForAFirstActivation() {
        for phase in [DesktopEnforcementActionGate.Phase.awaitingApproval, .activating] {
            XCTAssertEqual(DesktopEnforcementActionGate.cancelEnable(in: gateState(phase: phase, enabledBefore: false)), .immediate)
            // A policy update or relaunch of a filter that already enforced
            // here passes through .activating: it must cost the passage.
            XCTAssertEqual(DesktopEnforcementActionGate.cancelEnable(in: gateState(phase: phase, enabledBefore: true)), .requiresPassage)
        }
        XCTAssertEqual(DesktopEnforcementActionGate.cancelEnable(in: gateState(phase: .other, enabledBefore: false)), .unavailable)
        XCTAssertEqual(DesktopEnforcementActionGate.cancelEnable(in: gateState(phase: .activating, disabled: true, enabledBefore: false)), .unavailable)
        XCTAssertEqual(DesktopEnforcementActionGate.cancelEnable(in: gateState(phase: .activating, removing: true, enabledBefore: false)), .unavailable)
    }

    func testRetryDisableIsNeverAcceptedWhileTheFilterIsEnforcing() {
        // An enforcing filter with a delivery error: the old handler accepted
        // retryDisable here and turned the filter off with no passage.
        XCTAssertFalse(DesktopEnforcementActionGate.offers(.retryDisable,
            in: gateState(phase: .other, disabled: false, deliveryError: true, enabledBefore: true)))
        XCTAssertFalse(DesktopEnforcementActionGate.offers(.retryDisable,
            in: gateState(phase: .other, disabled: true, deliveryError: false, enabledBefore: true)))
        XCTAssertTrue(DesktopEnforcementActionGate.offers(.retryDisable,
            in: gateState(phase: .other, disabled: true, deliveryError: true, enabledBefore: true)))
    }

    func testEveryEnforcementActionIsAcceptedExactlyWhereItIsOffered() {
        let phases: [DesktopEnforcementActionGate.Phase] = [.notInstalled, .awaitingApproval, .activating, .other]
        for phase in phases {
            for bits in 0..<64 {
                let state = gateState(phase: phase, disabled: bits & 1 != 0, deliveryError: bits & 2 != 0,
                    latched: bits & 4 != 0, resetting: bits & 8 != 0, removing: bits & 16 != 0, enabledBefore: bits & 32 != 0)
                let offered = Set(DesktopEnforcementActionGate.offeredActions(in: state))
                for action in DesktopEnforcementActionGate.Action.allCases {
                    XCTAssertEqual(offered.contains(action), DesktopEnforcementActionGate.offers(action, in: state))
                }
                // Nothing on this list may turn an enforcing filter off for free.
                if !state.isBlockingDisabled {
                    XCTAssertFalse(offered.contains(.retryDisable))
                    if state.filterHasBeenEnabledBefore {
                        XCTAssertNotEqual(DesktopEnforcementActionGate.cancelEnable(in: state), .immediate)
                    }
                }
                XCTAssertEqual(offered.contains(.openSystemSettings), !state.isRemoving && phase == .awaitingApproval)
                XCTAssertEqual(offered.contains(.removeNetworkExtension),
                    !state.isRemoving && phase != .notInstalled && !state.isResettingEnforcement)
            }
        }
    }

    func testFilterHasBeenEnabledSurvivesAndFallsBackToTheProviderStatusFile() throws {
        let suiteName = "MacEnforcementSafetyPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertFalse(MacEnforcementSafetyPersistence.filterHasBeenEnabled(defaults: defaults, providerStatusFileExists: false))
        // A build from before the key, whose provider already ran and wrote
        // its status file, counts as enabled before.
        XCTAssertTrue(MacEnforcementSafetyPersistence.filterHasBeenEnabled(defaults: defaults, providerStatusFileExists: true))
        MacEnforcementSafetyPersistence.recordFilterEnabled(defaults: defaults)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        XCTAssertTrue(MacEnforcementSafetyPersistence.filterHasBeenEnabled(defaults: reopened, providerStatusFileExists: false))
    }
}
