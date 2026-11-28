import Foundation

/// A transient confirmation shown by the ordinary macOS disable button.
/// Emergency recovery remains a separate, immediate path because a broken
/// network filter must never require internet access or a long workflow to stop.
struct DesktopBlockingDisableChallenge: Equatable, Identifiable, Sendable {
    var id: UUID
    var policyRevision: UInt64
    var requiredPassage: String
    var issuedAt: Date
    var expiresAt: Date
    /// Decided when the challenge is issued, so the person reads which kind
    /// of off it is before typing, and the passage they typed buys exactly that.
    var mode: DesktopBlockingDisableGate.Mode = .persistent
}

/// What is holding this Mac right now, for the escape hatches that turn the
/// whole filter off (passage disable, Network Extension removal).
///
/// Built from the published policy (enabled locked groups and active lockdown
/// sessions) plus the change policies of Retreats running now, which the app
/// supplies. Pure, so the decisions built on it are unit tested.
struct DesktopCommitmentHold: Equatable, Sendable {
    var lockedRules: [DesktopLockdownPolicy] = []
    var sessions: [DesktopLockdownPolicy] = []
    var retreats: [CloudRetreatChangePolicy] = []

    static let none = DesktopCommitmentHold()

    static func current(
        policy: DesktopEnforcementPolicy,
        runningRetreats: [CloudRetreatChangePolicy],
        at now: Date
    ) -> DesktopCommitmentHold {
        DesktopCommitmentHold(
            lockedRules: policy.rules.filter { $0.isEnabled && $0.lockdown.severity != "none" }.map(\.lockdown),
            sessions: (policy.lockdownSessions ?? []).filter { $0.endsAt > now }.map(\.lockdown),
            retreats: runningRetreats
        )
    }

    /// Any lock, lockdown session or running Retreat.
    var isLocked: Bool { !lockedRules.isEmpty || !sessions.isEmpty || !retreats.isEmpty }

    /// A lock that asks for more than a passage: a delay or checkpoints, or
    /// any active lockdown session or running Retreat.
    var hasDelayOrCheckpoints: Bool {
        !sessions.isEmpty || !retreats.isEmpty || lockedRules.contains {
            $0.severity == "repeatedConfirmations" || ($0.severity != "passageOnly" && $0.unlockDelayDays > 0)
        }
    }

    /// The longest passage any of them asks for (0 when nothing is locked).
    var strictestPassageWordCount: Int {
        (lockedRules.map(\.passageWordCount) + sessions.map(\.passageWordCount) + retreats.map(\.passageWordCount))
            .max() ?? 0
    }

    var longestDelayDays: Int {
        (lockedRules.map(\.unlockDelayDays) + sessions.map(\.unlockDelayDays) + retreats.map(\.unlockDelayDays)).max() ?? 0
    }

    /// The shortest edit window is the stricter one.
    var shortestEditWindowHours: Int {
        (lockedRules.map(\.editWindowHours) + sessions.map(\.editWindowHours) + retreats.map(\.editWindowHours)).min() ?? 1
    }

    /// Plain words for what holds, used in host-written explanations.
    var summary: String {
        var parts: [String] = []
        if !lockedRules.isEmpty { parts.append(lockedRules.count == 1 ? "a locked Blocking Group" : "\(lockedRules.count) locked Blocking Groups") }
        if !sessions.isEmpty { parts.append(sessions.count == 1 ? "a running lockdown" : "\(sessions.count) running lockdowns") }
        if !retreats.isEmpty { parts.append(retreats.count == 1 ? "a running Retreat" : "\(retreats.count) running Retreats") }
        switch parts.count {
        case 0: return "nothing is locked"
        case 1: return parts[0]
        default: return parts.dropLast().joined(separator: ", ") + " and " + parts.last!
        }
    }
}

enum DesktopBlockingDisableGate {
    enum Validation: String, Equatable, Sendable {
        case authorized
        case expired
        case notYetValid
        case policyChanged
        case passageMismatch
    }

    static let challengeLifetime: TimeInterval = 30 * 60
    static let defaultPassageWordCount = 40
    static let passageWordCountRange = 20...300
    /// How long a passage disable (or a launch-option safety valve) lasts
    /// while something holds this Mac: a lock with a delay or checkpoints, an
    /// active lockdown session or a running Retreat. The single constant for
    /// that duration everywhere; a test pins it.
    static let timeBoxedPause: TimeInterval = 10 * 60

