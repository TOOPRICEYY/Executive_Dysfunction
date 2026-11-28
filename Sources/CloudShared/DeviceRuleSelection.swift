import Foundation

/// Which synced Baseline Blocking Groups this device enforces.
///
/// The cloud document is shared by every device; this record is not. It lives
/// beside the lock ledgers (the Keychain-protected ledger on the Mac, the app
/// group on iPhone) and never enters iCloud, so one device's choice cannot
/// change another's.
///
/// The record stores what is *off* this device, not what is on it. A group
/// this record has never heard of — a Retreat's copy, a lockdown's rule, a
/// group that arrived while the record could not be read — is enforced. Only
/// an explicit exclusion turns enforcement off, which is the safe direction
/// for a commitment device.
///
/// Rules:
/// - Adding a group to this device is always allowed; it only strengthens.
/// - Removing one weakens protection, so the host must first have the
///   app-wide settings unlock or that group's own change unlock (see
///   `DeviceRuleRemovalGate`).
/// - Until setup is answered, everything is enforced and the first answer may
///   leave groups off without an unlock. That is the one-time setup question.
/// - Groups this device has never seen are added automatically when
///   `addsNewGroups` is on (the default), otherwise they arrive switched off
///   for this device and can be added from Settings.
struct DeviceRuleSelection: Codable, Equatable {
    static let ledgerKey = "device.rule-selection.v1"

    /// False until the one-time "which groups belong on this device" question
    /// has been answered (or skipped by an upgrade of an existing install).
    var setupComplete = false
    /// New groups that arrive from other devices are enforced here.
    var addsNewGroups = true
    /// Every Baseline group id this record has decided about. Never pruned, so
    /// a group that briefly drops out of a sync cannot come back as "new" and
    /// be switched off by `addsNewGroups == false`.
    var known: Set<UUID> = []
    /// Groups that are not enforced on this device.
    var excluded: Set<UUID> = []

    func enforces(_ id: UUID) -> Bool { !excluded.contains(id) }

    /// Filters an enforcement list. Ids the record does not know stay in.
    func enforced<T>(_ items: [T], id: (T) -> UUID) -> [T] {
        excluded.isEmpty ? items : items.filter { enforces(id($0)) }
    }

    /// Records groups seen for the first time. Returns true when the record
    /// changed. New groups follow `addsNewGroups`, except before setup, when
    /// everything is enforced until the person answers.
    @discardableResult
    mutating func observe(_ ids: some Sequence<UUID>) -> Bool {
        var changed = false
        for id in ids where !known.contains(id) {
            known.insert(id)
            if setupComplete && !addsNewGroups { excluded.insert(id) }
            changed = true
        }
        return changed
    }

    /// A group created on this device is always enforced here, whatever the
    /// default for groups from other devices is.
    mutating func observeLocalCreation(_ id: UUID) {
        known.insert(id)
        excluded.remove(id)
    }

    /// Adding never needs an unlock.
    mutating func add(_ id: UUID) {
        known.insert(id)
        excluded.remove(id)
    }

    /// The caller has already checked `DeviceRuleRemovalGate`.
    mutating func remove(_ id: UUID) {
        known.insert(id)
        excluded.insert(id)
    }

    /// The one-time setup answer: `included` from `available` stay on, the
    /// rest are left off. Only valid before setup is complete.
    mutating func completeSetup(available: some Sequence<UUID>, included: Set<UUID>, addsNewGroups: Bool) -> Bool {
        guard !setupComplete else { return false }
        for id in available {
            known.insert(id)
            if included.contains(id) { excluded.remove(id) } else { excluded.insert(id) }
        }
        self.addsNewGroups = addsNewGroups
        setupComplete = true
        return true
    }

    /// A device that was already enforcing everything before this feature
    /// existed keeps doing so and is not asked the setup question.
    static func upgradedInstall(known ids: some Sequence<UUID>) -> DeviceRuleSelection {
        DeviceRuleSelection(setupComplete: true, addsNewGroups: true, known: Set(ids), excluded: [])
    }
}

/// Removal is the only weakening this feature offers, so it is the only gated
/// step. Either unlock is enough: the app-wide settings unlock (which covers
/// every group), or the group's own change unlock. A group with no change
/// protection is, like any other edit to it, already unlocked.
enum DeviceRuleRemovalGate {
    static func canRemove(appSettingsUnlocked: Bool, groupUnlocked: Bool) -> Bool {
        appSettingsUnlocked || groupUnlocked
    }

    static let refusal = "Removing a group from this device weakens protection. Complete the app-wide settings unlock, or this group's own unlock, first."
}

/// Persistence on any `KeyValueLedger`.
enum DeviceRuleSelectionStore {
    static func load(from ledger: any KeyValueLedger) -> DeviceRuleSelection? {
        ledger.data(forKey: DeviceRuleSelection.ledgerKey).flatMap {
            try? JSONDecoder().decode(DeviceRuleSelection.self, from: $0)
        }
    }

    static func save(_ selection: DeviceRuleSelection, to ledger: any KeyValueLedger) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        ledger.set(try? encoder.encode(selection), forKey: DeviceRuleSelection.ledgerKey)
    }

    /// Loads the record, creating it on first use. `existingInstall` is true
    /// when this device was already enforcing groups before the record
    /// existed; such a device keeps everything and skips setup.
    static func loadOrCreate(
        from ledger: any KeyValueLedger,
        existingInstall: Bool,
        currentGroups: some Sequence<UUID>
    ) -> DeviceRuleSelection {
        if let stored = load(from: ledger) { return stored }
        let created = existingInstall
            ? DeviceRuleSelection.upgradedInstall(known: currentGroups)
            : DeviceRuleSelection()
        save(created, to: ledger)
        return created
    }
}
