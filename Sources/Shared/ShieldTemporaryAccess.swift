import FamilyControls
import Foundation
import ManagedSettings

/// A short-lived handoff from Apple's shield extension to the containing app.
/// The opaque activity token stays inside the extension; the app receives only
/// the exact rule IDs that were eligible when the user made the request.
struct PendingTemporaryAccessRequest: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var eligibleRuleIDs: [UUID]
    /// `nil` supports systems whose shield offers one secondary button rather
    /// than the three-item 10/30/60-minute submenu. The app asks for a duration.
    var duration: TemporaryAccessDuration?
    var createdAt: Date
    var expiresAt: Date
}

enum ShieldTemporaryAccessCoordinator {
    static let requestLifetime: TimeInterval = 10 * 60

    private static let appGroupIdentifier = "group.com.GabrielPrice.ExecutiveDysfunction"
    private static let rulesKey = "blocking.rules.v1"
    private static let allowancesKey = "lockdown.rule-time-allowances.v1"
    private static let pendingRequestKey = "lockdown.pending-temporary-access.v1"

    static func trustedNow() -> Date {
        ClockTamperGuard.shared.installIfNeeded(defaults: sharedDefaults)
        return ClockTamperGuard.shared.conservativeNow()
    }

    static func loadRules() -> [BlockingRule] {
        loadRules(defaults: sharedDefaults)
    }

    static func eligibleRuleIDs(
        forApplication token: ApplicationToken,
        rules: [BlockingRule],
        at now: Date = trustedNow()
    ) -> [UUID] {
        eligibleRuleIDs(for: .init(application: token), rules: rules, at: now)
    }

    static func eligibleRuleIDs(
        forWebDomain token: WebDomainToken,
        rules: [BlockingRule],
        at now: Date = trustedNow()
    ) -> [UUID] {
        eligibleRuleIDs(for: .init(webDomain: token), rules: rules, at: now)
    }

    static func eligibleRuleIDs(
        forCategory token: ActivityCategoryToken,
        rules: [BlockingRule],
        at now: Date = trustedNow()
    ) -> [UUID] {
        eligibleRuleIDs(for: .init(category: token), rules: rules, at: now)
    }

    /// Saves one pending request. A later shield action intentionally replaces
    /// an earlier one, while ID-scoped clearing prevents an old sheet from
    /// deleting that newer request when it closes.
    @discardableResult
    static func savePendingRequest(
        eligibleRuleIDs: [UUID],
        duration: TemporaryAccessDuration?,
        now: Date = Date()
    ) -> PendingTemporaryAccessRequest? {
        savePendingRequest(
            eligibleRuleIDs: eligibleRuleIDs,
            duration: duration,
            now: now,
            defaults: sharedDefaults
        )
    }

    static func loadPendingRequest(now: Date = Date()) -> PendingTemporaryAccessRequest? {
        loadPendingRequest(now: now, defaults: sharedDefaults)
    }

    static func clearPendingRequest(id: UUID) {
        clearPendingRequest(id: id, defaults: sharedDefaults)
    }

    // MARK: - Testable persistence boundary

    static func loadRules(defaults: UserDefaults) -> [BlockingRule] {
        guard let data = defaults.data(forKey: rulesKey),
              let rules = try? JSONDecoder().decode([BlockingRule].self, from: data)
        else { return [] }
        return rules
    }

    @discardableResult
    static func savePendingRequest(
        eligibleRuleIDs: [UUID],
        duration: TemporaryAccessDuration?,
        now: Date,
        defaults: UserDefaults
    ) -> PendingTemporaryAccessRequest? {
        let eligible = Array(Set(eligibleRuleIDs)).sorted { $0.uuidString < $1.uuidString }
        guard !eligible.isEmpty else { return nil }
        let request = PendingTemporaryAccessRequest(
            id: UUID(),
            eligibleRuleIDs: eligible,
            duration: duration,
            createdAt: now,
            expiresAt: now.addingTimeInterval(requestLifetime)
        )
        guard let data = try? JSONEncoder().encode(request) else { return nil }
        defaults.set(data, forKey: pendingRequestKey)
        return request
    }

