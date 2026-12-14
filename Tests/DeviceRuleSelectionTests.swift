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
        XCTAssertTrue(selection.observe([a, b], removable: { _ in true }))
        XCTAssertTrue(selection.enforces(a))
        XCTAssertTrue(selection.enforces(b))
        XCTAssertFalse(selection.setupComplete)
        // Even with the default switched off, nothing is left off before setup.
        selection.addsNewGroups = false
        selection.observe([c], removable: { _ in true })
        XCTAssertTrue(selection.enforces(c))
    }

    func testSetupLeavesUnchosenGroupsOffOnce() {
        var selection = DeviceRuleSelection()
        selection.observe([a, b], removable: { _ in true })
        XCTAssertEqual(selection.completeSetup(available: [a, b], included: [a], addsNewGroups: true, removable: { _ in true }), [b])
        XCTAssertTrue(selection.enforces(a))
        XCTAssertFalse(selection.enforces(b))
        // A second answer would be a free removal; it is refused.
        XCTAssertNil(selection.completeSetup(available: [a, b], included: [], addsNewGroups: true, removable: { _ in true }))
        XCTAssertTrue(selection.enforces(a))
    }

    func testNewGroupsFollowTheDefaultAfterSetup() {
        var selection = DeviceRuleSelection()
        _ = selection.completeSetup(available: [a], included: [a], addsNewGroups: false, removable: { _ in true })
        selection.observe([a, b], removable: { _ in true })
        XCTAssertFalse(selection.enforces(b), "A group from another device arrives off when auto-add is off.")
        selection.addsNewGroups = true
        selection.observe([a, b, c], removable: { _ in true })
        XCTAssertTrue(selection.enforces(c))
        XCTAssertFalse(selection.enforces(b), "Changing the default does not re-decide groups already seen.")
    }

    func testLocalCreationIsAlwaysEnforced() {
        var selection = DeviceRuleSelection()
        _ = selection.completeSetup(available: [], included: [], addsNewGroups: false, removable: { _ in true })
        selection.observeLocalCreation(a)
        selection.observe([a], removable: { _ in true })
        XCTAssertTrue(selection.enforces(a))
    }

    func testFirstLocalCreationOnFreshDeviceCompletesSetup() {
        var selection = DeviceRuleSelection()
        selection.observeLocalCreation(a)
        XCTAssertTrue(selection.setupComplete)
        XCTAssertTrue(selection.enforces(a))

        // If synced groups were already observed before local creation, setup remains pending.
        var withSynced = DeviceRuleSelection()
        withSynced.observe([a], removable: { _ in true })
        withSynced.observeLocalCreation(b)
        XCTAssertFalse(withSynced.setupComplete)
    }

    func testAGroupThatBrieflyDisappearsIsNotReDecided() {
        var selection = DeviceRuleSelection()
        _ = selection.completeSetup(available: [a], included: [a], addsNewGroups: true, removable: { _ in true })
        selection.addsNewGroups = false
        selection.observe([], removable: { _ in true })
        selection.observe([a], removable: { _ in true })
        XCTAssertTrue(selection.enforces(a))
    }

    func testUnknownIDsAreEnforced() {
        var selection = DeviceRuleSelection()
        _ = selection.completeSetup(available: [a], included: [], addsNewGroups: true, removable: { _ in true })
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

    /// Audit round 2, finding 2: the app-wide unlock (or the app-wide lock
    /// being off) never removes a group whose own lock is still closed.
    func testRemovalNeedsTheGroupsOwnUnlock() {
        XCTAssertFalse(DeviceRuleRemovalGate.canRemove(groupUnlocked: false))
        XCTAssertTrue(DeviceRuleRemovalGate.canRemove(groupUnlocked: true))
    }

    /// Audit round 2, finding 3: the setup answer (after "Decide later", a
    /// reinstall, or a lost record) cannot leave a locked group off.
    func testSetupKeepsLockedGroupsWhateverTheAnswer() {
        var selection = DeviceRuleSelection()
        selection.observe([a, b, c], removable: { _ in true })
        let leftOff = selection.completeSetup(available: [a, b, c], included: [], addsNewGroups: true,
                                              removable: { $0 == c })
        XCTAssertEqual(leftOff, [c])
        XCTAssertTrue(selection.enforces(a))
        XCTAssertTrue(selection.enforces(b))
        XCTAssertFalse(selection.enforces(c))
        XCTAssertTrue(selection.setupComplete)
    }

    func testFreshRecordAfterReinstallStillKeepsLockedGroups() {
        // Reinstall: the record is new (existingInstall false), so setup is
        // pending again; answering it still cannot drop a locked group.
        let ledger = InMemoryKeyValueLedger()
        var selection = DeviceRuleSelectionStore.loadOrCreate(from: ledger, existingInstall: false, currentGroups: [])
        XCTAssertFalse(selection.setupComplete)
        XCTAssertTrue(selection.enforces(a))
        _ = selection.completeSetup(available: [a], included: [], addsNewGroups: true, removable: { _ in false })
        XCTAssertTrue(selection.enforces(a))
    }

    func testLockedNewGroupArrivesOnEvenWhenNewGroupsAreNotAdded() {
        var selection = DeviceRuleSelection()
        _ = selection.completeSetup(available: [], included: [], addsNewGroups: false, removable: { _ in true })
        selection.observe([a, b], removable: { $0 == b })
        XCTAssertTrue(selection.enforces(a), "A locked group from another device is always enforced.")
        XCTAssertFalse(selection.enforces(b))
    }

    func testKeptLockedMessageNamesTheGroups() {
        XCTAssertNil(DeviceRuleRemovalGate.keptLockedMessage(names: [], device: "Mac"))
        XCTAssertEqual(DeviceRuleRemovalGate.keptLockedMessage(names: ["News"], device: "Mac"),
                       "News stays on this Mac because it is locked. Unlock it first, then remove it in Settings.")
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
