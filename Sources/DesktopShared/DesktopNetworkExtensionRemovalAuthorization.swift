import Foundation

/// The immediate way to remove the macOS Network Extension.
///
/// Offered only when nothing holds this Mac (no locked group, lockdown session
/// or running Retreat), or when the filter is unhealthy: a broken filter must
/// always be removable at once. While something is locked and the filter is
/// healthy, removal goes through the delayed `DesktopRemovalGate` instead (see
/// `DesktopEnforcementActionGate`).
///
/// The passage used to be one fixed, publicly known text. It is now generated
/// for each request from the removal vocabulary, so it cannot be pasted from
/// anywhere; `explanation` keeps the safety information it carried.
struct DesktopNetworkExtensionRemovalChallenge: Equatable, Identifiable, Sendable {
    var id: UUID
    var requiredPassage: String
    var issuedAt: Date
    var expiresAt: Date
}

enum DesktopNetworkExtensionRemovalGate {
    enum Validation: String, Equatable, Sendable {
        case authorized
        case passageMismatch = "passage-mismatch"
        case expired
        /// Something is locked and the filter is healthy: use the delayed removal.
        case notAllowed = "not-allowed"
    }

    static let passageWordCount = 80
    static let challengeLifetime: TimeInterval = 30 * 60

    /// What removal does, shown next to the passage.
    static let explanation = "Removing the Holdfast network extension stops filtering on this Mac. Blocked sites become available, and your groups cannot control network traffic until the extension is installed and approved again. macOS may ask for an administrator password or approval, and removal may not finish until this Mac restarts. This is recorded in bypass history."

    static func makeChallenge(at now: Date = Date(), id: UUID = UUID()) -> DesktopNetworkExtensionRemovalChallenge {
        DesktopNetworkExtensionRemovalChallenge(
            id: id,
            requiredPassage: DesktopRemovalGate.passage(wordCount: passageWordCount, seed: id),
            issuedAt: now,
            expiresAt: now.addingTimeInterval(challengeLifetime)
        )
    }

    static func validate(
        typedPassage: String,
        challenge: DesktopNetworkExtensionRemovalChallenge,
        at now: Date = Date()
    ) -> Validation {
        guard now >= challenge.issuedAt, now < challenge.expiresAt else { return .expired }
        guard !challenge.requiredPassage.isEmpty,
              DesktopRemovalGate.passageMatches(typedPassage, requiredPassage: challenge.requiredPassage) else {
            return .passageMismatch
        }
        return .authorized
    }
}
