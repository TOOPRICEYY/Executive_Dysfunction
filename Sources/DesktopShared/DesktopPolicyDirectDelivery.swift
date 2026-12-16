import CryptoKit
import Foundation

/// Hands a new policy to the running filter without restarting it.
///
/// Saving the filter configuration is the durable way to deliver a policy, but
/// it disables, re-activates and restarts the filter, which took 10 to 25
/// seconds on a real Mac: time taken out of every peek and pause. The direct
/// path sends the same policy over the filter's Mach service instead.
///
/// The connection itself carries no authority. The policy is signed with a key
/// derived from the app's protected policy key, and the filter checks it with
/// the public key the app wrote into the system-owned filter configuration the
/// last time it was saved. Without that key (an older app or filter) the
/// filter refuses, and the app falls back to saving the configuration. The
/// filter also applies every rule the configuration path applies: never an
/// older revision, never an older publishing build, lockdown sessions and
/// Retreats carried forward, pauses bounded. Every change is sent this way
/// first; only a refusal or no answer leads to a configuration save, which
/// also means an ordinary change no longer switches blocking off for seconds.
enum DesktopPolicyDirectDelivery {
    private static let domain = Data("holdfast.desktop-policy.direct-delivery.v1".utf8)

    struct Envelope: Codable, Equatable {
        var policyData: Data
        var signature: Data
    }

    enum Refusal: String, Codable, Equatable, Sendable {
        case filterStopped = "filter-stopped"
        case noSigningKey = "no-signing-key"
        case badSignature = "bad-signature"
        case malformed
        case olderPublisher = "older-publisher"
        case olderRevision = "older-revision"
        case notPersisted = "not-persisted"
        case notApplied = "not-applied"
    }

    /// The filter's answer. `appliedRevision` is set only once its rules are
    /// installed, never when the policy was merely received.
    struct Reply: Codable, Equatable, Sendable {
        var appliedRevision: UInt64?
        var refusal: Refusal?
    }

    static func signingKey(policyKey: Data) throws -> Curve25519.Signing.PrivateKey {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: policyKey),
            salt: Data(),
            info: domain,
            outputByteCount: 32
        )
        return try Curve25519.Signing.PrivateKey(rawRepresentation: derived.withUnsafeBytes { Data($0) })
    }

    static func seal(_ policy: DesktopEnforcementPolicy, policyKey: Data) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let policyData = try encoder.encode(policy)
        let signature = try signingKey(policyKey: policyKey).signature(for: domain + policyData)
        return try JSONEncoder().encode(Envelope(policyData: policyData, signature: signature))
    }

    static func open(_ data: Data, publicKey: Data?) -> Result<DesktopEnforcementPolicy, OpenFailure> {
        guard let publicKey, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            return .failure(OpenFailure(refusal: .noSigningKey))
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            return .failure(OpenFailure(refusal: .malformed))
        }
        guard key.isValidSignature(envelope.signature, for: domain + envelope.policyData) else {
            return .failure(OpenFailure(refusal: .badSignature))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let policy = try? decoder.decode(DesktopEnforcementPolicy.self, from: envelope.policyData),
              policy.revision > 0 else {
            return .failure(OpenFailure(refusal: .malformed))
        }
        return .success(policy)
    }

    struct OpenFailure: Error, Equatable { var refusal: Refusal }

    /// Only the team's own signed app (or filter) may be at the other end.
    static func codeRequirement(identifier: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(DesktopEnforcementConstants.teamIdentifier)\""
    }
}

@objc protocol DesktopPolicyDirectDeliveryXPC {
    func deliverPolicy(_ envelope: Data, reply: @escaping @Sendable (Data) -> Void)
}

