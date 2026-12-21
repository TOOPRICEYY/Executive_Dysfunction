import CryptoKit
import Foundation
import OSLog
import Security

enum DesktopEnforcementConstants {
    static let appGroupIdentifier = "group.com.GabrielPrice.ExecutiveDysfunction"
    // Keep this prefix aligned with DEVELOPMENT_TEAM in project.yml. It is
    // intentionally explicit because Keychain APIs don't expand build-setting
    // syntax at runtime.
    static let teamIdentifier = "7GXNZJMGPD"
    static let containingAppIdentifier = "com.GabrielPrice.ExecutiveDysfunction"
    /// `NEMachServiceName` in the filter's Info.plist.
    static let filterMachServiceName = "group.com.GabrielPrice.ExecutiveDysfunction.WebFilter"
    static let keychainAccessGroup = "7GXNZJMGPD.com.GabrielPrice.ExecutiveDysfunction.shared"
    static let policyFileName = "desktop-enforcement-policy.json"
    static let keychainService = "com.GabrielPrice.ExecutiveDysfunction.desktop-policy"
    static let keychainAccount = "policy-authentication-key.v1"
    static let webFilterExtensionIdentifier = "com.GabrielPrice.ExecutiveDysfunction.WebFilter"

    /// Blocking these common encrypted-DNS endpoints while a web rule is
    /// active prevents browsers from trivially bypassing inspected DNS. This
    /// is deliberately conservative; custom DoH endpoints remain a reason to
    /// use Fortress mode or an MDM-enforced resolver for maximum assurance.
    static let encryptedDNSProviderDomains: Set<String> = [
        "cloudflare-dns.com", "dns.google", "dns.quad9.net",
        "doh.opendns.com", "dns.nextdns.io", "doh.cleanbrowsing.org",
        "one.one.one.one", "dns.adguard-dns.com", "dns-family.adguard.com",
        "dns-unfiltered.adguard.com"
    ]
}

struct DesktopEnforcementPolicy: Codable, Equatable {
    var schemaVersion = 1
    var revision: UInt64
    var issuedAt: Date
    var rules: [DesktopEnforcementRule]
    /// Set only after the local passage/delay workflow has completed. It is
    /// covered by the policy HMAC and deliberately absent from normal saves.
    var weakeningAuthorizationExpiresAt: Date?
    /// Time-boxed commitments holding block lists on. Optional so policies
    /// written before sessions existed still decode.
    var lockdownSessions: [DesktopLockdownSession]?
    /// Shared cancellation cannot authorize unrelated rule weakening.
    var lockdownCancellationAuthorization: DesktopLockdownCancellationAuthorization? = nil
    /// The build (CFBundleVersion) of the app that published this policy. The
    /// filter refuses a policy from an app build older than one it has
    /// already accepted (`DesktopPublisherBuildFloor`). Optional so policies
    /// from older builds decode; not part of `hasSameContent`.
    var publisherBuild: Int? = nil

    static let empty = DesktopEnforcementPolicy(
        revision: 0,
        issuedAt: .distantPast,
        rules: [],
        weakeningAuthorizationExpiresAt: nil,
        lockdownSessions: nil
    )

    func blocksDomain(_ rawDomain: String, at date: Date = Date()) -> Bool {
        let domain = Self.normalizedDomain(rawDomain)
        guard !domain.isEmpty else { return false }
        return activeRules(at: date).contains { rule in
            switch rule.enforcementMode {
            case .blockList:
                rule.domains.contains { Self.domain(domain, matches: $0) }
            case .fortressAllowList:
                !rule.domains.contains { Self.domain(domain, matches: $0) }
            }
        }
    }

    /// True only when a block-list rule names this domain. Fortress's
    /// default-deny is deliberately excluded, so callers can tell "the user
    /// asked for this to be blocked" apart from "nothing allowed it yet".
    func blocksDomainExplicitly(_ rawDomain: String, at date: Date = Date()) -> Bool {
        let domain = Self.normalizedDomain(rawDomain)
        guard !domain.isEmpty else { return false }
        return activeRules(at: date).contains { rule in
            rule.enforcementMode == .blockList
                && rule.domains.contains { Self.domain(domain, matches: $0) }
        }
    }

    func blocksApplication(signingIdentifier: String?, executablePath: String, at date: Date = Date()) -> Bool {
        let identifier = signingIdentifier?.lowercased() ?? ""
        let path = executablePath.lowercased()

        // Never interfere with Apple system components or the enforcement stack.
        if path.hasPrefix("/system/") || path.hasPrefix("/usr/") || path.hasPrefix("/sbin/") {
            return false
        }
        let protectedIdentifiers = [
            "com.gabrielprice.executivedysfunction",
            DesktopEnforcementConstants.webFilterExtensionIdentifier.lowercased()
        ]
        if protectedIdentifiers.contains(where: { identifier == $0 || identifier.hasPrefix($0 + ".") }) {
            return false
        }

        return activeRules(at: date).contains { rule in
            let matchesIdentifier = rule.matchesApplication(identifier)
            switch rule.enforcementMode {
            case .blockList: return rule.blocksApplication(identifier)
            case .fortressAllowList: return !matchesIdentifier
            }
        }
    }

    /// A lockdown session overrides both the schedule and the enabled flag for
    /// the rules it names. Committing to a list ahead of time is worth nothing
    /// if it still depends on a toggle staying switched on, or on the clock
    /// being inside a weekly window.
    /// Whether two policies say the same thing, ignoring revision and issue
    /// time.
    ///
    /// Saving the filter configuration restarts the provider and causes a brief
    /// measured startup interruption. Republishing unchanged policy must
    /// therefore be a no-op rather than a new revision.
    ///
    /// Dates count to the millisecond, the precision the published file
    /// keeps: after a relaunch the baseline is read back from that file, while
    /// the state it is compared with (a pass started at `Date()`, a pause
    /// expiry) still has sub-millisecond parts. Exact `Date` equality called
    /// that a change and republished an unchanged policy on every launch.
    func hasSameContent(as other: DesktopEnforcementPolicy) -> Bool {
        if rules == other.rules
            && (lockdownSessions ?? []) == (other.lockdownSessions ?? [])
            && weakeningAuthorizationExpiresAt == other.weakeningAuthorizationExpiresAt
            && lockdownCancellationAuthorization == other.lockdownCancellationAuthorization {
            return true
        }
        guard let mine = contentFingerprint(), let theirs = other.contentFingerprint() else { return false }
        return mine == theirs
    }

    private struct Content: Encodable {
        var rules: [DesktopEnforcementRule]
        var lockdownSessions: [DesktopLockdownSession]
        var weakeningAuthorizationExpiresAt: Date?
        var lockdownCancellationAuthorization: DesktopLockdownCancellationAuthorization?
    }

    /// The content as bytes: sorted keys and sets, dates as whole milliseconds.
    private func contentFingerprint() -> Data? {
        Self.canonicalJSON(Content(
            rules: rules,
            lockdownSessions: lockdownSessions ?? [],
            weakeningAuthorizationExpiresAt: weakeningAuthorizationExpiresAt,
            lockdownCancellationAuthorization: lockdownCancellationAuthorization
        ))
    }