    static func loadPendingRequest(
        now: Date,
        defaults: UserDefaults
    ) -> PendingTemporaryAccessRequest? {
        guard let data = defaults.data(forKey: pendingRequestKey),
              let request = try? JSONDecoder().decode(PendingTemporaryAccessRequest.self, from: data),
              !request.eligibleRuleIDs.isEmpty,
              now >= request.createdAt,
              now < request.expiresAt
        else {
            defaults.removeObject(forKey: pendingRequestKey)
            return nil
        }
        return request
    }

    static func clearPendingRequest(id: UUID, defaults: UserDefaults) {
        guard let data = defaults.data(forKey: pendingRequestKey),
              let request = try? JSONDecoder().decode(PendingTemporaryAccessRequest.self, from: data),
              request.id == id else { return }
        defaults.removeObject(forKey: pendingRequestKey)
    }

    /// Shared core for opaque token matching. A block list owns a target when it
    /// selected that token; a Fortress rule owns it when the target is absent
    /// from that rule's exception selection.
    static func eligibleRuleIDs(
        rules: [BlockingRule],
        at now: Date,
        activeAllowanceRuleIDs: Set<UUID> = [],
        currentlyEnforcedRuleIDs: Set<UUID>? = nil,
        lockdownRuleIDs: Set<UUID> = [],
        targetIsSelected: (BlockingRule) -> Bool
    ) -> [UUID] {
        rules.compactMap { rule -> UUID? in
            let isCurrentlyEnforcing = currentlyEnforcedRuleIDs?.contains(rule.id)
                ?? (rule.usageLimitEnabled || rule.windows.contains(where: { $0.isActive(at: now) }))
            guard rule.isEnabled,
                  rule.lockdownPolicy.allowsTimeExtensions,
                  !activeAllowanceRuleIDs.contains(rule.id),
                  !lockdownRuleIDs.contains(rule.id),
                  isCurrentlyEnforcing
            else { return nil }
            let selected = targetIsSelected(rule)
            switch rule.enforcementMode {
            case .blockList:
                return selected ? rule.id : nil
            case .fortressAllowList:
                return selected ? nil : rule.id
            }
        }
        .reduce(into: Set<UUID>()) { result, id in _ = result.insert(id) }
        .sorted { $0.uuidString < $1.uuidString }
    }

    static func activeAllowanceRuleIDs(
        at now: Date,
        defaults: UserDefaults
    ) -> Set<UUID> {
        guard let data = defaults.data(forKey: allowancesKey),
              let allowances = try? JSONDecoder().decode([UUID: RuleTimeAllowance].self, from: data)
        else { return [] }
        return Set(allowances.values.filter { $0.isActive(at: now) }.map(\.ruleID))
    }

    /// Named Managed Settings stores are the authoritative provenance for a
    /// shield. A usage limit is not active merely because it is configured; its
    /// per-rule store receives restrictions only after the threshold fires.
    static func currentlyEnforcedRuleIDs(in rules: [BlockingRule]) -> Set<UUID> {
        Set(rules.compactMap { rule in
            let activeWindow = rule.windows.contains { window in
                storeHasRestrictions(named: "ed.w.\(rule.id.uuidString).\(window.id.uuidString)")
            }
            let activeUsage = storeHasRestrictions(named: "ed.u.\(rule.id.uuidString)")
            return activeWindow || activeUsage ? rule.id : nil
        })
    }

    private static func storeHasRestrictions(named rawName: String) -> Bool {
        let store = ManagedSettingsStore(named: ManagedSettingsStore.Name(rawName))
        return store.shield.applications != nil
            || store.shield.applicationCategories != nil
            || store.shield.webDomains != nil
            || store.shield.webDomainCategories != nil
            || store.webContent.blockedByFilter != nil
    }

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: appGroupIdentifier) ?? .standard
    }
}

/// Names the Blocking Groups behind a shield, so the block screen tells the
/// truth about which group is holding an app, site or category. Pure: the
/// store names and rule names come in, a short subtitle lead goes out.
enum ShieldBlockerNaming {
    enum Reason: Int, Comparable, Sendable {
        case schedule
        case usageLimit
        case lockdown

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Blocker: Equatable, Sendable {
        var ruleID: UUID
        var name: String
        var reason: Reason
    }