extension DesktopEnforcementPolicy {
    /// The next instant after `now` at which the rules in force may change: a
    /// pass, pause, Retreat or lockdown boundary, or the next whole minute
    /// (schedules change on minutes). The filter wakes then, so blocking
    /// returns on time instead of at its next five-second check.
    func nextEnforcementBoundary(after now: Date) -> Date {
        let minute = Date(timeIntervalSince1970: (floor(now.timeIntervalSince1970 / 60) + 1) * 60)
        var candidates = rules.flatMap { rule in
            [rule.pausedUntil, rule.pendingPauseOpensAt, rule.pendingPauseUntil, rule.activeFrom, rule.activeUntil,
             rule.hallPassStartedAt, rule.hallPassBoundedEnd, rule.peekStartedAt, rule.peekBoundedEnd]
        }.compactMap { $0 }
        candidates += (lockdownSessions ?? []).flatMap { [$0.startedAt, $0.endsAt] }
        return candidates.filter { $0 > now }.min().map { min($0, minute) } ?? minute
    }
}

/// Whether this copy of the app can get a new grant into the filter at all.
/// When it cannot, the grant is refused before anything is used.
enum DesktopGrantDeliveryGate {
    /// Set when the running filter, or the rules it has accepted, come from a
    /// newer Holdfast than this one: it will never take this copy's rules.
    static func olderAppNotice(
        hold: MacFilterReplacementHandoff.Hold?,
        status: FilterEnforcementStatus?,
        ownBuild: String,
        now: Date
    ) -> String? {
        if case let .installedFilterKept(build, reason) = hold, reason == .newerThanApp {
            return message(own: ownBuild, newer: build)
        }
        if case let .installedFilterCannotBeEnabled(build, reason) = hold, reason == .newerThanApp {
            return message(own: ownBuild, newer: build)
        }
        guard let status = fresh(status, now: now), let own = Int(ownBuild) else { return nil }
        let newest = [status.diagnostics.flatMap { Int($0.providerBuild) }, status.acceptedPublisherBuild]
            .compactMap { $0 }.max()
        guard let newest, newest > own else { return nil }
        return message(own: ownBuild, newer: String(newest))
    }

    /// Why a peek, pass or pause cannot open right now, or nil.
    static func refusal(
        hold: MacFilterReplacementHandoff.Hold?,
        status: FilterEnforcementStatus?,
        health: FilterEnforcementSummary.Health,
        isAwaitingApproval: Bool,
        ownBuild: String,
        now: Date
    ) -> String? {
        let unused = "Nothing was used."
        if let older = olderAppNotice(hold: hold, status: status, ownBuild: ownBuild, now: now) { return "\(older) \(unused)" }
        switch hold {
        case .replacementUnfinished:
            return "The web filter update hasn't finished, so this can't open yet. Holdfast keeps trying. \(unused)"
        case .installedFilterKept, .installedFilterCannotBeEnabled:
            return "This copy of Holdfast can't reach the installed web filter, so this can't open. \(unused)"
        case nil: break
        }
        if isAwaitingApproval {
            return "The web filter is waiting for your approval in System Settings, so this can't open yet. \(unused)"
        }
        if let status = fresh(status, now: now), let running = status.diagnostics.flatMap({ Int($0.providerBuild) }),
           let own = Int(ownBuild), running < own {
            return "The web filter is still updating to this version of Holdfast. Try again in a moment. \(unused)"
        }
        if case .behind = health {
            return "The web filter hasn't picked up your latest rules yet, so this can't open right now. Holdfast keeps retrying. \(unused)"
        }
        return nil
    }

    private static func fresh(_ status: FilterEnforcementStatus?, now: Date) -> FilterEnforcementStatus? {
        status.flatMap { abs(now.timeIntervalSince($0.updatedAt)) <= FilterEnforcementSummary.staleAfter ? $0 : nil }
    }

    private static func message(own: String, newer: String) -> String {
        "This copy of Holdfast (build \(own)) is older than the installed web filter (build \(newer)), so the filter won't take its rules. It keeps blocking with the rules it has. Install the latest Holdfast to fix this."
    }
}