    private static func canonicalJSON(_ value: some Encodable) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(Int64((date.timeIntervalSince1970 * 1_000).rounded()))
        }
        return try? encoder.encode(value)
    }

    /// Rules in force at `date`. When the filter's clock guard has detected a
    /// wall-clock change, rules in force at the corresponding trusted instant
    /// are added: tampering can only make enforcement stricter.
    func activeRules(at date: Date, calendar: Calendar = .current) -> [DesktopEnforcementRule] {
        var result = activeRulesAtWallTime(date, calendar: calendar)
        if let trusted = ClockTamperGuard.shared.alternateDate(for: date) {
            for rule in activeRulesAtWallTime(trusted, calendar: calendar) where !result.contains(rule) {
                result.append(rule)
            }
        }
        return result
    }

    private func activeRulesAtWallTime(_ date: Date, calendar: Calendar) -> [DesktopEnforcementRule] {
        let forced = sessionForcedRuleIDs(at: date)
        var active = rules.filter { rule in
            // A lockdown session is a commitment that a pause must not undo, so
            // the forced check deliberately comes first.
            if forced.contains(rule.id) { return true }
            if rule.isPaused(at: date) { return false }
            // A hall pass is a local pause too, and like one it never undoes
            // a lockdown session (checked above). The rule bounds itself.
            if rule.isHallPassed(at: date) || rule.isPeeked(at: date) { return false }
            guard rule.isWithinPlannedInterval(at: date) else { return false }
            return rule.isEnabled && rule.windows.contains { $0.isActive(at: date, calendar: calendar) }
        }
        // Additive: edits can strengthen a live group, but cannot erase the
        // targets committed to at the start of a lockdown.
        for session in activeSessions(at: date) {
            for rule in session.ruleSnapshots ?? [] where !active.contains(rule) {
                active.append(rule)
            }
        }
        return active
    }

    /// Returns the same authenticated policy with only the locally-authorized
    /// temporary pauses removed from enforcement. The revision intentionally
    /// does not change: a pause is an expiring runtime exception to the signed
    /// policy, not a replacement policy that the app may later accept as the
    /// newest configuration.
    func excludingTemporarilyPausedRules(_ ruleIDs: Set<UUID>, at now: Date = Date()) -> DesktopEnforcementPolicy {
        guard !ruleIDs.isEmpty else { return self }
        var effective = self
        let forced = sessionForcedRuleIDs(at: now)
        effective.rules.removeAll { ruleIDs.contains($0.id) && !forced.contains($0.id) }
        return effective
    }

    /// Binds a block-page authorization to one exact rule as it stands: its
    /// targets, schedule and lock. Editing the rule invalidates its pause.
    /// The policy revision and the runtime state of passes, peeks and pauses
    /// are left out: a peek on another group publishes a new revision, and
    /// used to cancel a pause whose passage was already typed.
    func temporaryPauseFingerprint(for ruleID: UUID) -> String {
        var value = Data(ruleID.uuidString.lowercased().utf8)
        if var rule = rules.first(where: { $0.id == ruleID }) {
            rule.pausedUntil = nil
            rule.pauseSessionStartedAt = nil
            rule.pauseAuthorizationID = nil
            rule.pendingPauseOpensAt = nil
            rule.pendingPauseUntil = nil
            rule.hallPassStartedAt = nil
            rule.hallPassUntil = nil
            rule.peekStartedAt = nil
            rule.peekUntil = nil
            rule.browserPausesVoidBefore = nil // Compared with the grant instead.
            // An unencodable rule falls back to the revision (fails closed).
            value.append(Self.canonicalJSON(rule) ?? Data(":\(revision)".utf8))
        }
        let digest = SHA256.hash(data: value)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func hasActiveFortress(at date: Date = Date()) -> Bool {
        activeRules(at: date).contains { $0.enforcementMode == .fortressAllowList }
    }

    func hasActiveWebRestrictions(at date: Date = Date()) -> Bool {
        activeRules(at: date).contains {
            $0.enforcementMode == .fortressAllowList || !$0.domains.isEmpty
        }
    }

    /// Whether evaluating a new flow can possibly need the source process's
    /// signing identity. Resolving an audit token invokes synchronous Security
    /// APIs on Network Extension's verdict path, so doing it for domain-only
    /// policies can starve otherwise-allowed traffic during a process storm.
    func hasActiveMacApplicationRestrictions(at date: Date = Date()) -> Bool {
        activeRules(at: date).contains {
            $0.enforcementMode == .blockList && !$0.macApplicationIdentifiers.isEmpty
        }
    }

    func blocksNetworkHostname(_ rawDomain: String, at date: Date = Date()) -> Bool {
        let domain = Self.normalizedDomain(rawDomain)
        guard !domain.isEmpty else { return false }
        if hasActiveWebRestrictions(at: date),
           DesktopEnforcementConstants.encryptedDNSProviderDomains.contains(where: {
               Self.domain(domain, matches: $0)
           }) {
            return true
        }
        return blocksDomain(domain, at: date)
    }

    /// Ports dedicated to encrypted DNS can bypass hostname-based website
    /// rules when the endpoint name is unavailable. Keep those closed while a
    /// web rule is active, but never treat ordinary HTTPS/QUIC (port 443) as
    /// unidentified DNS. Globally dropping UDP 443 caused browsers to lose all
    /// web access instead of reliably falling back to TCP.
    func blocksUnidentifiedNetworkPort(_ port: Int?, at date: Date = Date()) -> Bool {
        guard hasActiveWebRestrictions(at: date), let port else { return false }
        return [784, 853, 8853].contains(port)
    }

    private static func normalizedDomain(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while result.hasSuffix(".") { result.removeLast() }
        if result.hasPrefix("www.") { result.removeFirst(4) }
        return result
    }

    private static func domain(_ candidate: String, matches ruleDomain: String) -> Bool {
        let rule = normalizedDomain(ruleDomain)
        return candidate == rule || candidate.hasSuffix("." + rule)
    }
}

struct DesktopEnforcementRule: Codable, Equatable, Identifiable {
    enum Mode: String, Codable { case blockList, fortressAllowList }

    var id: UUID
    var name: String
    var isEnabled: Bool
    var enforcementMode: Mode
    var windows: [DesktopTimeWindow]
    var domains: Set<String>
    var macApplicationIdentifiers: Set<String>
    var windowsExecutablePaths: Set<String>
    var windowsPublisherRules: Set<String>
    var lockdown: DesktopLockdownPolicy
    /// A locally authorized pause on this rule. Optional so policies written
    /// before pauses existed still decode, and absent means "not paused", so an
    /// unreadable or missing value fails closed rather than releasing a block.
    var pausedUntil: Date?
    /// Set only by the filter, never by the app: when the filter first saw the
    /// current uninterrupted pause. Lets it cap a pause session at the rule's
    /// maximum no matter how often the app republishes a later expiry.
    var pauseSessionStartedAt: Date?
    /// Stable for one locally authorized allowance session, including extensions.
    var pauseAuthorizationID: String? = nil
    /// Planned interval for a Retreat's group, so the filter starts and ends
    /// the Retreat on time even when the app is not running. Nil for Baseline
    /// groups, which have no boundary.
    var activeFrom: Date?
    var activeUntil: Date?
    /// A granted pause still inside its wait: closed until `pendingPauseOpensAt`,
    /// then open until `pendingPauseUntil`. Kept apart from `pausedUntil` on
    /// purpose. A filter built before waits existed does not know these keys
    /// and drops them, so it keeps blocking; it only opens once the app
    /// republishes the opened pause as `pausedUntil`. A current filter opens
    /// at `pendingPauseOpensAt` by itself, without the app.
    var pendingPauseOpensAt: Date? = nil
    var pendingPauseUntil: Date? = nil
    /// This Mac's hall pass on the rule: not blocking from `hallPassStartedAt`
    /// until `hallPassUntil`, and never more than eight hours after the start
    /// whatever the end says. Distinct keys, never `pausedUntil`: a filter
    /// built before hall passes does not know them, so it either refuses the
    /// policy (the HMAC is over the re-encoded policy, which no longer
    /// matches without them) or, from the provider configuration, drops them;
    /// either way it keeps blocking. Never honoured on a Retreat copy (a rule
    /// with a planned interval), on a rule whose policy turns hall passes off,
    /// or, in `activeRules`, against a lockdown session.
    var hallPassStartedAt: Date? = nil
    var hallPassUntil: Date? = nil
    /// This Mac's peek on the rule, exactly like a hall pass but never more
    /// than thirty minutes after its start. The app publishes the configured
    /// length as `peekUntil`; the cap here holds whatever it says.
    var peekStartedAt: Date? = nil
    var peekUntil: Date? = nil
    /// "Resume blocking" ended this rule's block-page pause at this instant:
    /// a helper record granted at or before it no longer opens the rule.
    var browserPausesVoidBefore: Date? = nil

    /// The instant the hall pass on this rule stops, or nil when it carries
    /// none it may honour.
    var hallPassBoundedEnd: Date? {
        localPassEnd(start: hallPassStartedAt, until: hallPassUntil, kind: .hallPass)
    }

    var peekBoundedEnd: Date? {
        localPassEnd(start: peekStartedAt, until: peekUntil, kind: .peek)
    }

    private func localPassEnd(start: Date?, until: Date?, kind: LocalPassKind) -> Date? {
        guard let start, let until,
              activeFrom == nil, activeUntil == nil,
              lockdown.effectiveAllowsHallPasses else { return nil }
        let end = min(until, start.addingTimeInterval(kind.maximumDuration))
        return end > start ? end : nil
    }

    func isHallPassed(at date: Date) -> Bool {
        guard let start = hallPassStartedAt, let end = hallPassBoundedEnd else { return false }
        return start <= date && date < end
    }

    func isPeeked(at date: Date) -> Bool {
        guard let start = peekStartedAt, let end = peekBoundedEnd else { return false }
        return start <= date && date < end
    }

    func isWithinPlannedInterval(at date: Date) -> Bool {
        if let activeFrom, date < activeFrom { return false }
        if let activeUntil, date >= activeUntil { return false }
        return true
    }

    /// Exact signing identifier, or a family written as `com.vendor.*`, which
    /// also covers helpers and network extensions the vendor ships under its
    /// own prefix (a VPN's tunnel provider, for example).
    func matchesApplication(_ identifier: String) -> Bool {
        let identifier = identifier.lowercased()
        guard !identifier.isEmpty else { return false }
        if macApplicationIdentifiers.contains(identifier) { return true }
        return macApplicationIdentifiers.contains { entry in
            guard entry.hasSuffix(".*") else { return false }
            let prefix = String(entry.dropLast(1))
            return prefix.count > 1 && identifier.hasPrefix(prefix)
        }
    }

    /// Whether a block list stops this process: the chosen application, or its
    /// own helper processes. Chrome and Electron apps do their networking in
    /// `<identifier>.helper`. Not a bare prefix, which would also catch other
    /// products (Chrome Canary). Never used to widen an allow list.
    func blocksApplication(_ identifier: String) -> Bool {
        if matchesApplication(identifier) { return true }
        let identifier = identifier.lowercased()
        return macApplicationIdentifiers.contains { entry in
            !entry.isEmpty && (identifier == entry + ".helper" || identifier.hasPrefix(entry + ".helper."))
        }
    }

    func isPaused(at date: Date) -> Bool {
        activePauseEnd(at: date) != nil
    }

    /// When the pause in force at `date` ends, or nil while none is open. A
    /// pending pause counts only from its opening instant: never early.
    func activePauseEnd(at date: Date) -> Date? {
        var end: Date?
        if let pausedUntil, pausedUntil > date { end = pausedUntil }
        if let opens = pendingPauseOpensAt, let until = pendingPauseUntil,
           opens <= date, date < until {
            end = max(end ?? until, until)
        }
        return end
    }
}