    /// Two names fit a shield subtitle before it truncates.
    static let nameLimit = 2

    /// The rule a Holdfast store belongs to, and why it shields:
    /// `ed.w.<rule>.<window>` a scheduled time block, `ed.u.<rule>` a usage
    /// limit that was reached, `ed.l.<session>.<rule>` (and `.current`) a
    /// lockdown. `ed.x` / `ed.ub` are monitor names with no store; anything
    /// else (`ed.guard`) shields nothing by group.
    static func parse(storeName: String) -> (ruleID: UUID, reason: Reason)? {
        let parts = storeName.split(separator: ".").map(String.init)
        guard parts.count >= 3, parts[0] == "ed" else { return nil }
        switch parts[1] {
        case "w" where parts.count >= 4:
            return UUID(uuidString: parts[2]).map { ($0, .schedule) }
        case "u" where parts.count == 3:
            return UUID(uuidString: parts[2]).map { ($0, .usageLimit) }
        case "l" where parts.count >= 4:
            return UUID(uuidString: parts[3]).map { ($0, .lockdown) }
        default:
            return nil
        }
    }

    /// Holdfast store names that may shield for these rules and lockdowns.
    static func candidateStoreNames(rules: [BlockingRule], lockdowns: [(sessionID: UUID, ruleIDs: [UUID])]) -> [String] {
        var names: [String] = []
        for rule in rules {
            names += rule.windows.map { "ed.w.\(rule.id.uuidString).\($0.id.uuidString)" }
            names.append("ed.u.\(rule.id.uuidString)")
        }
        for session in lockdowns {
            for ruleID in session.ruleIDs {
                let base = "ed.l.\(session.sessionID.uuidString).\(ruleID.uuidString)"
                names += [base, base + ".current"]
            }
        }
        return names
    }

    /// One entry per group, its strongest reason kept (lockdown, then usage
    /// limit, then schedule), ordered by name so the line is stable.
    static func blockers(storeNames: [String], ruleNames: [UUID: String]) -> [Blocker] {
        var reasons: [UUID: Reason] = [:]
        for name in storeNames {
            guard let (ruleID, reason) = parse(storeName: name) else { continue }
            reasons[ruleID] = max(reasons[ruleID] ?? reason, reason)
        }
        return blockers(reasons: reasons, ruleNames: ruleNames)
    }

    static func blockers(reasons: [UUID: Reason], ruleNames: [UUID: String]) -> [Blocker] {
        reasons.map { id, reason in
            Blocker(ruleID: id, name: displayName(ruleNames[id]), reason: reason)
        }
        .sorted { $0.name != $1.name ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.ruleID.uuidString < $1.ruleID.uuidString }
    }

    /// "Blocked by Work focus", "Blocked by Work focus and Social · daily
    /// limit reached", "Blocked by A, B and 2 more". Nil with no blockers.
    static func lead(_ blockers: [Blocker]) -> String? {
        guard !blockers.isEmpty else { return nil }
        let shown = blockers.prefix(nameLimit).map { blocker -> String in
            switch blocker.reason {
            case .schedule: return blocker.name
            case .usageLimit: return "\(blocker.name) · daily limit reached"
            case .lockdown: return "\(blocker.name) · lockdown"
            }
        }
        let rest = blockers.count - shown.count
        let names: String
        if rest > 0 {
            names = shown.joined(separator: ", ") + " and \(rest) more"
        } else {
            names = shown.joined(separator: " and ")
        }
        return "Blocked by \(names)"
    }

    private static func displayName(_ name: String?) -> String {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "a Holdfast group" }
        return trimmed.count > 28 ? String(trimmed.prefix(27)) + "…" : trimmed
    }
}

extension ShieldTemporaryAccessCoordinator {
    /// The item a shield is being drawn for; any token may be absent.
    struct ShieldedItem {
        var application: ApplicationToken?
        var webDomain: WebDomainToken?
        var category: ActivityCategoryToken?

