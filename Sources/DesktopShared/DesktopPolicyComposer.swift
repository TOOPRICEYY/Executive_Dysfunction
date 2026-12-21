import Foundation

/// Builds the policy the Mac app publishes from one state, with every clock
/// read passed in as `now`.
///
/// Publishing is gated on `hasSameContent`: a new revision makes the app save
/// the filter configuration, which restarts the filter, and until it reports
/// the new revision the dashboard reads "Filter is behind". So the same state
/// must compose to the same policy at any `now` that crosses no boundary (a
/// pause, pass, Retreat or lockdown starting or ending). Anything derived from
/// `now` itself, such as a remaining duration, must never reach the policy.
enum DesktopPolicyComposer {
    struct Inputs {
        /// The groups enforced on this Mac (Baseline plus running Retreats).
        var cloudRules: [CloudRulePreference]
        var temporaryPauses: [UUID: Date] = [:]
        var temporaryPauseAuthorizationIDs: [UUID: String] = [:]
        var pendingTemporaryPauses: [UUID: DateInterval] = [:]
        /// This Mac's running hall pass and peeks.
        var localPasses: [LocalPass] = []
        /// Retreat groups with their planned interval, including upcoming ones.
        var scheduledRetreats: [CloudPreferencesDocument.ScheduledRetreatRule] = []
        /// Baseline groups never take a Retreat's planned interval.
        var baselineIDs: Set<UUID> = []
        /// When "Resume blocking" last ended a rule's block-page pause.
        var browserPausesVoidBefore: [UUID: Date] = [:]
    }

    /// The normalized rules, Retreat intervals applied.
    static func blockProfile(_ inputs: Inputs, now: Date) -> DesktopBlockProfile {
        var profile = DesktopBlockProfile(
            cloudRules: inputs.cloudRules,
            temporaryPauses: inputs.temporaryPauses,
            temporaryPauseAuthorizationIDs: inputs.temporaryPauseAuthorizationIDs,
            pendingTemporaryPauses: inputs.pendingTemporaryPauses,
            localPasses: inputs.localPasses,
            now: now
        )
        for index in profile.rules.indices {
            profile.rules[index].browserPausesVoidBefore = inputs.browserPausesVoidBefore[profile.rules[index].id]
        }
        // Give Retreat groups their planned interval, and include Retreats that
        // start soon, so the filter starts and ends them on time by itself.
        guard !inputs.scheduledRetreats.isEmpty else { return profile }
        var byID = Dictionary(
            profile.rules.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        for entry in inputs.scheduledRetreats where !inputs.baselineIDs.contains(entry.rule.id) {
            if let index = byID[entry.rule.id] {
                profile.rules[index].activeFrom = entry.start
                profile.rules[index].activeUntil = entry.end
            } else if var upcoming = DesktopBlockProfile(cloudRules: [entry.rule]).rules.first {
                upcoming.activeFrom = entry.start
                upcoming.activeUntil = entry.end
                byID[upcoming.id] = profile.rules.count
                profile.rules.append(upcoming)
            }
        }
        return profile
    }

    /// Keeps the narrow lockdown-cancellation authorization through its
    /// original deadline, so a sleeping provider cannot miss a short-lived
    /// cancellation publish, and adds sessions cancelled since.
    static func cancellation(
        previous: DesktopLockdownCancellationAuthorization?,
        cancelledLockdownEnds: [UUID: Date],
        now: Date
    ) -> DesktopLockdownCancellationAuthorization? {
        var cancellation = previous
        if let value = cancellation, value.expiresAt <= now { cancellation = nil }
        let unexpired = cancelledLockdownEnds.filter { $0.value > now }
        if let end = unexpired.values.max() {
            cancellation = DesktopLockdownCancellationAuthorization(
                sessionIDs: (cancellation?.sessionIDs ?? []).union(unexpired.keys),
                expiresAt: max(cancellation?.expiresAt ?? end, end))
        }
        return cancellation
    }

    static func policy(
        profile: DesktopBlockProfile,
        revision: UInt64,
        issuedAt: Date,
        weakeningAuthorizationExpiresAt: Date?,
        lockdownSessions: [DesktopLockdownSession],
        cancellation: DesktopLockdownCancellationAuthorization?
    ) -> DesktopEnforcementPolicy {
        var policy = DesktopEnforcementPolicy(
            blockProfile: profile,
            revision: revision,
            issuedAt: issuedAt,
            weakeningAuthorizationExpiresAt: weakeningAuthorizationExpiresAt,
            lockdownSessions: lockdownSessions.isEmpty ? nil : lockdownSessions
        )
        policy.lockdownCancellationAuthorization = cancellation
        return policy
    }

    /// A new revision only when the content differs from what was published.
    static func needsNewRevision(_ candidate: DesktopEnforcementPolicy, lastPublished: DesktopEnforcementPolicy?) -> Bool {
        guard let lastPublished else { return true }
        return !candidate.hasSameContent(as: lastPublished)
    }
}