    enum Mode: Equatable, Sendable {
        /// Off until the person turns it back on (nothing with a delay holds).
        case persistent
        /// Off for this long, then the filter re-arms on its own.
        case timeBoxed(TimeInterval)
    }

    /// The passage disable stays the always-available way out (connectivity
    /// comes first), but while a commitment with a wait holds, it is a pause
    /// that ends on its own rather than an off switch.
    static func mode(for hold: DesktopCommitmentHold) -> Mode {
        hold.hasDelayOrCheckpoints ? .timeBoxed(timeBoxedPause) : .persistent
    }

    /// The strictest of every locked group, lockdown session and running
    /// Retreat, never below the deliberate default.
    static func passageWordCount(for hold: DesktopCommitmentHold) -> Int {
        let configured = max(defaultPassageWordCount, hold.strictestPassageWordCount)
        return min(passageWordCountRange.upperBound, max(passageWordCountRange.lowerBound, configured))
    }

    /// Host-written explanation shown before the passage.
    static func explanation(for mode: Mode, hold: DesktopCommitmentHold, at now: Date) -> (title: String, detail: String) {
        switch mode {
        case .persistent:
            return ("Disable web blocking",
                    "Web blocking stays off on this Mac until you turn it on again. This is recorded in bypass history. Type the passage; you have 30 minutes.")
        case let .timeBoxed(duration):
            let minutes = Int((duration / 60).rounded())
            let returns = now.addingTimeInterval(duration).formatted(date: .omitted, time: .shortened)
            return ("Pause web blocking for \(minutes) minutes",
                    "Blocking returns in \(minutes) minutes (about \(returns) after you finish the passage), because \(hold.summary) holds this Mac. It comes back on its own while Holdfast is open, or as soon as Holdfast next opens. Each use within 24 hours doubles the next passage. This is recorded in bypass history. Type the passage; you have 30 minutes.")
        }
    }

    /// Disabling the provider weakens every enabled rule, including rules whose
    /// next schedule has not begun. The strictest configured passage therefore
    /// wins; an entirely unlocked policy still requires a deliberate default.
    static func passageWordCount(for policy: DesktopEnforcementPolicy) -> Int {
        let configured = policy.rules
            .filter { $0.isEnabled && $0.lockdown.severity != "none" }
            .map(\.lockdown.passageWordCount)
            .max() ?? defaultPassageWordCount
        return min(passageWordCountRange.upperBound, max(passageWordCountRange.lowerBound, configured))
    }

    /// `priorUses`: pauses (passage or launch option) in the rolling 24 hours
    /// before this one, from `DesktopDisablePassageGrowth`. Only a pause grows.
    static func makeChallenge(
        for policy: DesktopEnforcementPolicy,
        hold: DesktopCommitmentHold? = nil,
        priorUses: Int = 0,
        at now: Date = Date(),
        id: UUID = UUID()
    ) -> DesktopBlockingDisableChallenge {
        let base = hold.map { max(passageWordCount(for: policy), passageWordCount(for: $0)) } ?? passageWordCount(for: policy)
        let mode = hold.map(mode(for:)) ?? .persistent
        let words = mode == .persistent ? base : DesktopDisablePassageGrowth.wordCount(base: base, priorUses: priorUses)
        return DesktopBlockingDisableChallenge(
            id: id,
            policyRevision: policy.revision,
            requiredPassage: DesktopRemovalGate.passage(
                wordCount: words,
                seed: id
            ),
            issuedAt: now,
            expiresAt: now.addingTimeInterval(challengeLifetime),
            mode: mode
        )
    }

    static func validate(
        typedPassage: String,
        challenge: DesktopBlockingDisableChallenge,
        currentPolicy: DesktopEnforcementPolicy,
        at now: Date = Date()
    ) -> Validation {
        guard now >= challenge.issuedAt else { return .notYetValid }
        guard now < challenge.expiresAt else { return .expired }
        guard currentPolicy.revision == challenge.policyRevision else { return .policyChanged }
        guard !challenge.requiredPassage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              DesktopRemovalGate.passageMatches(
            typedPassage,
            requiredPassage: challenge.requiredPassage
        ) else { return .passageMismatch }
        return .authorized
    }
}

/// The recovery steps the Mac enforcement panel offers, and the single rule
/// that decides each one. The shared-interface snapshot builds its list from
/// `offers`, and the command handler refuses any id `offers` does not allow in
/// the current state, so an action can never be accepted where it is not shown.
enum DesktopEnforcementActionGate {
    enum Phase: Equatable, Sendable {
        case notInstalled
        case awaitingApproval
        case activating
        case other
    }