/// Deterministic encoding. A `Set` encodes in its storage order, which differs
/// between two copies holding the same values (every decode makes a new one),
/// and the policy HMAC is computed over a re-encoding of the decoded policy.
/// Encoded unsorted, a rule with two or more domains made the app's own
/// `loadVerified` fail at random, so every launch lost its baseline and
/// republished an unchanged policy as a new revision (restarting the filter,
/// which reads as "Filter is behind" until it catches up). Sorted, the bytes
/// depend only on the values. The keys and shapes are those the synthesized
/// encoder wrote, so every build reads it as before.
extension DesktopEnforcementRule {
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(isEnabled, forKey: .isEnabled)
        try values.encode(enforcementMode, forKey: .enforcementMode)
        try values.encode(windows, forKey: .windows)
        try values.encode(domains.sorted(), forKey: .domains)
        try values.encode(macApplicationIdentifiers.sorted(), forKey: .macApplicationIdentifiers)
        try values.encode(windowsExecutablePaths.sorted(), forKey: .windowsExecutablePaths)
        try values.encode(windowsPublisherRules.sorted(), forKey: .windowsPublisherRules)
        try values.encode(lockdown, forKey: .lockdown)
        try values.encodeIfPresent(pausedUntil, forKey: .pausedUntil)
        try values.encodeIfPresent(pauseSessionStartedAt, forKey: .pauseSessionStartedAt)
        try values.encodeIfPresent(pauseAuthorizationID, forKey: .pauseAuthorizationID)
        try values.encodeIfPresent(activeFrom, forKey: .activeFrom)
        try values.encodeIfPresent(activeUntil, forKey: .activeUntil)
        try values.encodeIfPresent(pendingPauseOpensAt, forKey: .pendingPauseOpensAt)
        try values.encodeIfPresent(pendingPauseUntil, forKey: .pendingPauseUntil)
        try values.encodeIfPresent(hallPassStartedAt, forKey: .hallPassStartedAt)
        try values.encodeIfPresent(hallPassUntil, forKey: .hallPassUntil)
        try values.encodeIfPresent(peekStartedAt, forKey: .peekStartedAt)
        try values.encodeIfPresent(peekUntil, forKey: .peekUntil)
        try values.encodeIfPresent(browserPausesVoidBefore, forKey: .browserPausesVoidBefore)
    }
}

struct DesktopLockdownPolicy: Codable, Equatable {
    var severity: String
    var unlockDelayDays: Int
    var passageWordCount: Int
    var confirmationWindowHours: Int
    var editWindowHours: Int
    var allowsTimeExtensions: Bool
    var maximumTimeExtensionHours: Int
    var temporaryAllowanceResetDays: Int? = nil
    var requiresNativeTemporaryAccess: Bool? = nil
    var temporaryAccessPassageWordCount: Int? = nil
    /// The session maximum in minutes. Optional so a policy written before
    /// minutes existed still decodes; the hour field remains its fallback.
    var maximumTemporaryAccessMinutes: Int? = nil
    /// Minutes access stays closed after the passage. Nil means no wait.
    var temporaryAccessWaitMinutes: Int? = nil
    /// "Hall passes can pause this group". Nil means on; only "off" is
    /// written. A filter that does not know the key refuses the policy (its
    /// HMAC no longer matches) or drops it with every hall pass, so it keeps
    /// blocking either way.
    var allowsHallPasses: Bool? = nil

    var effectiveAllowsHallPasses: Bool { allowsHallPasses != false }

    var effectiveTemporaryAccessPassageWordCount: Int {
        min(300, max(20, temporaryAccessPassageWordCount ?? passageWordCount))
    }

    /// The session maximum every caller should use.
    var effectiveMaximumTemporaryAccessMinutes: Int {
        let resolved = maximumTemporaryAccessMinutes ?? (maximumTimeExtensionHours * 60)
        return max(0, min(480, resolved))
    }

    var effectiveTemporaryAccessWaitMinutes: Int {
        TemporaryAccessWait.clamped(temporaryAccessWaitMinutes ?? 0)
    }

    /// A wait is only enforced by the app's own grant, so the browser
    /// block-page path (which an older helper would run without knowing about
    /// the wait) is switched off for such a group, exactly like backoff.
    var needsNativeTemporaryAccess: Bool {
        temporaryAllowanceResetDays != nil
            || effectiveTemporaryAccessPassageWordCount != min(300, max(20, passageWordCount))
            || effectiveTemporaryAccessWaitMinutes > 0
            // The block page always offers up to an hour; a smaller session
            // maximum is enforced by the native path (DesktopPauseBound).
            // Longer block-page pauses are offered and bounded by the maximum
            // itself, so they do not raise this threshold.
            || effectiveMaximumTemporaryAccessMinutes < BlockPagePauseDuration.legacyLongestSeconds / 60
    }

    var permitsAnyTemporaryAccess: Bool {
        allowsTimeExtensions || requiresNativeTemporaryAccess == true
    }
}

struct DesktopTimeWindow: Codable, Equatable, Hashable {
    var weekdays: Set<Int>
    var startMinutes: Int
    var endMinutes: Int

    func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
        weekdays.contains { startWeekday in
            let weekday = calendar.component(.weekday, from: date)
            let minute = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
            if startMinutes < endMinutes {
                return weekday == startWeekday && minute >= startMinutes && minute < endMinutes
            }
            let followingWeekday = startWeekday == 7 ? 1 : startWeekday + 1
            return (weekday == startWeekday && minute >= startMinutes)
                || (weekday == followingWeekday && minute < endMinutes)
        }
    }
}

/// Sorted weekdays, for the same reason as `DesktopEnforcementRule`.
extension DesktopTimeWindow {
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(weekdays.sorted(), forKey: .weekdays)
        try values.encode(startMinutes, forKey: .startMinutes)
        try values.encode(endMinutes, forKey: .endMinutes)
    }
}

/// The fully accumulated, normalized block profile used to construct a signed
/// enforcement policy. Baseline and active Retreat rules are additive inputs.
/// Building this once avoids repeating domain/path normalization for the
/// content-comparison candidate and the revisioned policy publication.
struct DesktopBlockProfile: Equatable {
    var rules: [DesktopEnforcementRule]

    init(
        cloudRules: [CloudRulePreference],
        temporaryPauses: [UUID: Date] = [:],
        temporaryPauseAuthorizationIDs: [UUID: String] = [:],
        pendingTemporaryPauses: [UUID: DateInterval] = [:],
        localPasses: [LocalPass] = [],
        now: Date = Date()
    ) {
        rules = cloudRules.map { rule in
            var desktop = Self.desktopRule(rule)
            // This Mac's hall pass and peek, only on a rule that allows them
            // and only while still running. The filter bounds them again.
            for pass in localPasses where pass.ruleIDs.contains(rule.id)
                && desktop.lockdown.effectiveAllowsHallPasses && now < pass.boundedEnd {
                switch pass.kind {
                case .hallPass:
                    desktop.hallPassStartedAt = pass.startedAt
                    desktop.hallPassUntil = pass.boundedEnd
                case .peek:
                    desktop.peekStartedAt = pass.startedAt
                    desktop.peekUntil = pass.boundedEnd
                }
            }
            // Only a rule that opted into temporary access can carry a pause,
            // so a stale or hand-edited record cannot weaken a rule that never
            // allowed one.
            if desktop.lockdown.allowsTimeExtensions {
                desktop.pausedUntil = Self.clampedPause(
                    temporaryPauses[rule.id],
                    maximumMinutes: desktop.lockdown.effectiveMaximumTemporaryAccessMinutes,
                    now: now
                )
                if desktop.pausedUntil != nil {
                    desktop.pauseAuthorizationID = temporaryPauseAuthorizationIDs[rule.id]
                }
                if desktop.pausedUntil == nil,
                   let pending = Self.clampedPendingPause(
                       pendingTemporaryPauses[rule.id],
                       maximumMinutes: desktop.lockdown.effectiveMaximumTemporaryAccessMinutes,
                       now: now
                   ) {
                    desktop.pendingPauseOpensAt = pending.start
                    desktop.pendingPauseUntil = pending.end
                }
            }
            return desktop
        }
    }

    /// The pause ledger lives in preferences the device owner can edit, and the
    /// grant-time checks (passage, session maximum, backoff) never see a record
    /// written by hand. Whatever is stored, a published pause may therefore end
    /// no later than the rule's own session maximum from now; an expired or
    /// nonsensical value publishes no pause at all.
    static func clampedPause(_ expiry: Date?, maximumMinutes: Int, now: Date) -> Date? {
        guard let expiry, expiry > now, maximumMinutes > 0 else { return nil }
        let ceiling = now.addingTimeInterval(TimeInterval(maximumMinutes) * 60)
        return min(expiry, ceiling)
    }

    /// A pending pause is published only while it is still pending, opens no
    /// later than a day from now (the longest wait) and lasts no longer than
    /// the rule's session maximum from its opening.
    ///
    /// The grant rounds its opening up to a whole second, so a full-day wait
    /// published within that second lands just past `now + 1440 min`; the
    /// same few seconds of slack the cross-device receive path allows keep
    /// such a pause. The slack only admits a later opening, never an earlier.
    static let pendingOpeningSlack: TimeInterval = 5

    static func clampedPendingPause(_ interval: DateInterval?, maximumMinutes: Int, now: Date) -> DateInterval? {
        guard let interval, interval.start > now, maximumMinutes > 0,
              interval.start <= now.addingTimeInterval(
                TimeInterval(TemporaryAccessWait.range.upperBound) * 60 + pendingOpeningSlack)
        else { return nil }
        let end = min(interval.end, interval.start.addingTimeInterval(TimeInterval(maximumMinutes) * 60))
        guard end > interval.start else { return nil }
        return DateInterval(start: interval.start, end: end)
    }