        func isSelected(in rule: BlockingRule) -> Bool {
            let selection = rule.selection
            return application.map(selection.applicationTokens.contains) == true
                || webDomain.map(selection.webDomainTokens.contains) == true
                || category.map(selection.categoryTokens.contains) == true
        }
    }

    private struct LockdownRecord: Decodable {
        var id: UUID
        var rules: [BlockingRule]
        var startedAt: Date
        var endsAt: Date
    }

    private static func activeLockdowns(at now: Date, defaults: UserDefaults) -> [LockdownRecord] {
        (defaults.data(forKey: "enforcement.timed-lockdowns.v1")
            .flatMap { try? JSONDecoder().decode([LockdownRecord].self, from: $0) } ?? [])
            .filter { $0.startedAt <= now && now < $0.endsAt }
    }

    static func eligibleRuleIDs(for item: ShieldedItem, rules: [BlockingRule], at now: Date = trustedNow()) -> [UUID] {
        guard item.application != nil || item.webDomain != nil || item.category != nil else { return [] }
        return eligibleRuleIDs(
            rules: rules, at: now,
            activeAllowanceRuleIDs: activeAllowanceRuleIDs(at: now, defaults: sharedDefaults),
            currentlyEnforcedRuleIDs: currentlyEnforcedRuleIDs(in: rules),
            lockdownRuleIDs: Set(activeLockdowns(at: now, defaults: sharedDefaults).flatMap { $0.rules.map(\.id) })
        ) { rule in item.isSelected(in: rule) }
    }

    /// Which groups' stores shield this item right now, read from the named
    /// Managed Settings stores themselves rather than inferred from schedules.
    /// When no store can be seen to hold it (a token Screen Time did not hand
    /// over, or a policy shape not read here), falls back to the enforcing
    /// groups whose selections contain it.
    static func blockers(for item: ShieldedItem, at now: Date = trustedNow()) -> [ShieldBlockerNaming.Blocker] {
        let defaults = sharedDefaults
        let rules = loadRules(defaults: defaults)
        let lockdowns = activeLockdowns(at: now, defaults: defaults)
        var names: [UUID: String] = [:]
        for rule in lockdowns.flatMap(\.rules) { names[rule.id] = rule.name }
        for rule in rules { names[rule.id] = rule.name }

        let candidates = ShieldBlockerNaming.candidateStoreNames(
            rules: rules,
            lockdowns: lockdowns.map { ($0.id, $0.rules.map(\.id)) }
        )
        let holding = candidates.filter { storeShields(named: $0, item: item) }
        let found = ShieldBlockerNaming.blockers(storeNames: holding, ruleNames: names)
        if !found.isEmpty { return found }

        // Fallback: selection membership among groups whose stores are active.
        let enforcing = currentlyEnforcedRuleIDs(in: rules)
        let selected = rules.filter { rule in
            guard enforcing.contains(rule.id) else { return false }
            let contains = item.isSelected(in: rule)
            return rule.enforcementMode == .fortressAllowList ? !contains : contains
        }
        // Which store shields is unknown here, so no usage-limit wording.
        return ShieldBlockerNaming.blockers(
            reasons: Dictionary(selected.map { ($0.id, .schedule) }, uniquingKeysWith: { first, _ in first }),
            ruleNames: names
        )
    }

    private static func storeShields(named rawName: String, item: ShieldedItem) -> Bool {
        let shield = ManagedSettingsStore(named: ManagedSettingsStore.Name(rawName)).shield
        if let token = item.application {
            if shield.applications?.contains(token) == true { return true }
            if let policy = shield.applicationCategories {
                switch policy {
                case let .all(except):
                    if !except.contains(token) { return true }
                case let .specific(categories, except):
                    if let category = item.category, categories.contains(category), !except.contains(token) { return true }
                default:
                    break
                }
            }
        }
        if let token = item.webDomain {
            if shield.webDomains?.contains(token) == true { return true }
            if let policy = shield.webDomainCategories {
                switch policy {
                case let .all(except):
                    if !except.contains(token) { return true }
                case let .specific(categories, except):
                    if let category = item.category, categories.contains(category), !except.contains(token) { return true }
                default:
                    break
                }
            }
        }
        return false
    }
}
