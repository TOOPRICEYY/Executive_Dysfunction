import FamilyControls
import Foundation

extension AppModel {
    /// A full interpretable snapshot of this device's state.
    ///
    /// Built on demand rather than accumulated, because the questions worth
    /// asking are about what is true right now: which shields are applied, which
    /// monitors iOS is actually holding, and whether those two agree with the
    /// schedule.
    func makeDiagnosticReport(
        redaction: HoldfastDiagnosticRedaction,
        now: Date = Date()
    ) -> HoldfastDiagnosticReport {
        IOSDiagnosticsReport.build(
            document: cloudDocument,
            rules: rules,
            authorizationStatus: authorizationStatus,
            cloudSyncStatus: cloudSyncStatus,
            pendingCloudRuleIDs: pendingCloudRuleIDs,
            lockdownConfiguration: lockdownConfiguration,
            unlockPhase: unlockPhase,
            ruleUnlockPhases: ruleUnlockPhases,
            retreatUnlockPhases: retreatUnlockPhases,
            redaction: redaction,
            offDeviceGroupIDs: deviceRules.excluded,
            now: now
        )
    }

    /// Writes the report as a readable text file and a machine-readable JSON
    /// file, and returns both. The text file is what a person opens; the JSON is
    /// what a diff or a script reads.
    func writeDiagnosticReport(_ report: HoldfastDiagnosticReport) throws -> [URL] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostics", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let textURL = directory.appendingPathComponent("\(report.suggestedFileName).txt")
        let jsonURL = directory.appendingPathComponent("\(report.suggestedFileName).json")
        try Data(report.renderedText().utf8).write(to: textURL, options: .atomic)
        try report.jsonData().write(to: jsonURL, options: .atomic)
        return [textURL, jsonURL]
    }

    /// Removes previously exported reports. They contain a description of the
    /// user's rules, so they should not accumulate in a temporary directory.
    func discardExportedDiagnostics() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostics", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
    }
}

extension AppModel {
    /// Clears every Screen Time restriction this app holds, including stores it
    /// can no longer name.
    ///
    /// `ManagedSettings` offers no way to enumerate stores, so a shield written
    /// under an identity the document has since forgotten cannot be reached by
    /// name at all. Revoking Family Controls authorization discards every store
    /// the app owns, which is the only reliable way to clear one. Authorization
    /// is then requested again and the live schedule is rebuilt from scratch.
    ///
    /// This removes all protection for as long as it takes to re-authorize, so
    /// it is deliberately a recovery action rather than an ordinary control.
    func resetAllScreenTimeRestrictions() async -> String {
        let center = AuthorizationCenter.shared
        do {
            try await withCheckedThrowingContinuation { continuation in
                center.revokeAuthorization { result in
                    continuation.resume(with: result)
                }
            }
        } catch {
            return "Screen Time access could not be revoked: \(error.localizedDescription)"
        }

        // The ledger describes stores that no longer exist.
        SharedConfiguration.shieldedWindowStoreNames = []

        do {
            try await center.requestAuthorization(for: .individual)
        } catch {
            refreshAuthorizationAndEnforcement()
            return "Restrictions were cleared, but Screen Time access was not granted again: \(error.localizedDescription). Grant it to resume enforcement."
        }

        refreshAuthorizationAndEnforcement()
        return "All Screen Time restrictions were cleared and the current schedule was reapplied. "
            + "Confirm a rule still blocks during its next window: Apple's selection tokens are tied to the authorisation that issued them."
    }
}

/// What clearing every Screen Time restriction costs right now.
///
/// The reset revokes Family Controls authorization, which removes every
/// shield and anti-uninstall at once, so it is the strongest weakening this
/// app can perform. With nothing holding it stays a confirmation. While any
/// lock, Retreat or lockdown holds, it needs the strictest of their passages;
/// and a hold whose unlock has a wait or checkpoints must be in its unlocked
/// phase first, or the reset would be a way around the wait.
enum ScreenTimeResetGate {
    struct Hold: Equatable {
        var name: String
        var passageWordCount: Int
        /// The hold's own unlock has a delay or daily checkpoints.
        var hasWait: Bool
        /// Its unlock is complete and its edit window is open.
        var isUnlocked: Bool
    }

    enum Requirement: Equatable {
        case confirmation
        case passage(wordCount: Int)
        case unlockFirst(String)
    }