    private static func desktopRule(_ rule: CloudRulePreference) -> DesktopEnforcementRule {
        DesktopEnforcementRule(
            id: rule.id,
            name: rule.name,
            isEnabled: rule.isEnabled,
            enforcementMode: DesktopEnforcementRule.Mode(rawValue: rule.enforcementMode) ?? .blockList,
            windows: rule.windows.map {
                DesktopTimeWindow(
                    weekdays: $0.weekdays,
                    startMinutes: $0.startMinutes,
                    endMinutes: $0.endMinutes
                )
            },
            domains: Set(rule.domains.map { $0.domain.lowercased() }),
            macApplicationIdentifiers: Set(rule.macApplicationIdentifiers.map { $0.lowercased() }),
            windowsExecutablePaths: Set(rule.windowsExecutablePaths.map { $0.lowercased() }),
            windowsPublisherRules: Set(rule.windowsPublisherRules.map { $0.lowercased() }),
            lockdown: DesktopLockdownPolicy(
                severity: rule.lockdown.severity,
                unlockDelayDays: rule.lockdown.unlockDelayDays,
                passageWordCount: rule.lockdown.passageWordCount,
                confirmationWindowHours: rule.lockdown.confirmationWindowHours,
                editWindowHours: rule.lockdown.editWindowHours,
                allowsTimeExtensions: rule.lockdown.allowsTimeExtensions,
                maximumTimeExtensionHours: rule.lockdown.maximumTimeExtensionHours,
                temporaryAllowanceResetDays: rule.lockdown.temporaryAllowanceResetDays,
                temporaryAccessPassageWordCount: rule.lockdown.temporaryAccessPassageWordCount,
                maximumTemporaryAccessMinutes: rule.lockdown.effectiveMaximumTemporaryAccessMinutes,
                temporaryAccessWaitMinutes: rule.lockdown.temporaryAccessWaitMinutes,
                allowsHallPasses: rule.lockdown.effectiveAllowsHallPasses ? nil : false
            )
        )
    }
}

extension DesktopEnforcementPolicy {
    init(
        cloudRules: [CloudRulePreference],
        revision: UInt64,
        issuedAt: Date = Date(),
        weakeningAuthorizationExpiresAt: Date? = nil,
        lockdownSessions: [DesktopLockdownSession]? = nil,
        temporaryPauses: [UUID: Date] = [:]
    ) {
        self.init(
            blockProfile: DesktopBlockProfile(cloudRules: cloudRules, temporaryPauses: temporaryPauses),
            revision: revision,
            issuedAt: issuedAt,
            weakeningAuthorizationExpiresAt: weakeningAuthorizationExpiresAt,
            lockdownSessions: lockdownSessions
        )
    }

    init(
        blockProfile: DesktopBlockProfile,
        revision: UInt64,
        issuedAt: Date = Date(),
        weakeningAuthorizationExpiresAt: Date? = nil,
        lockdownSessions: [DesktopLockdownSession]? = nil
    ) {
        self.init(
            revision: revision,
            issuedAt: issuedAt,
            rules: blockProfile.rules.map { original in
                var rule = original
                if rule.lockdown.allowsTimeExtensions, rule.lockdown.needsNativeTemporaryAccess {
                    // Older helpers/providers understand this existing opt-in
                    // bit. Turn off their browser path too, even if they ignore
                    // the newly added backoff fields during a staged upgrade.
                    rule.lockdown.allowsTimeExtensions = false
                    rule.lockdown.requiresNativeTemporaryAccess = true
                }
                return rule
            },
            weakeningAuthorizationExpiresAt: weakeningAuthorizationExpiresAt,
            lockdownSessions: lockdownSessions
        )
    }
}

enum DesktopPolicyRestrictionEvaluator {
    static func canReplace(
        existing: DesktopEnforcementPolicy,
        with proposed: DesktopEnforcementPolicy,
        at now: Date = Date()
    ) -> Bool {
        guard Set(proposed.rules.map(\.id)).count == proposed.rules.count else {
            return false
        }
        guard existing.revision > 0 else { return true }
        if let expiry = proposed.weakeningAuthorizationExpiresAt, now < expiry { return true }

        let proposedByID = Dictionary(uniqueKeysWithValues: proposed.rules.map { ($0.id, $0) })
        for old in existing.rules {
            // An explicitly unlocked rule has no stronger-only boundary.
            if old.lockdown.severity == "none" { continue }
            guard let new = proposedByID[old.id], isSameOrStricter(old: old, new: new) else {
                return false
            }
        }
        return true
    }

    /// Website categories are not part of the Mac's policy (it blocks every
    /// listed site), but iPhone blocks a site only while its category is on.
    /// Turning one off on the Mac would loosen the group there.
    static func keepsCategorizedDomains(old: CloudRulePreference, new: CloudRulePreference) -> Bool {
        func inForce(_ rule: CloudRulePreference) -> Set<String> {
            Set(rule.domains.filter { rule.websiteCategories.contains($0.category) }.map { $0.domain.lowercased() })
        }
        return old.enforcementMode == DesktopEnforcementRule.Mode.fortressAllowList.rawValue
            ? inForce(new).isSubset(of: inForce(old)) : inForce(new).isSuperset(of: inForce(old))
    }

    static func isSameOrStricter(old: DesktopEnforcementRule, new: DesktopEnforcementRule) -> Bool {
        guard old.enforcementMode == new.enforcementMode else { return false }
        if old.isEnabled && !new.isEnabled { return false }
        // A shorter planned interval (a Retreat pulled in) is weaker.
        if (new.activeUntil ?? .distantFuture) < (old.activeUntil ?? .distantFuture) { return false }
        if (new.activeFrom ?? .distantPast) > (old.activeFrom ?? .distantPast) { return false }
        if !weeklyCoverage(new.windows).isSuperset(of: weeklyCoverage(old.windows)) { return false }

        switch old.enforcementMode {
        case .blockList:
            guard new.domains.isSuperset(of: old.domains),
                  new.macApplicationIdentifiers.isSuperset(of: old.macApplicationIdentifiers),
                  new.windowsExecutablePaths.isSuperset(of: old.windowsExecutablePaths),
                  new.windowsPublisherRules.isSuperset(of: old.windowsPublisherRules)
            else { return false }
        case .fortressAllowList:
            guard new.domains.isSubset(of: old.domains),
                  new.macApplicationIdentifiers.isSubset(of: old.macApplicationIdentifiers),
                  new.windowsExecutablePaths.isSubset(of: old.windowsExecutablePaths),
                  new.windowsPublisherRules.isSubset(of: old.windowsPublisherRules)
            else { return false }
        }
        return lockdownIsSameOrStricter(old: old.lockdown, new: new.lockdown)
    }

    private static func lockdownIsSameOrStricter(
        old: DesktopLockdownPolicy,
        new: DesktopLockdownPolicy
    ) -> Bool {
        if lockdownStrength(new) < lockdownStrength(old) { return false }
        let oldDelay = old.severity == "passageOnly" ? 0 : old.unlockDelayDays
        let newDelay = new.severity == "passageOnly" ? 0 : new.unlockDelayDays
        if newDelay < oldDelay { return false }
        if new.passageWordCount < old.passageWordCount { return false }
        if new.editWindowHours > old.editWindowHours { return false }
        if old.severity == "repeatedConfirmations",
           new.confirmationWindowHours > old.confirmationWindowHours { return false }
        if !old.permitsAnyTemporaryAccess && new.permitsAnyTemporaryAccess { return false }
        // Allowing hall passes again is a loosening, whatever temporary access says.
        if !old.effectiveAllowsHallPasses && new.effectiveAllowsHallPasses { return false }
        if old.permitsAnyTemporaryAccess && new.permitsAnyTemporaryAccess,
           new.effectiveMaximumTemporaryAccessMinutes > old.effectiveMaximumTemporaryAccessMinutes { return false }
        if old.permitsAnyTemporaryAccess && new.permitsAnyTemporaryAccess,
           new.effectiveTemporaryAccessPassageWordCount < old.effectiveTemporaryAccessPassageWordCount { return false }
        // A shorter wait before access opens is a weakening.
        if old.permitsAnyTemporaryAccess && new.permitsAnyTemporaryAccess,
           new.effectiveTemporaryAccessWaitMinutes < old.effectiveTemporaryAccessWaitMinutes { return false }
        if old.permitsAnyTemporaryAccess && new.permitsAnyTemporaryAccess,
           old.temporaryAllowanceResetDays != new.temporaryAllowanceResetDays {
            // Backoff is additive over the existing session passage floor.
            guard let newDays = new.temporaryAllowanceResetDays,
                  newDays >= (old.temporaryAllowanceResetDays ?? 0) else { return false }
        }
        return true
    }

    private static func lockdownStrength(_ policy: DesktopLockdownPolicy) -> Int {
        switch policy.severity {
        case "none": return 0
        case "passageOnly": return 1
        case "delayed": return policy.unlockDelayDays > 0 ? 2 : 1
        case "appDefault": return 2
        case "repeatedConfirmations": return 3
        default: return 2
        }
    }

    private static func weeklyCoverage(_ windows: [DesktopTimeWindow]) -> Set<Int> {
        let day = 1_440
        let week = 7 * day
        var result = Set<Int>()
        for window in windows {
            let duration = window.startMinutes < window.endMinutes
                ? window.endMinutes - window.startMinutes
                : day - window.startMinutes + window.endMinutes
            for weekday in window.weekdays {
                let start = (weekday - 1) * day + window.startMinutes
                for offset in 0..<max(0, duration) { result.insert((start + offset) % week) }
            }
        }
        return result
    }
}

struct AuthenticatedDesktopPolicy: Codable, Equatable {
    var policy: DesktopEnforcementPolicy
    var authenticationCode: String
}