/// A hall pass or peek published to the filter but not yet seen in force.
/// Kept in the protected ledger, so quitting the app changes nothing.
struct UnconfirmedLocalPass: Codable, Equatable {
    var pass: LocalPass
    /// The first published policy revision that carries the pass.
    var revision: UInt64
    var publishedAt: Date
    var penaltyID: UUID? = nil
    var bonusCostMinutes: Int? = nil
}

/// Decides what became of an unconfirmed pass from the filter's own root-owned
/// status file, and from nothing the app or the person says.
///
/// The filter's revision only ever rises, and it persists a policy before
/// enforcing it. So a live filter still reporting a revision below the one
/// that first carried the pass proves the pass never opened. Anything else (a
/// missing, stale or editable status, revision 0, or a revision at or past the
/// pass) is not proof, and the use stays used.
enum LocalPassConfirmation {
    static let storageKey = "local-pass.unconfirmed.v1"
    /// Longer than the slowest ordinary delivery seen (25 s).
    static let giveBackAfter: TimeInterval = 45
    /// With no proof either way for this long, the use is simply kept.
    static let abandonAfter: TimeInterval = 24 * 3_600

    enum Outcome: Equatable {
        case waiting
        /// The filter has accepted the pass but is still installing its rules.
        case applying
        case opened
        case giveBack
        case keepUse
    }

    static func outcome(
        for record: UnconfirmedLocalPass,
        status: FilterEnforcementStatus?,
        statusIsRootOwned: Bool,
        deliveryInFlight: Bool,
        sitesResolve: Bool,
        now: Date
    ) -> Outcome {
        let expired: Outcome = now.timeIntervalSince(record.publishedAt) >= abandonAfter ? .keepUse : .waiting
        guard let status else { return expired }
        if status.revision >= record.revision {
            let isInstalled = status.macFilterSettings.map {
                ($0.appliedPolicyRevision ?? 0) >= record.revision && $0.isFiltering != false } ?? true
            if !isInstalled || !sitesResolve {
                // It may already be letting connections through: never given
                // back. `sitesResolve` is false while macOS still sends a
                // site to the block page.
                return now >= record.pass.boundedEnd ? .keepUse : .applying
            }
            return .opened
        }
        guard statusIsRootOwned, !deliveryInFlight, status.revision > 0,
              abs(now.timeIntervalSince(status.updatedAt)) <= FilterEnforcementSummary.staleAfter,
              status.updatedAt.timeIntervalSince(record.publishedAt) >= giveBackAfter else { return expired }
        return .giveBack
    }

    /// The sites `pass` should have opened: in its groups, and not blocked by
    /// anything else the filter reports.
    static func openedSites(
        _ ruleIDs: Set<UUID>,
        in policy: DesktopEnforcementPolicy?,
        stillBlocked: [String]
    ) -> Set<String> {
        func base(_ name: String) -> String? {
            BlockPageHostPolicy.normalizedDomain(name).map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        }
        let blocked = Set(stillBlocked.compactMap(base))
        let sites = Set((policy?.rules ?? []).filter { ruleIDs.contains($0.id) && $0.enforcementMode != .fortressAllowList }
            .flatMap(\.domains).compactMap(base))
        return sites.filter { site in !blocked.contains { site == $0 || site.hasSuffix("." + $0) } }
    }

    static func load(from storage: any KeyValueLedger) -> [UnconfirmedLocalPass] {
        storage.data(forKey: storageKey).flatMap { try? JSONDecoder().decode([UnconfirmedLocalPass].self, from: $0) } ?? []
    }

    static func save(_ records: [UnconfirmedLocalPass], to storage: any KeyValueLedger) {
        if records.isEmpty { storage.removeObject(forKey: storageKey) }
        else { storage.set(try? JSONEncoder().encode(records), forKey: storageKey) }
    }
}