    struct State: Equatable, Sendable {
        var phase: Phase
        var isBlockingDisabled: Bool
        var hasDeliveryError: Bool
        var activationSafetyRequiresRestart: Bool
        var isResettingEnforcement: Bool
        var isRemoving: Bool
        /// True once the filter has run on this Mac. See
        /// `MacEnforcementSafetyPersistence.filterHasBeenEnabledKey`.
        var filterHasBeenEnabledBefore: Bool
        /// A locked group, lockdown session or running Retreat holds this Mac.
        var isLocked: Bool = false
        /// The filter is not doing its job (a recovery warning, a delivery
        /// error, or the activation safety latch). Removal must then stay
        /// immediate: a broken filter must always be removable.
        var filterUnhealthy: Bool = false
        /// Where a delayed removal request stands.
        var removalRequest: RemovalRequest = .none
    }

    enum RemovalRequest: Equatable, Sendable {
        case none
        case waiting
        case ready
    }

    enum Action: String, CaseIterable, Sendable {
        case resetEnforcement
        case retryDisable
        case openSystemSettings
        case cancelEnable
        /// Immediate removal with a passage generated per request. Offered
        /// when nothing is locked, or when the filter is unhealthy.
        case removeNetworkExtension
        /// Starts the delayed removal (`DesktopRemovalGate`) while something
        /// is locked and the filter is healthy. Nothing is torn down.
        case requestRemoval
        case cancelRemovalRequest
        /// The delay has run: type the passage to remove.
        case completeRemoval
    }

    enum CancelEnable: Equatable, Sendable {
        case unavailable
        /// A first activation stuck before the filter ever ran: backing out
        /// weakens nothing, so it stays one click.
        case immediate
        /// The filter was already enforcing here. A re-activation (a policy
        /// update, a relaunch) passes through `.activating` too, and must not
        /// become a passage-free off switch.
        case requiresPassage
    }

    static func cancelEnable(in state: State) -> CancelEnable {
        guard !state.isRemoving, !state.isBlockingDisabled,
              state.phase == .awaitingApproval || state.phase == .activating else { return .unavailable }
        return state.filterHasBeenEnabledBefore ? .requiresPassage : .immediate
    }

    static func offers(_ action: Action, in state: State) -> Bool {
        switch action {
        case .resetEnforcement:
            // Keeps blocking off; it only clears the app's own safety latch.
            return state.activationSafetyRequiresRestart
        case .retryDisable:
            // Repeats a disable that is already the desired state; it can
            // never turn an enforcing filter off.
            return state.isBlockingDisabled && state.hasDeliveryError
        case .openSystemSettings:
            return !state.isRemoving && state.phase == .awaitingApproval
        case .cancelEnable:
            return cancelEnable(in: state) != .unavailable
        case .removeNetworkExtension:
            return canRemoveAtAll(state) && (!state.isLocked || state.filterUnhealthy)
        case .requestRemoval:
            return canRemoveAtAll(state) && state.isLocked && !state.filterUnhealthy && state.removalRequest == .none
        case .cancelRemovalRequest:
            return !state.isRemoving && state.removalRequest != .none
        case .completeRemoval:
            return canRemoveAtAll(state) && state.removalRequest == .ready
        }
    }

    private static func canRemoveAtAll(_ state: State) -> Bool {
        !state.isRemoving && state.phase != .notInstalled && !state.isResettingEnforcement
    }

    static func offeredActions(in state: State) -> [Action] {
        Action.allCases.filter { offers($0, in: state) }
    }
}


// MARK: - Disabled intent (where "the filter is off on purpose" is recorded)