extension DesktopEnforcementPolicy {
    /// While the clock guard reports the wall clock moved, keeps a Retreat
    /// copy the previous policy held if trusted time is still inside its
    /// planned interval but wall time is past it, so moving the clock forward
    /// does not end a Retreat early. It only ever keeps a rule the filter was
    /// already enforcing, never past that rule's own `activeUntil` at trusted
    /// time, and does nothing when the clocks agree or the policy carries a
    /// sanctioned weakening authorization (a Retreat ended through its gate).
    func carryingForwardRetreatRulesUnderClockTamper(
        from previous: DesktopEnforcementPolicy,
        at now: Date = Date()
    ) -> DesktopEnforcementPolicy {
        guard let trusted = ClockTamperGuard.shared.alternateDate(for: now), trusted < now else { return self }
        if let authorizedUntil = weakeningAuthorizationExpiresAt, now < authorizedUntil { return self }
        var result = self
        for old in previous.rules where old.isEnabled {
            guard let oldEnd = old.activeUntil,
                  old.isWithinPlannedInterval(at: trusted),
                  !old.isWithinPlannedInterval(at: now) else { continue }
            if let index = result.rules.firstIndex(where: { $0.id == old.id }) {
                if let newEnd = result.rules[index].activeUntil, newEnd < oldEnd {
                    result.rules[index].activeUntil = oldEnd
                }
            } else {
                result.rules.append(old)
            }
        }
        return result
    }
}

/// `NEFilterProviderConfiguration.vendorConfiguration` is the supported bridge
/// from the signed-in containing app to a root content-filter system extension.
/// App Group containers and legacy keychains are scoped to the process's user
/// context on macOS, so they cannot be the sole transport for this boundary.
enum DesktopPolicyConfigurationTransport {
    private static let policyDataKey = "desktopPolicyData"
    private static let policyRevisionKey = "desktopPolicyRevision"
    private static let preparedRetryGuardsDataKey = "preparedRetryGuardsData"
    private static let directDeliveryKeyKey = "directDeliveryPublicKey"

    static func vendorConfiguration(
        for policy: DesktopEnforcementPolicy,
        preparedRetryGuards: MacFilterPreparedRetryGuardSnapshot? = nil,
        directDeliveryPublicKey: Data? = nil
    ) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        var configuration: [String: Any] = [
            policyDataKey: try encoder.encode(policy),
            policyRevisionKey: NSNumber(value: policy.revision)
        ]
        if let preparedRetryGuards {
            configuration[preparedRetryGuardsDataKey] = try encoder.encode(preparedRetryGuards)
        }
        if let directDeliveryPublicKey {
            configuration[directDeliveryKeyKey] = directDeliveryPublicKey
        }
        return configuration
    }

    /// Verifies policies sent directly (`DesktopPolicyDirectDelivery`).
    static func directDeliveryPublicKey(from vendorConfiguration: [String: Any]?) -> Data? {
        vendorConfiguration?[directDeliveryKeyKey] as? Data
    }

    static func policy(from vendorConfiguration: [String: Any]?) -> DesktopEnforcementPolicy? {
        guard let data = vendorConfiguration?[policyDataKey] as? Data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(DesktopEnforcementPolicy.self, from: data)
    }

    static func revision(from vendorConfiguration: [String: Any]?) -> UInt64? {
        (vendorConfiguration?[policyRevisionKey] as? NSNumber)?.uint64Value
    }

    static func preparedRetryGuards(
        from vendorConfiguration: [String: Any]?
    ) -> MacFilterPreparedRetryGuardSnapshot? {
        guard let data = vendorConfiguration?[preparedRetryGuardsDataKey] as? Data else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(MacFilterPreparedRetryGuardSnapshot.self, from: data)
    }
}

enum DesktopPolicyError: LocalizedError {
    case appGroupUnavailable
    case keychain(OSStatus)
    case invalidAuthentication
    case rolledBack(current: UInt64, proposed: UInt64)

    var errorDescription: String? {
        switch self {
        case .appGroupUnavailable: "The desktop enforcement App Group is unavailable."
        case let .keychain(status): "Desktop policy keychain access failed (status \(status))."
        case .invalidAuthentication: "The desktop enforcement policy failed authentication."
        case let .rolledBack(current, proposed):
            "Rejected desktop policy rollback from revision \(current) to \(proposed)."
        }
    }
}

enum DesktopPolicyAuthenticator {
    static func authenticationCode(for policy: DesktopEnforcementPolicy, key: Data) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(policy)
        let code = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return Data(code).base64EncodedString()
    }

    static func authenticate(_ envelope: AuthenticatedDesktopPolicy, key: Data) throws -> DesktopEnforcementPolicy {
        let expected = try authenticationCode(for: envelope.policy, key: key)
        guard timingSafeEqual(expected, envelope.authenticationCode) else {
            throw DesktopPolicyError.invalidAuthentication
        }
        return envelope.policy
    }

    private static func timingSafeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

final class DesktopPolicyKeyStore {
    /// On macOS an access group is ignored unless the item is in the
    /// data-protection Keychain; without `kSecUseDataProtectionKeychain` the key
    /// lands in the file-based login keychain, where the owner can reveal it in
    /// Keychain Access and sign a policy of their own. New keys therefore go to
    /// the data-protection Keychain, an existing legacy key is moved there once,
    /// and a context without that Keychain (no entitlement, or no user session)
    /// keeps using the legacy location so publishing never breaks.
    func loadOrCreate() throws -> Data {
        if let existing = try load() { return existing }
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        guard status == errSecSuccess else { throw DesktopPolicyError.keychain(status) }

        for protected in [true, false] {
            var query = baseQuery(dataProtection: protected)
            query[kSecValueData as String] = key
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(query as CFDictionary, nil)
            if addStatus == errSecDuplicateItem, let existing = try load() { return existing }
            if addStatus == errSecSuccess { return key }
            if protected, Self.isDataProtectionUnavailable(addStatus) { continue }
            throw DesktopPolicyError.keychain(addStatus)
        }
        throw DesktopPolicyError.keychain(errSecNotAvailable)
    }

    func load() throws -> Data? {
        switch read(dataProtection: true) {
        case let .found(data):
            return data
        case .notFound, .unavailable:
            break
        case let .failed(status):
            throw DesktopPolicyError.keychain(status)
        }
        switch read(dataProtection: false) {
        case let .found(data):
            migrateToDataProtection(data)
            return data
        case .notFound, .unavailable:
            return nil
        case let .failed(status):
            throw DesktopPolicyError.keychain(status)
        }
    }

    private enum ReadResult {
        case found(Data)
        case notFound
        case unavailable
        case failed(OSStatus)
    }

    private func read(dataProtection: Bool) -> ReadResult {
        var query = baseQuery(dataProtection: dataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data { return .found(data) }
        if status == errSecItemNotFound { return .notFound }
        if dataProtection, Self.isDataProtectionUnavailable(status) { return .unavailable }
        return .failed(status)
    }

    /// Same key bytes, new location, so policies signed earlier still verify.
    private func migrateToDataProtection(_ key: Data) {
        var add = baseQuery(dataProtection: true)
        add[kSecValueData as String] = key
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { return }
        SecItemDelete(baseQuery(dataProtection: false) as CFDictionary)
    }

    private static func isDataProtectionUnavailable(_ status: OSStatus) -> Bool {
        status == errSecMissingEntitlement
            || status == errSecNotAvailable
            || status == errSecInteractionNotAllowed
    }

    private func baseQuery(dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: DesktopEnforcementConstants.keychainService,
            kSecAttrAccount as String: DesktopEnforcementConstants.keychainAccount,
            kSecAttrAccessGroup as String: DesktopEnforcementConstants.keychainAccessGroup
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }
}

final class DesktopPolicyFileStore {
    private let keyStore = DesktopPolicyKeyStore()

    /// Atomic, with no explicit data-protection class.
    ///
    /// `.completeFileProtection` (class A) made the write fail with
    /// NSCocoaErrorDomain 513 when Holdfast launched at login before macOS had
    /// unlocked the class keys, and the published policy stayed one revision
    /// behind for a whole session. The file is HMAC-authenticated and macOS
    /// gives the App Group container no extra protection from class A, so the
    /// container's default class is used: it is readable and writable from the
    /// first unlock onward, which is when a login item runs.
    static let writeOptions: Data.WritingOptions = [.atomic]

    func publish(_ policy: DesktopEnforcementPolicy) throws {
        let key = try keyStore.loadOrCreate()
        let envelope = AuthenticatedDesktopPolicy(
            policy: policy,
            authenticationCode: try DesktopPolicyAuthenticator.authenticationCode(for: policy, key: key)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(envelope).write(to: try policyURL(), options: Self.writeOptions)
    }

    /// True when the file exists but could not be read for a permission or
    /// data-protection reason, which is transient right after login. A missing
    /// file, or one that fails authentication, is not transient.
    static func isTransientReadFailure(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain {
            return error.code == NSFileReadNoPermissionError
                || error.code == NSFileWriteNoPermissionError
        }
        if error.domain == NSPOSIXErrorDomain {
            return error.code == Int(EPERM) || error.code == Int(EACCES)
        }
        return false
    }

    func loadVerified(minimumRevision: UInt64 = 0) throws -> DesktopEnforcementPolicy {
        let data = try Data(contentsOf: policyURL())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let envelope = try decoder.decode(AuthenticatedDesktopPolicy.self, from: data)
        guard envelope.policy.revision >= minimumRevision else {
            throw DesktopPolicyError.rolledBack(current: minimumRevision, proposed: envelope.policy.revision)
        }
        guard let key = try keyStore.load() else { throw DesktopPolicyError.invalidAuthentication }
        return try DesktopPolicyAuthenticator.authenticate(envelope, key: key)
    }

    /// A macOS content-filter system extension runs outside the signed-in
    /// user's keychain context. Consequently, it cannot read a HMAC key that
    /// the containing app placed in the user's legacy file-based keychain,
    /// even when both targets carry the same access-group entitlement.
    ///
    /// This fallback is deliberately usable only behind the monotonic
    /// restriction evaluator in `ResilientDesktopPolicyLoader`. It also drops
    /// the app-authored weakening authorization so an edited shared file can
    /// never use this path to relax an accepted rule.
    func loadForMonotonicFallback(minimumRevision: UInt64 = 0) throws -> DesktopEnforcementPolicy {
        let data = try Data(contentsOf: policyURL())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let envelope = try decoder.decode(AuthenticatedDesktopPolicy.self, from: data)
        guard envelope.policy.revision >= minimumRevision else {
            throw DesktopPolicyError.rolledBack(
                current: minimumRevision,
                proposed: envelope.policy.revision
            )
        }
        var policy = envelope.policy
        policy.weakeningAuthorizationExpiresAt = nil
        return policy
    }

    private func policyURL() throws -> URL {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: DesktopEnforcementConstants.appGroupIdentifier
        ) else { throw DesktopPolicyError.appGroupUnavailable }
        return container.appendingPathComponent(DesktopEnforcementConstants.policyFileName, isDirectory: false)
    }
}

/// When to try a failed policy publish again: 1 s, 5 s, 15 s, 60 s, then every
/// 60 s until the current revision is published.
enum DesktopPolicyPublishRetrySchedule {
    static let delays: [TimeInterval] = [1, 5, 15, 60]
    static let steadyDelay: TimeInterval = 60
    /// Failures in a row (about 21 s of trying) after which the failure is
    /// shown as an enforcement problem rather than only traced.
    static let persistentFailureThreshold = 4

