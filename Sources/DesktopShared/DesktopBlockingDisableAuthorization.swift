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

    static func makeChallenge(
        for policy: DesktopEnforcementPolicy,
        at now: Date = Date(),
        id: UUID = UUID()
    ) -> DesktopBlockingDisableChallenge {
        DesktopBlockingDisableChallenge(
            id: id,
            policyRevision: policy.revision,
            requiredPassage: DesktopRemovalGate.passage(
                wordCount: passageWordCount(for: policy),
                seed: id
            ),
            issuedAt: now,
            expiresAt: now.addingTimeInterval(challengeLifetime)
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
    }

    enum Action: String, CaseIterable, Sendable {
        case resetEnforcement
        case retryDisable
        case openSystemSettings
        case cancelEnable
        case removeNetworkExtension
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
            return !state.isRemoving && state.phase != .notInstalled && !state.isResettingEnforcement
        }
    }

    static func offeredActions(in state: State) -> [Action] {
        Action.allCases.filter { offers($0, in: state) }
    }
}