/// Why blocking is off, kept in the protected ledger (`MacLockLedger`).
///
/// The controller still mirrors a plain `desktop-enforcement.blocking-disabled`
/// flag in the app's preferences for diagnostics, but at launch only this
/// record (or the activation safety latch) can keep the filter off. A
/// "disabled" flag found only in the plist is tampering: journaled and ignored.
struct DesktopDisableIntent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Off until turned on again: a passage disable with nothing holding,
        /// or a disable the controller made for connectivity safety.
        case persistent
        /// A pause that re-arms on its own at `rearmAt`.
        case timeBoxed
    }

    var kind: Kind
    var since: Date
    var rearmAt: Date?
    var clockAtStart: SystemClockReading
    /// What turned it off, for the journal and diagnostics.
    var source: String

    static func persistent(source: String, at now: Date, clock: SystemClockReading) -> Self {
        DesktopDisableIntent(kind: .persistent, since: now, rearmAt: nil, clockAtStart: clock, source: source)
    }

    static func timeBoxed(_ duration: TimeInterval, source: String, at now: Date, clock: SystemClockReading) -> Self {
        DesktopDisableIntent(kind: .timeBoxed, since: now, rearmAt: now.addingTimeInterval(max(0, duration)),
                             clockAtStart: clock, source: source)
    }
}

enum DesktopDisableIntentGate {
    static let ledgerKey = "desktop-enforcement.disable-intent.v1"
    /// Set once the plain-defaults flag of an older build has been carried
    /// over (or found absent). After that the plist flag alone means nothing.
    static let migratedKey = "desktop-enforcement.disable-intent.migrated.v1"

    static func load(from ledger: any KeyValueLedger) -> DesktopDisableIntent? {
        ledger.data(forKey: ledgerKey).flatMap { try? JSONDecoder().decode(DesktopDisableIntent.self, from: $0) }
    }

    static func save(_ intent: DesktopDisableIntent?, to ledger: any KeyValueLedger) {
        guard let intent else { ledger.removeObject(forKey: ledgerKey); return }
        ledger.set(try? JSONEncoder().encode(intent), forKey: ledgerKey)
    }

    /// True once a time-boxed pause has run its course. Re-arming makes the
    /// filter stronger, so the *larger* plausible elapsed time is used: the
    /// wall clock, or within one boot the continuous clock, whichever is more.
    /// Moving the clock forward re-arms sooner; moving it back cannot hold the
    /// pause open within a boot, and a wall clock behind the start (moved back
    /// across a reboot) re-arms at once.
    static func isExpired(_ intent: DesktopDisableIntent, at now: Date, clock: SystemClockReading) -> Bool {
        guard intent.kind == .timeBoxed, let rearmAt = intent.rearmAt else { return false }
        let duration = rearmAt.timeIntervalSince(intent.since)
        let wall = now.timeIntervalSince(intent.since)
        if wall < -TrustedClock.tolerance { return true }
        var elapsed = wall
        if !clock.bootIdentifier.isEmpty, clock.bootIdentifier == intent.clockAtStart.bootIdentifier {
            elapsed = max(wall, clock.continuousUptime - intent.clockAtStart.continuousUptime)
        }
        return elapsed >= duration
    }

    /// When the pause ends, on the wall clock, for display.
    static func rearmDisplayDate(_ intent: DesktopDisableIntent, at now: Date, clock: SystemClockReading) -> Date? {
        guard intent.kind == .timeBoxed, let rearmAt = intent.rearmAt else { return nil }
        if !clock.bootIdentifier.isEmpty, clock.bootIdentifier == intent.clockAtStart.bootIdentifier {
            let remaining = rearmAt.timeIntervalSince(intent.since) - (clock.continuousUptime - intent.clockAtStart.continuousUptime)
            return min(rearmAt, now.addingTimeInterval(max(0, remaining)))
        }
        return rearmAt
    }

    struct LaunchResolution: Equatable, Sendable {
        /// Keep blocking off at launch (before the activation latch, which is
        /// decided separately and always honoured).
        var disabled: Bool
        /// The record to keep in the ledger.
        var intent: DesktopDisableIntent?
        /// The plist said disabled with no record behind it: journal, ignore.
        var ignoredPlistFlag: Bool
        /// An older build's plist flag was carried over this once.
        var migratedLegacyFlag: Bool
        /// A time-boxed pause ended while the app was not running.
        var rearmNow: Bool
    }