    static func delay(afterConsecutiveFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return failures <= delays.count ? delays[failures - 1] : steadyDelay
    }
}

/// Drives retries of a failed policy publish. A failure schedules the next
/// attempt by `DesktopPolicyPublishRetrySchedule`; any successful publish
/// (the retry itself or a newer one from another trigger) cancels it.
@MainActor
final class DesktopPolicyPublishRetrier {
    /// Runs `action` after `delay` seconds; returns a cancel closure.
    typealias Scheduler = (_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void

    private(set) var consecutiveFailures = 0
    private(set) var failingRevision: UInt64?
    private(set) var firstFailureAt: Date?
    private var cancelPending: (() -> Void)?
    private var generation: UInt64 = 0
    private let scheduler: Scheduler

    init(scheduler: @escaping Scheduler = DesktopPolicyPublishRetrier.taskScheduler) {
        self.scheduler = scheduler
    }

    var isRetryScheduled: Bool { cancelPending != nil }
    var isPersistentFailure: Bool {
        consecutiveFailures >= DesktopPolicyPublishRetrySchedule.persistentFailureThreshold
    }

    /// Records a failed publish and schedules `retry`. Returns the delay.
    @discardableResult
    func noteFailure(revision: UInt64, at now: Date = Date(), retry: @escaping @MainActor () -> Void) -> TimeInterval {
        consecutiveFailures += 1
        failingRevision = revision
        if firstFailureAt == nil { firstFailureAt = now }
        cancelPending?()
        generation &+= 1
        let scheduled = generation
        let delay = DesktopPolicyPublishRetrySchedule.delay(afterConsecutiveFailures: consecutiveFailures)
        cancelPending = scheduler(delay) { [weak self] in
            guard let self, self.generation == scheduled else { return }
            self.cancelPending = nil
            retry()
        }
        return delay
    }

    /// Records a successful publish, cancels any pending retry, and returns
    /// how many failures it recovered from (0 when nothing was failing).
    @discardableResult
    func noteSuccess() -> Int {
        let recovered = consecutiveFailures
        cancelPending?()
        cancelPending = nil
        generation &+= 1
        consecutiveFailures = 0
        failingRevision = nil
        firstFailureAt = nil
        return recovered
    }

    nonisolated static func taskScheduler(
        _ delay: TimeInterval,
        _ action: @escaping @MainActor () -> Void
    ) -> () -> Void {
        let task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            action()
        }
        return { task.cancel() }
    }
}

/// Persistence for the last accepted policy baseline.
///
/// Injectable so tests are hermetic: the Keychain item is keyed only by service
/// and account, so anything running as the same user shares one baseline. A
/// test that used the real store silently inherited a revision left behind by
/// another process and then rejected its own fixtures as rollbacks.
protocol AcceptedPolicyPersisting: AnyObject, Sendable {
    func load() -> DesktopEnforcementPolicy?
    func save(_ policy: DesktopEnforcementPolicy) throws
}

/// An in-memory baseline, for tests and for any context that must not touch the
/// shared Keychain item.
final class InMemoryAcceptedPolicyStore: AcceptedPolicyPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: DesktopEnforcementPolicy?

    init(_ initial: DesktopEnforcementPolicy? = nil) { stored = initial }

    func load() -> DesktopEnforcementPolicy? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func save(_ policy: DesktopEnforcementPolicy) throws {
        lock.lock(); defer { lock.unlock() }
        stored = policy
    }
}

/// A target-private, this-device-only baseline. Because no access group is
/// supplied, the controller app cannot replace the copy owned by the web-filter
/// system extension. This closes the reboot/restart gap in an in-memory-only baseline.
final class AcceptedDesktopPolicyStore: AcceptedPolicyPersisting, @unchecked Sendable {
    private let service = "com.GabrielPrice.ExecutiveDysfunction.accepted-desktop-policy.v1"
    private let account = "last-accepted-policy"

    func load() -> DesktopEnforcementPolicy? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(DesktopEnforcementPolicy.self, from: data)
    }

    func save(_ policy: DesktopEnforcementPolicy) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(policy)
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update = [kSecValueData as String: data]
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
            guard updateStatus == errSecSuccess else { throw DesktopPolicyError.keychain(updateStatus) }
        } else if status != errSecSuccess {
            throw DesktopPolicyError.keychain(status)
        }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

/// The provider's last accepted policy in a root-only file.
///
/// The Keychain copy alone was not enough: on the owner's laptop a provider
/// restarted after login found no baseline at all and came up at revision 0
/// with a bypass plan. A root system extension's legacy Keychain is not
/// something this code can prove readable at every point of boot and login,
/// whereas a file under `/Library/Application Support` on the system volume has
/// no data-protection class to wait for. The directory is 0700 and the file
/// 0600, both owned by root, so the signed-in user can neither read nor
/// replace it without administrator rights (which already suffice to remove the
/// filter). Anything else found at that path is ignored, never trusted.
final class RootOwnedAcceptedPolicyFileStore: AcceptedPolicyPersisting, @unchecked Sendable {
    static let defaultURL = URL(
        fileURLWithPath: "/Library/Application Support/ExecutiveDysfunction/provider/accepted-policy.json"
    )

    let fileURL: URL
    private let requiresRootOwnership: Bool
    private let lock = NSLock()

    init(fileURL: URL = defaultURL, requiresRootOwnership: Bool = true) {
        self.fileURL = fileURL
        self.requiresRootOwnership = requiresRootOwnership
    }

    func load() -> DesktopEnforcementPolicy? {
        lock.lock(); defer { lock.unlock() }
        guard isSafe(fileURL.deletingLastPathComponent(), directory: true),
              isSafe(fileURL, directory: false),
              let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(DesktopEnforcementPolicy.self, from: data)
    }

    func save(_ policy: DesktopEnforcementPolicy) throws {
        lock.lock(); defer { lock.unlock() }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard isSafe(directory, directory: true) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        // No protection class: this must be readable when the provider starts
        // at boot, before anyone has logged in.
        try encoder.encode(policy).write(to: fileURL, options: [.atomic])
        guard chmod(fileURL.path, 0o600) == 0 else { throw POSIXError(.EPERM) }
    }

    private func isSafe(_ url: URL, directory: Bool) -> Bool {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return false }
        let type = status.st_mode & S_IFMT
        guard type == (directory ? S_IFDIR : S_IFREG) else { return false }
        let forbidden = directory ? mode_t(S_IWGRP | S_IWOTH) : mode_t(S_IRWXG | S_IRWXO)
        guard status.st_mode & forbidden == 0 else { return false }
        return !requiresRootOwnership || status.st_uid == 0
    }
}

/// Reads the newest valid baseline from several stores and writes to all of
/// them. Saving succeeds if any store took the policy.
final class LayeredAcceptedPolicyStore: AcceptedPolicyPersisting, @unchecked Sendable {
    private let stores: [AcceptedPolicyPersisting]

    init(_ stores: [AcceptedPolicyPersisting]) { self.stores = stores }

    /// The provider's own baseline: the root-only file, then its Keychain item.
    static func providerDefault() -> LayeredAcceptedPolicyStore {
        LayeredAcceptedPolicyStore([RootOwnedAcceptedPolicyFileStore(), AcceptedDesktopPolicyStore()])
    }

    func load() -> DesktopEnforcementPolicy? {
        stores.compactMap { $0.load() }.max { $0.revision < $1.revision }
    }

    func save(_ policy: DesktopEnforcementPolicy) throws {
        var firstError: Error?
        var saved = false
        for store in stores {
            do { try store.save(policy); saved = true } catch { firstError = firstError ?? error }
        }
        if !saved, let firstError { throw firstError }
    }
}

