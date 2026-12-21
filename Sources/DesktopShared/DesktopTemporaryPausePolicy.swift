import Foundation

extension DesktopEnforcementPolicy {
    /// Treats the daemon's root-owned file as an untrusted request. Only an
    /// active, structurally valid record bound to a rule of this authenticated
    /// policy that explicitly opted in and has not changed since the grant
    /// (`temporaryPauseFingerprint`) can affect the effective rule set.
    func validatedTemporaryPauseExpirations(
        from pauses: [BlockPageTemporaryPause],
        at now: Date = Date()
    ) -> [UUID: Date] {
        var result: [UUID: Date] = [:]
        let forced = sessionForcedRuleIDs(at: now)
        for pause in pauses {
            guard !forced.contains(pause.ruleID),
                  pause.isStructurallyValid(),
                  pause.isActive(at: now),
                  let rule = rules.first(where: { $0.id == pause.ruleID }),
                  rule.lockdown.allowsTimeExtensions,
                  !rule.lockdown.needsNativeTemporaryAccess,
                  rule.browserPausesVoidBefore.map({ pause.grantedAt > $0 }) ?? true,
                  pause.policyFingerprint == temporaryPauseFingerprint(for: rule.id)
            else { continue }

            // The group's session maximum bounds the whole unbroken run of
            // block-page pauses, from its first grant (as DesktopPauseBound
            // does for the native path). A record from an older helper has no
            // session start and is bounded on its own.
            let maximum = rule.lockdown.effectiveMaximumTemporaryAccessMinutes
            guard maximum > 0 else { continue }
            let start = min(pause.sessionStartedAt ?? pause.grantedAt, pause.grantedAt)
            let bounded = min(pause.expiresAt, start.addingTimeInterval(TimeInterval(maximum) * 60))
            guard bounded > now else { continue }
            // The writer stores one record per rule. If a hand-edited document
            // contains duplicates, use the shorter authorization instead of
            // allowing malformed input to lengthen access.
            result[rule.id] = min(result[rule.id] ?? bounded, bounded)
        }
        return result
    }
}