    static func hold(for session: TimedLockdownSession) -> Hold {
        let configuration = session.exitConfiguration
        return Hold(name: "A lockdown",
            passageWordCount: max(configuration.passageWordCount, session.earlyExitPassage.split(separator: " ").count),
            hasWait: configuration.isEnabled && (configuration.unlockDelayDays > 0 || configuration.repeatConfirmations),
            isUnlocked: false)
    }

    static func requirement(for holds: [Hold]) -> Requirement {
        let holding = holds.filter { !$0.isUnlocked }
        guard !holding.isEmpty else { return .confirmation }
        if let waiting = holding.first(where: \.hasWait) {
            return .unlockFirst("\(waiting.name) is locked with a waiting period. Complete its unlock first; clearing Screen Time restrictions must not skip that wait.")
        }
        return .passage(wordCount: min(300, max(20, holding.map(\.passageWordCount).max() ?? 40)))
    }

    /// Recorded for every reset, before access is revoked.
    static func bypassEvent(at now: Date, whileLocked: Bool) -> BypassEvent {
        BypassEvent(
            id: UUID(), groupID: allScreenTimeGroupID,
            groupName: whileLocked ? "All Screen Time restrictions (reset while locked)" : "All Screen Time restrictions (reset)",
            grantedAt: now, expiresAt: now.addingTimeInterval(60), grantedMinutes: 1, source: .emergencyDisable
        )
    }

    static let allScreenTimeGroupID = UUID(uuidString: "00000000-0000-0000-0000-00000000E1E1")!
}

extension AppModel {
    /// Every lock, Retreat and lockdown that holds on this iPhone now.
    func screenTimeResetHolds(now: Date = CloudTrustedTime.now()) -> [ScreenTimeResetGate.Hold] {
        var holds: [ScreenTimeResetGate.Hold] = []
        if lockdownConfiguration.isEnabled {
            holds.append(.init(name: "App-wide change protection", passageWordCount: lockdownConfiguration.passageWordCount,
                hasWait: lockdownConfiguration.unlockDelayDays > 0 || lockdownConfiguration.repeatConfirmations,
                isUnlocked: !isEditingLocked))
        }
        for rule in rules {
            let configuration = ruleLockdownConfiguration(for: rule)
            guard configuration.isEnabled else { continue }
            holds.append(.init(name: "“\(rule.name)”", passageWordCount: configuration.passageWordCount,
                hasWait: configuration.unlockDelayDays > 0 || configuration.repeatConfirmations,
                isUnlocked: !isRuleEditingLocked(rule.id, now: now)))
        }
        for retreat in retreats where retreat.state == .active {
            let policy = retreatChangePolicy(for: retreat.id)
            var unlocked = false
            if case .unlocked = retreatUnlockPhase(for: retreat.id, now: now) { unlocked = true }
            holds.append(.init(name: "The Retreat “\(retreat.name)”",
                passageWordCount: policy?.passageWordCount ?? ScreenTimeResetGate.defaultPassageWordCount,
                hasWait: (policy?.requiresAuthorization ?? false) && ((policy?.unlockDelayDays ?? 0) > 0 || (policy?.repeatConfirmations ?? false)),
                isUnlocked: (policy?.requiresAuthorization ?? false) && unlocked))
        }
        for session in timedLockdowns where session.isActive(at: now) {
            holds.append(ScreenTimeResetGate.hold(for: session))
        }
        return holds
    }

    func screenTimeResetRequirement(now: Date = CloudTrustedTime.now()) -> ScreenTimeResetGate.Requirement {
        ScreenTimeResetGate.requirement(for: screenTimeResetHolds(now: now))
    }

    /// Writes the bypass-history event and tamper-journal entry every reset
    /// leaves, whether or not anything was locked.
    func recordScreenTimeReset(whileLocked: Bool, now: Date = Date()) {
        BypassHistoryStore.record([ScreenTimeResetGate.bypassEvent(at: now, whileLocked: whileLocked)],
            defaults: SharedConfiguration.bypassHistoryDefaults, at: now)
        TamperJournal.shared.record(.screenTimeReset, detail: whileLocked ? "passage typed while locked" : "nothing was locked", at: now)
        TamperJournalCloudMirror.publish(TamperJournal.shared.events())
    }
}

extension ScreenTimeResetGate {
    static let defaultPassageWordCount = 40
}