/// How a provider session chooses the policy it starts with.
///
/// A fresh provider must begin from the last good policy, never from an empty
/// bypass plan. Sources in order of trust:
/// 1. the provider's own persisted last accepted policy (root-only);
/// 2. the provider configuration the signed app wrote to Network Extension
///    preferences, accepted on revision (not older) and publisher build;
/// 3. the HMAC-authenticated shared policy file, only if it is newer and
///    passes the stronger-only check against what is already chosen.
/// Each later source is merged over the earlier one exactly as the running
/// loader does (sessions carried forward, Retreat rules held under clock
/// tamper, pauses bounded), so a restart cannot reset those checks. Only when
/// no source holds a valid policy does the session start in pass-through, and
/// then it says so: `isEnforcingPolicy` is false.
enum DesktopProviderPolicySelection {
    enum Source: String, Equatable, Sendable {
        case none
        case providerBaseline = "provider-baseline"
        case providerConfiguration = "provider-configuration"
        case sharedFile = "shared-file"
        case directDelivery = "direct-delivery"
    }

    enum ConfigurationOutcome: Equatable {
        case absent
        case missingRevision
        case malformed
        case olderPublisherRejected
        case rollbackRejected
        case accepted(DesktopEnforcementPolicy)
    }

    struct Startup: Equatable {
        var policy: DesktopEnforcementPolicy
        var source: Source
        var configurationOutcome: ConfigurationOutcome

        /// False only when nothing anywhere held a policy: a first install,
        /// running in pass-through. Never reported as healthy.
        var isEnforcingPolicy: Bool { policy.revision > 0 }
    }

    /// The vendor-configuration rule the loader has always applied: no
    /// stronger-only check (see `ResilientDesktopPolicyLoader.current`), but
    /// never an older revision and never an older publishing app build.
    static func applyingConfiguration(
        _ configuration: [String: Any]?,
        over cached: DesktopEnforcementPolicy,
        at now: Date
    ) -> ConfigurationOutcome {
        guard let configuration else { return .absent }
        guard let revision = DesktopPolicyConfigurationTransport.revision(from: configuration) else {
            return .missingRevision
        }
        let proposed = DesktopPolicyConfigurationTransport.policy(from: configuration)
        if let proposed,
           !DesktopPublisherBuildFloor.accepts(proposed: proposed.publisherBuild, floor: cached.publisherBuild) {
            return .olderPublisherRejected
        }
        if revision < cached.revision { return .rollbackRejected }
        guard let proposed, proposed.revision == revision else { return .malformed }
        return .accepted(
            proposed
                .carryingForwardSessions(from: cached, at: now)
                .carryingForwardRetreatRulesUnderClockTamper(from: cached, at: now)
                .boundingPauses(from: cached, at: now)
        )
    }

    /// The shared-file rule: authenticated or monotonic-fallback content is
    /// taken only if it is not older, not from an older app build, and the same
    /// or stronger than what is enforced (unless the HMAC-covered weakening
    /// authorization is live).
    static func applyingSharedFile(
        _ loaded: DesktopEnforcementPolicy,
        over cached: DesktopEnforcementPolicy,
        at now: Date
    ) -> DesktopEnforcementPolicy? {
        guard loaded.revision >= cached.revision,
              DesktopPublisherBuildFloor.accepts(proposed: loaded.publisherBuild, floor: cached.publisherBuild),
              DesktopPolicyRestrictionEvaluator.canReplace(existing: cached, with: loaded, at: now) else {
            return nil
        }
        return loaded
            .carryingForwardSessions(from: cached, at: now)
            .boundingPauses(from: cached, at: now)
    }

    /// `sharedFile` must already be HMAC-verified; an unauthenticated or
    /// unreadable file is passed as nil.
    static func startup(
        baseline: DesktopEnforcementPolicy?,
        configuration: [String: Any]?,
        sharedFile: DesktopEnforcementPolicy?,
        at now: Date
    ) -> Startup {
        var policy = DesktopEnforcementPolicy.empty
        var source = Source.none
        if let baseline, baseline.revision > 0 {
            policy = baseline
            source = .providerBaseline
        }
        let outcome = applyingConfiguration(configuration, over: policy, at: now)
        if case let .accepted(accepted) = outcome, accepted.revision > 0,
           accepted.revision > policy.revision || source == .none {
            policy = accepted
            source = .providerConfiguration
        } else if case let .accepted(accepted) = outcome, accepted.revision == policy.revision {
            // Same revision as the baseline: the merge keeps the baseline's
            // session and pause bookkeeping, so either copy is equivalent.
            policy = accepted
        }
        if let sharedFile, sharedFile.revision > policy.revision,
           let accepted = applyingSharedFile(sharedFile, over: policy, at: now) {
            policy = accepted
            source = .sharedFile
        }
        return Startup(policy: policy, source: source, configurationOutcome: outcome)
    }
}

/// Keeps the last authenticated policy in memory. A corrupt, missing, or older
/// shared file never clears a previously accepted restriction snapshot.
///
/// `current()` sits on the packet and flow paths, so it must stay allocation-
/// light and must never perform file or Keychain I/O inline. Decoding the
/// vendor configuration on every flow, and writing the Keychain baseline on
/// every accepted read, is enough to starve the filter and present as a total
/// loss of connectivity rather than as a slow filter.
private enum VendorPolicyDiagnosticOutcome: String, Equatable {
    case rollbackRejected = "rollback-rejected"
    case accepted
    case malformedRejected = "malformed-rejected"
    case missingRevision = "missing-revision"
    case olderPublisherRejected = "older-publisher-rejected"
}

/// The filter's only check on who published a policy: never an app build
/// older than one it already accepted. A policy without a build (written
/// by a build from before this field) is accepted only until a build that
/// sets it has been accepted.
///
/// This is deliberately all the vendor path checks. A stronger-only check
/// there once rejected every later policy after a group was deleted, and
/// the filter enforced a stale snapshot forever. The floor cannot do that:
/// any newer or equal build is accepted, and installing the current build
/// always clears a refusal. Known limit: an older app copy can still replace
/// the filter itself with its own older version through system-extension
/// activation, which this check cannot see.
enum DesktopPublisherBuildFloor {
    static func accepts(proposed: Int?, floor: Int?) -> Bool {
        guard let floor else { return true }
        guard let proposed else { return false }
        return proposed >= floor
    }

    /// This app's build, published with every policy.
    static var currentAppBuild: Int? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap { Int($0) }
    }
}

private struct VendorPolicyDiagnosticKey: Equatable {
    var outcome: VendorPolicyDiagnosticOutcome
    var proposedRevision: UInt64?
    var cachedRevision: UInt64
}

final class ResilientDesktopPolicyLoader: @unchecked Sendable {
    private let logger = Logger(
        subsystem: "com.GabrielPrice.ExecutiveDysfunction.WebFilter",
        category: "policy-loader"
    )
    private let lock = NSLock()
    private let store = DesktopPolicyFileStore()
    private let acceptedStore: AcceptedPolicyPersisting
    private let refreshQueue = DispatchQueue(
        label: "com.GabrielPrice.ExecutiveDysfunction.policy-refresh",
        qos: .utility
    )
    private var cached: DesktopEnforcementPolicy
    /// The vendor-configuration revision already folded into `cached`. Without
    /// it the loader re-decodes the same JSON blob for the lifetime of the
    /// filter, because an accepted revision always satisfies `>= cached`.
    private var ingestedVendorRevision: UInt64?
    private var lastAttempt = Date.distantPast
    private var isRefreshing = false
    private var lastVendorDiagnostic: VendorPolicyDiagnosticKey?
    private var lastSharedDiagnostic: String?

    private var source: DesktopProviderPolicySelection.Source = .none
    private var lastRejection: PolicyRejection?

    /// The newest policy this filter refused, for its status.
    struct PolicyRejection: Equatable { var revision: UInt64; var reason: String }

    var currentRejection: PolicyRejection? {
        lock.lock(); defer { lock.unlock() }
        return lastRejection.flatMap { $0.revision > cached.revision ? $0 : nil }
    }

    private func noteRejectionLocked(
        _ outcome: DesktopProviderPolicySelection.ConfigurationOutcome,
        revision: UInt64
    ) {
        switch outcome {
        case .olderPublisherRejected:
            lastRejection = PolicyRejection(revision: revision, reason: "older-publisher")
        case .malformed:
            lastRejection = PolicyRejection(revision: revision, reason: "malformed")
        case .accepted, .absent, .missingRevision, .rollbackRejected:
            break
        }
    }

    /// Takes a policy sent straight to the running filter, after its signature
    /// has been checked. Same rules as the saved configuration. It is written
    /// to the filter's own store first and enforced only if that worked, so a
    /// restart can never bring back an older policy. Never call this from a
    /// flow callback. Returns nil on success.
    func acceptDirect(
        _ proposed: DesktopEnforcementPolicy,
        now: Date = Date()
    ) -> DesktopPolicyDirectDelivery.Refusal? {
        lock.lock()
        let base = cached
        if !DesktopPublisherBuildFloor.accepts(proposed: proposed.publisherBuild, floor: base.publisherBuild) {
            lastRejection = PolicyRejection(revision: proposed.revision, reason: "older-publisher")
            lock.unlock()
            return .olderPublisher
        }
        lock.unlock()
        if proposed.revision == base.revision { return nil }
        guard proposed.revision > base.revision else { return .olderRevision }
        let merged = proposed
            .carryingForwardSessions(from: base, at: now)
            .carryingForwardRetreatRulesUnderClockTamper(from: base, at: now)
            .boundingPauses(from: base, at: now)
        // On the same queue as every other baseline write, so they stay in order.
        guard refreshQueue.sync(execute: { (try? acceptedStore.save(merged)) != nil }) else { return .notPersisted }
        lock.lock()
        guard cached.revision < merged.revision else {
            // A saved configuration won the race; put its policy back on disk.
            let winner = cached
            lock.unlock()
            persist(winner)
            return winner.revision == proposed.revision ? nil : .olderRevision
        }
        cached = merged
        source = .directDelivery
        lock.unlock()
        logger.notice("policy_direct outcome=accepted revision=\(merged.revision, privacy: .public)")
        return nil
    }