    static func resolveLaunch(
        intent: DesktopDisableIntent?,
        plistSaysDisabled: Bool,
        alreadyMigrated: Bool,
        at now: Date,
        clock: SystemClockReading
    ) -> LaunchResolution {
        if let intent {
            if isExpired(intent, at: now, clock: clock) {
                return LaunchResolution(disabled: false, intent: nil, ignoredPlistFlag: false, migratedLegacyFlag: false, rearmNow: true)
            }
            return LaunchResolution(disabled: true, intent: intent, ignoredPlistFlag: false, migratedLegacyFlag: false, rearmNow: false)
        }
        guard plistSaysDisabled else {
            return LaunchResolution(disabled: false, intent: nil, ignoredPlistFlag: false, migratedLegacyFlag: false, rearmNow: false)
        }
        if !alreadyMigrated {
            // First launch of a build with the ledger record: an older build
            // kept the off state only in the plist. Carry it over once, so an
            // upgrade never turns a filter back on that someone switched off
            // to get their connection back.
            return LaunchResolution(disabled: true,
                intent: .persistent(source: "migrated-from-preferences", at: now, clock: clock),
                ignoredPlistFlag: false, migratedLegacyFlag: true, rearmNow: false)
        }
        return LaunchResolution(disabled: false, intent: nil, ignoredPlistFlag: true, migratedLegacyFlag: false, rearmNow: false)
    }

    /// How a new off request combines with the record already there. A
    /// persistent record is never shortened into a pause; a pause may be
    /// replaced by a newer pause (each one is a recorded bypass); a safety or
    /// passage persistent off replaces nothing that is already there unless
    /// it is the person's own persistent passage disable.
    static func combine(existing: DesktopDisableIntent?, new: DesktopDisableIntent, overridesPause: Bool) -> DesktopDisableIntent {
        guard let existing else { return new }
        switch (existing.kind, new.kind) {
        case (.persistent, _): return existing
        case (.timeBoxed, .timeBoxed): return new
        case (.timeBoxed, .persistent): return overridesPause ? new : existing
        }
    }
}

/// The activation safety latch lives in plain preferences, where shell
/// diagnostics read it. The controller also mirrors each latch it writes into
/// the protected ledger, so a latch it did not write (set by hand to the
/// current boot) can be told apart. Such a latch is still honoured, because
/// connectivity comes first, but it is journaled and counted as a bypass.
enum DesktopActivationLatchMirror {
    static let ledgerKey = "desktop-enforcement.activation-safety.mirror.v1"

    struct Fingerprint: Codable, Equatable, Sendable {
        var bootSessionIdentifier: String?
        var triggeredAt: TimeInterval
        var reason: String
    }

    static func fingerprint(_ record: MacFilterActivationSafetyRecord) -> Fingerprint {
        Fingerprint(bootSessionIdentifier: record.bootSessionIdentifier,
                    triggeredAt: record.triggeredAt.timeIntervalSince1970.rounded(),
                    reason: record.reason)
    }

    static func save(_ record: MacFilterActivationSafetyRecord?, to ledger: any KeyValueLedger) {
        guard let record else { ledger.removeObject(forKey: ledgerKey); return }
        ledger.set(try? JSONEncoder().encode(fingerprint(record)), forKey: ledgerKey)
    }

    /// True when the plist latch has no matching record from the controller.
    static func isForeign(_ record: MacFilterActivationSafetyRecord, ledger: any KeyValueLedger) -> Bool {
        guard let data = ledger.data(forKey: ledgerKey),
              let stored = try? JSONDecoder().decode(Fingerprint.self, from: data) else { return true }
        return stored != fingerprint(record)
    }
}

/// Repeated pauses cost more: each pause within a rolling 24 hours doubles the
/// passage from the previous one, up to the temporary-access backoff's cap.
/// The record reuses `TemporaryAllowanceBackoff`'s history under the synthetic
/// all-web-blocks id and lives in `MacLockLedger`, so editing the preferences
/// plist cannot reset it. It decays back to the base after 24 hours without a
/// use. A launch-option valve asks for no passage but still counts as a use.
enum DesktopDisablePassageGrowth {
    static let windowDays = 1
    static var id: UUID { BypassEvent.allWebBlocksGroupID }

    static func priorUses(ledger: any KeyValueLedger, at now: Date) -> Int {
        TemporaryAllowanceBackoff.history(for: id, defaults: ledger)?.count(at: now, resetDays: windowDays) ?? 0
    }

    static func wordCount(base: Int, priorUses: Int) -> Int {
        var words = max(1, base)
        for _ in 0..<max(0, priorUses) {
            words *= 2
            if words >= TemporaryAllowanceBackoff.maximumWords { return TemporaryAllowanceBackoff.maximumWords }
        }
        return min(TemporaryAllowanceBackoff.maximumWords, words)
    }

    static func recordUse(ledger: any KeyValueLedger, at now: Date) {
        TemporaryAllowanceBackoff.recordRollingUse(for: id, resetDays: windowDays, at: now, defaults: ledger)
    }
}
