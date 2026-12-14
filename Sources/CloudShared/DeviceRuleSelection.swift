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
/// - Removing one weakens protection, so the host must first have that
///   group's own change unlock (see `DeviceRuleRemovalGate`). The app-wide
///   settings unlock alone is never enough: a group's lock is its own.
/// - Until setup is answered, everything is enforced. The setup answer can
///   leave off only groups whose lock is "none" or already unlocked; a locked
///   group stays on whatever the answer says.
/// - Groups this device has never seen are added automatically when
///   `addsNewGroups` is on (the default), otherwise unlocked ones arrive
///   switched off for this device and can be added from Settings. A locked
///   group always arrives on.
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
    /// everything is enforced until the person answers, and except a group
    /// `removable` refuses (a locked one), which is always enforced.
    @discardableResult
    mutating func observe(_ ids: some Sequence<UUID>, removable: (UUID) -> Bool) -> Bool {
        var changed = false
        for id in ids where !known.contains(id) {
            known.insert(id)
            if setupComplete && !addsNewGroups && removable(id) { excluded.insert(id) }
            changed = true
        }
        return changed
    }

    /// A group created on this device is always enforced here, whatever the
    /// default for groups from other devices is. Creating the first group on a
    /// fresh device with no synced groups also completes setup so the user is
    /// not immediately asked whether their own group came from other devices.
    mutating func observeLocalCreation(_ id: UUID) {
        if !setupComplete && known.isEmpty {
            setupComplete = true
        }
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

    /// The one-time setup answer: `included` from `available` stay on, and
    /// of the rest only those `removable` allows (lock "none" or unlocked) are
    /// left off; a locked group stays on. Returns the ids actually left off,
    /// or nil when setup was already complete.
    mutating func completeSetup(
        available: some Sequence<UUID>,
        included: Set<UUID>,
        addsNewGroups: Bool,
        removable: (UUID) -> Bool
    ) -> Set<UUID>? {
        guard !setupComplete else { return nil }
        var leftOff: Set<UUID> = []
        for id in available {
            known.insert(id)
            if included.contains(id) || !removable(id) {
                excluded.remove(id)
            } else {
                excluded.insert(id)
                leftOff.insert(id)
            }
        }
        self.addsNewGroups = addsNewGroups
        setupComplete = true
        return leftOff
    }

    /// A device that was already enforcing everything before this feature
    /// existed keeps doing so and is not asked the setup question.
    static func upgradedInstall(known ids: some Sequence<UUID>) -> DeviceRuleSelection {
        DeviceRuleSelection(setupComplete: true, addsNewGroups: true, known: Set(ids), excluded: [])
    }
}

/// Removal is the only weakening this feature offers, so it is the only gated
/// step. Only the group's own state decides: its lock is "none", or its own
/// change unlock is complete. The app-wide settings unlock (or the app-wide
/// lock being off) never removes a locked group on its own. A group the host
/// cannot resolve counts as locked.
enum DeviceRuleRemovalGate {
    static func canRemove(groupUnlocked: Bool) -> Bool {
        groupUnlocked
    }

    static let refusal = "Removing a group from this device weakens protection. Complete this group's own unlock first."

    /// Explains a setup answer that asked to leave locked groups off.
    static func keptLockedMessage(names: [String], device: String) -> String? {
        guard !names.isEmpty else { return nil }
        let list = names.sorted().joined(separator: ", ")
        return "\(list) \(names.count == 1 ? "stays" : "stay") on this \(device) because \(names.count == 1 ? "it is" : "they are") locked. Unlock \(names.count == 1 ? "it" : "each one") first, then remove \(names.count == 1 ? "it" : "them") in Settings."
    }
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