    init(acceptedStore: AcceptedPolicyPersisting = LayeredAcceptedPolicyStore.providerDefault()) {
        self.acceptedStore = acceptedStore
        cached = acceptedStore.load() ?? .empty
        if cached.revision > 0 { source = .providerBaseline }
    }

    /// Where the enforced policy came from, for status and diagnostics.
    var currentSource: DesktopProviderPolicySelection.Source {
        lock.lock(); defer { lock.unlock() }
        return source
    }

    /// Chooses the policy a fresh provider session enforces from its first
    /// verdict: the newest valid of the persisted baseline and the provider
    /// configuration (`DesktopProviderPolicySelection.startup`).
    ///
    /// No disk or Keychain I/O happens here, because `startFilter` is the
    /// outage boundary. The baseline was read when the loader was created; the
    /// refresh scheduled by the next `current()` re-reads it if it was missing
    /// and folds in the authenticated shared file (which the root extension
    /// normally cannot reach: its App Group container is root's, not the
    /// signed-in user's).
    func startSession(
        vendorConfiguration: [String: Any]?,
        now: Date = Date()
    ) -> DesktopProviderPolicySelection.Startup {
        lock.lock()
        let previous = cached
        let startup = DesktopProviderPolicySelection.startup(
            baseline: cached,
            configuration: vendorConfiguration,
            sharedFile: nil,
            at: now
        )
        cached = startup.policy
        if startup.source == .providerConfiguration || startup.policy.revision == 0 {
            source = startup.source
        }
        let proposedRevision = DesktopPolicyConfigurationTransport.revision(from: vendorConfiguration)
        switch startup.configurationOutcome {
        case .accepted, .olderPublisherRejected:
            ingestedVendorRevision = proposedRevision
        case .absent, .missingRevision, .malformed, .rollbackRejected:
            break
        }
        if let outcome = Self.diagnosticOutcome(startup.configurationOutcome) {
            logVendorTransitionLocked(outcome, proposedRevision: proposedRevision, cachedRevision: cached.revision)
        }
        // Refresh at once: re-reads a missing baseline and the shared file.
        lastAttempt = .distantPast
        lock.unlock()
        if startup.policy != previous, startup.policy.revision > 0 { persist(startup.policy) }
        return startup
    }

    private static func diagnosticOutcome(
        _ outcome: DesktopProviderPolicySelection.ConfigurationOutcome
    ) -> VendorPolicyDiagnosticOutcome? {
        switch outcome {
        case .absent: nil
        case .missingRevision: .missingRevision
        case .malformed: .malformedRejected
        case .olderPublisherRejected: .olderPublisherRejected
        case .rollbackRejected: .rollbackRejected
        case .accepted: .accepted
        }
    }

    func current(
        vendorConfiguration: [String: Any]? = nil,
        now: Date = Date()
    ) -> DesktopEnforcementPolicy {
        lock.lock()

        // The vendor configuration is authoritative and is applied on its
        // revision alone.
        //
        // It reaches the filter only by way of the signed containing app
        // writing system-owned Network Extension preferences, which already
        // requires the administrator rights needed to remove the filter
        // outright. The stronger-only evaluator therefore buys nothing here,
        // and it caused real harm: a baseline naming a rule the user has since
        // deleted can never be matched again, so every later policy was
        // rejected and the filter enforced one stale snapshot forever, with no
        // way to observe or clear it. Newly blocked domains simply never
        // arrived.
        //
        // Tamper resistance still belongs on the shared file, which is
        // user-writable; `scheduleRefresh` keeps the strict evaluator there.
        // Rollback and older publishers are still refused
        // (`DesktopProviderPolicySelection.applyingConfiguration`).
        if let proposedRevision = DesktopPolicyConfigurationTransport.revision(
            from: vendorConfiguration
        ), proposedRevision != ingestedVendorRevision {
            let outcome = DesktopProviderPolicySelection.applyingConfiguration(
                vendorConfiguration,
                over: cached,
                at: now
            )
            switch outcome {
            case .olderPublisherRejected:
                // An older kept copy of the app: its gates may be weaker.
                // Latched, so the filter does not re-decode it on every flow;
                // the next publish carries a new revision.
                ingestedVendorRevision = proposedRevision
            case let .accepted(merged):
                // Latched only on acceptance, so a proposal rejected for a
                // transient reason is retried rather than skipped forever.
                // A running session outlives the policy that started it: the
                // merge carries sessions forward, holds Retreat rules under
                // clock tamper and bounds pauses.
                ingestedVendorRevision = proposedRevision
                cached = merged
                source = .providerConfiguration
                persist(merged)
            case .rollbackRejected:
                // The accepted revision only rises, so this can never be
                // accepted later. Usual after a direct delivery, which leaves
                // the saved configuration behind; latched so it is not decoded
                // again on every flow.
                ingestedVendorRevision = proposedRevision
            case .absent, .missingRevision, .malformed:
                break
            }
            noteRejectionLocked(outcome, revision: proposedRevision)
            if let diagnostic = Self.diagnosticOutcome(outcome) {
                logVendorTransitionLocked(
                    diagnostic,
                    proposedRevision: proposedRevision,
                    cachedRevision: cached.revision
                )
            }
        } else if vendorConfiguration != nil,
                  DesktopPolicyConfigurationTransport.revision(from: vendorConfiguration) == nil {
            logVendorTransitionLocked(
                .missingRevision,
                proposedRevision: nil,
                cachedRevision: cached.revision
            )
        }

        let shouldRefresh = !isRefreshing && now.timeIntervalSince(lastAttempt) >= 2
        if shouldRefresh {
            lastAttempt = now
            isRefreshing = true
        }
        let snapshot = cached
        lock.unlock()

        if shouldRefresh { scheduleRefresh(minimumRevision: snapshot.revision) }
        return snapshot
    }

    /// Reads the shared file and Keychain off the network path and folds the
    /// result in only if it is same-or-stronger. A refresh that fails leaves
    /// the last accepted snapshot untouched. While nothing is enforced it also
    /// re-reads the provider's own baseline, in case that store was not yet
    /// readable when the loader was created.
    private func scheduleRefresh(minimumRevision: UInt64) {
        refreshQueue.async { [self] in
            let baseline = minimumRevision == 0 ? acceptedStore.load() : nil
            let loaded: DesktopEnforcementPolicy?
            let source: String
            do {
                loaded = try store.loadVerified(minimumRevision: minimumRevision)
                source = "verified"
            } catch {
                do {
                    loaded = try store.loadForMonotonicFallback(minimumRevision: minimumRevision)
                    source = "monotonic-fallback"
                } catch {
                    loaded = nil
                    source = "unavailable"
                }
            }
            let now = Date()
            lock.lock()
            isRefreshing = false
            if let baseline, baseline.revision > cached.revision {
                cached = baseline
                self.source = .providerBaseline
                logSharedTransitionLocked(
                    "baseline-recovered",
                    loadedRevision: baseline.revision,
                    cachedRevision: cached.revision
                )
            }
            if let loaded,
               let accepted = DesktopProviderPolicySelection.applyingSharedFile(loaded, over: cached, at: now) {
                let changed = accepted != cached
                cached = accepted
                if changed { self.source = .sharedFile }
                logSharedTransitionLocked(
                    changed ? "\(source)-accepted" : "\(source)-unchanged",
                    loadedRevision: accepted.revision,
                    cachedRevision: cached.revision
                )
                lock.unlock()
                if changed {
                    do {
                        try acceptedStore.save(accepted)
                    } catch {
                        let error = error as NSError
                        logger.error(
                            "policy_baseline_persist_failed revision=\(accepted.revision, privacy: .public) error_domain=\(error.domain, privacy: .public) error_code=\(error.code, privacy: .public) description=\(error.localizedDescription, privacy: .private)"
                        )
                    }
                }
                return
            }
            logSharedTransitionLocked(
                loaded == nil ? source : "restriction-rejected",
                loadedRevision: loaded?.revision,
                cachedRevision: cached.revision
            )
            lock.unlock()
        }
    }

    private func persist(_ policy: DesktopEnforcementPolicy) {
        refreshQueue.async { [acceptedStore, logger] in
            do {
                try acceptedStore.save(policy)
            } catch {
                let error = error as NSError
                logger.error(
                    "policy_baseline_persist_failed revision=\(policy.revision, privacy: .public) error_domain=\(error.domain, privacy: .public) error_code=\(error.code, privacy: .public) description=\(error.localizedDescription, privacy: .private)"
                )
            }
        }
    }

    private func logVendorTransitionLocked(
        _ outcome: VendorPolicyDiagnosticOutcome,
        proposedRevision: UInt64?,
        cachedRevision: UInt64
    ) {
        let key = VendorPolicyDiagnosticKey(
            outcome: outcome,
            proposedRevision: proposedRevision,
            cachedRevision: cachedRevision
        )
        guard key != lastVendorDiagnostic else { return }
        lastVendorDiagnostic = key
        logger.notice(
            "policy_vendor outcome=\(outcome.rawValue, privacy: .public) proposed_revision=\(proposedRevision ?? 0, privacy: .public) cached_revision=\(cachedRevision, privacy: .public)"
        )
    }

    private func logSharedTransitionLocked(
        _ outcome: String,
        loadedRevision: UInt64?,
        cachedRevision: UInt64
    ) {
        let key = "\(outcome):\(loadedRevision.map(String.init) ?? "none"):\(cachedRevision)"
        guard key != lastSharedDiagnostic else { return }
        lastSharedDiagnostic = key
        logger.notice(
            "policy_shared outcome=\(outcome, privacy: .public) loaded_revision=\(loadedRevision ?? 0, privacy: .public) cached_revision=\(cachedRevision, privacy: .public)"
        )
    }
}
