import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class DeviceRuleSelectionTests: XCTestCase {
    private let a = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let b = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000002")!
    private let c = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000003")!

    func testBeforeSetupEverythingIsEnforced() {
        var selection = DeviceRuleSelection()
        XCTAssertTrue(selection.observe([a, b]))
        XCTAssertTrue(selection.enforces(a))
        XCTAssertTrue(selection.enforces(b))
        XCTAssertFalse(selection.setupComplete)
        // Even with the default switched off, nothing is left off before setup.
        selection.addsNewGroups = false
        selection.observe([c])
        XCTAssertTrue(selection.enforces(c))
    }

    func testSetupLeavesUnchosenGroupsOffOnce() {
        var selection = DeviceRuleSelection()
        selection.observe([a, b])
        XCTAssertTrue(selection.completeSetup(available: [a, b], included: [a], addsNewGroups: true))
        XCTAssertTrue(selection.enforces(a))
        XCTAssertFalse(selection.enforces(b))
        // A second answer would be a free removal; it is refused.
        XCTAssertFalse(selection.completeSetup(available: [a, b], included: [], addsNewGroups: true))
        XCTAssertTrue(selection.enforces(a))
    }

    func testNewGroupsFollowTheDefaultAfterSetup() {
        var selection = DeviceRuleSelection()
        _ = selection.completeSetup(available: [a], included: [a], addsNewGroups: false)
        selection.observe([a, b])
        XCTAssertFalse(selection.enforces(b), "A group from another device arrives off when auto-add is off.")
        selection.addsNewGroups = true
        selection.observe([a, b, c])
        XCTAssertTrue(selection.enforces(c))
        XCTAssertFalse(selection.enforces(b), "Changing the default does not re-decide groups already seen.")
    }

    func testLocalCreationIsAlwaysEnforced() {
        var selection = DeviceRuleSelection()
        _ = selection.completeSetup(available: [], included: [], addsNewGroups: false)
        selection.observeLocalCreation(a)
        selection.observe([a])
        XCTAssertTrue(selection.enforces(a))
    }

    func testAGroupThatBrieflyDisappearsIsNotReDecided() {
        var selection = DeviceRuleSelection()
        _ = selection.completeSetup(available: [a], included: [a], addsNewGroups: true)
        selection.addsNewGroups = false
        selection.observe([])
        selection.observe([a])
        XCTAssertTrue(selection.enforces(a))
    }

    func testUnknownIDsAreEnforced() {
        var selection = DeviceRuleSelection()
        _ = selection.completeSetup(available: [a], included: [], addsNewGroups: true)
        // A Retreat copy or lockdown rule carries an id the record never saw.
        XCTAssertEqual(selection.enforced([a, b], id: { $0 }), [b])
    }

    func testAddAndRemove() {
        var selection = DeviceRuleSelection.upgradedInstall(known: [a])
        selection.remove(a)
        XCTAssertFalse(selection.enforces(a))
        selection.add(a)
        XCTAssertTrue(selection.enforces(a))
    }

    func testRemovalNeedsEitherUnlock() {
        XCTAssertFalse(DeviceRuleRemovalGate.canRemove(appSettingsUnlocked: false, groupUnlocked: false))
        XCTAssertTrue(DeviceRuleRemovalGate.canRemove(appSettingsUnlocked: true, groupUnlocked: false))
        XCTAssertTrue(DeviceRuleRemovalGate.canRemove(appSettingsUnlocked: false, groupUnlocked: true))
    }

    func testExistingInstallSkipsSetupAndFreshInstallAsks() {
        let upgraded = InMemoryKeyValueLedger()
        let kept = DeviceRuleSelectionStore.loadOrCreate(from: upgraded, existingInstall: true, currentGroups: [a])
        XCTAssertTrue(kept.setupComplete)
        XCTAssertTrue(kept.enforces(a))

        let fresh = InMemoryKeyValueLedger()
        XCTAssertFalse(DeviceRuleSelectionStore.loadOrCreate(from: fresh, existingInstall: false, currentGroups: []).setupComplete)
    }

    func testLedgerKeyMatchesTheMonitorExtensionReader() {
        // SharedConfiguration.groupsOffThisDevice reads this key directly.
        XCTAssertEqual(DeviceRuleSelection.ledgerKey, "device.rule-selection.v1")
    }

    func testPersistenceRoundTrip() {
        let ledger = InMemoryKeyValueLedger()
        var selection = DeviceRuleSelection.upgradedInstall(known: [a, b])
        selection.remove(b)
        selection.addsNewGroups = false
        DeviceRuleSelectionStore.save(selection, to: ledger)
        XCTAssertEqual(DeviceRuleSelectionStore.load(from: ledger), selection)
        // Once stored, the existing-install flag no longer matters.
        XCTAssertEqual(DeviceRuleSelectionStore.loadOrCreate(from: ledger, existingInstall: false, currentGroups: []), selection)
    }
}
