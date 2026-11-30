import Foundation

/// Bind the wait/checkpoints to the saved policy, never to an editor draft.
struct DesktopRuleEditUnlock: Codable {
    var policy: DesktopLockdownPolicy
    var process: UnlockProcess
    /// Seeds this request's passage. Fresh for every unlock request and kept
    /// for its life, so a checkpoint asks for the same passage the request
    /// started with. Nil for records written before it existed, which keep
    /// the old group-ID seed until they end.
    var passageSeed: UUID? = nil

    init(policy: DesktopLockdownPolicy, process: UnlockProcess, passageSeed: UUID? = nil) {
        self.policy = policy
        self.process = process
        self.passageSeed = passageSeed
    }

    /// The seed for the passage `ruleID` asks for now. A live request (waiting,
    /// at a checkpoint, or open) keeps its own seed; otherwise the next
    /// request gets a new random one, held in `pending` until it starts.
    static func passageSeed(
        ruleID: UUID,
        unlock: DesktopRuleEditUnlock?,
        phase: UnlockPhase,
        pending: inout [UUID: UUID],
        makeSeed: () -> UUID = UUID.init
    ) -> UUID {
        switch phase {
        case .waiting, .confirmationDue, .unlocked:
            if let unlock { return unlock.passageSeed ?? ruleID }
        case .idle, .cancelled:
            break
        }
        if let seed = pending[ruleID] { return seed }
        let seed = makeSeed()
        pending[ruleID] = seed
        return seed
    }

    static func configuration(_ policy: DesktopLockdownPolicy) -> LockdownConfiguration {
        var config = LockdownConfiguration()
        config.isEnabled = policy.severity != "none"
        config.unlockDelayDays = policy.severity == "passageOnly" ? 0 : max(0, policy.unlockDelayDays)
        config.repeatConfirmations = policy.severity == "repeatedConfirmations"
        config.passageWordCount = min(300, max(20, policy.passageWordCount))
        config.confirmationWindowHours = max(1, policy.confirmationWindowHours)
        config.editWindowHours = max(1, policy.editWindowHours)
        return config
    }

    func phase(for current: DesktopLockdownPolicy, at now: Date) -> UnlockPhase {
        guard policy == current else { return .idle }
        return Lockdown.phase(of: process, configuration: Self.configuration(current), at: now)
    }

    /// A rule's edit window must never authorize a weaker unrelated rule.
    static func canAuthorize(ruleID: UUID, existing: DesktopEnforcementPolicy,
                             proposed: DesktopEnforcementPolicy) -> Bool {
        var comparison = proposed
        comparison.weakeningAuthorizationExpiresAt = nil
        comparison.rules.removeAll { $0.id == ruleID }
        if let old = existing.rules.first(where: { $0.id == ruleID }) {
            comparison.rules.append(old)
        }
        guard comparison.lockdownSessions == existing.lockdownSessions else { return false }
        return DesktopPolicyRestrictionEvaluator.canReplace(existing: existing, with: comparison)
    }
}
