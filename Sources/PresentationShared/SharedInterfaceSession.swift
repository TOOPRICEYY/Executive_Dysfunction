import Combine
import CryptoKit
import Foundation
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
typealias SharedInterfaceNativeModel = MacAppModel
#else
import FamilyControls
import UIKit
typealias SharedInterfaceNativeModel = AppModel
#endif

/// Thin native adapter. Screens never write a cloud document, grant an unlock,
/// or toggle enforcement directly. Existing model methods remain authoritative.
@MainActor
final class SharedInterfaceSession: ObservableObject {
    let model: SharedInterfaceNativeModel
    /// Files the host offers through the system share sheet (iPhone diagnostics export).
    @Published var sharing: [URL]?
    private var generation = 0
    private let challenges = SharedInterfaceChallengeStore()
    /// Set by a challenge action that has its own result to report.
    private var challengeResultMessage: String?
    #if os(iOS)
    @Published var pickingApplications = false
    @Published var selection = FamilyActivitySelection()
    private var picker: CheckedContinuation<[String: Any], Error>?
    private var pickerGroup: UUID?
    private var selections: [UUID: (token: String, selection: FamilyActivitySelection)] = [:]
    #endif

    init(model: SharedInterfaceNativeModel) { self.model = model }
    private static let accentNames = ["themeDefault": "themeDefault", "yellow": "signalYellow", "green": "phosphorGreen", "blue": "electricBlue", "orange": "warningOrange", "magenta": "hotMagenta", "violet": "terminalViolet"]
    private var appearance: [String: String] {
        let defaults = UserDefaults.standard
        let stored = defaults.string(forKey: "executiveDysfunction.highlightColor") ?? "themeDefault"
        return ["theme": defaults.string(forKey: "executiveDysfunction.interfaceTheme") ?? "light",
                "accent": Self.accentNames.first(where: { $0.value == stored })?.key ?? "themeDefault"]
    }
    private func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try JSONSerialization.jsonObject(with: encoder.encode(value)) as! [String: Any]
    }
    private static let timestampFormatter = ISO8601DateFormatter()
    private func iso(_ date: Date) -> String { Self.timestampFormatter.string(from: date) }

    /// Shown on a commitment trusted time still holds after its wall-clock end.
    static let heldPastEndSentence = "Still held: this device's clock is ahead of the time Holdfast can prove (after a restart, before network time confirmed it), so this ends later than the time shown, never earlier."

    static func readable(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    /// Names the date the edit window opens, and says plainly when that falls
    /// after the Retreat has already finished on its own — otherwise the
    /// request looks like it is progressing when it can never come due.
    private func waitingMessage(
        retreatID: UUID,
        unlocksAt: Date,
        nextConfirmationAt: Date?
    ) -> String {
        if let nextConfirmationAt {
            return "Before editing or ending this Retreat, complete the next checkpoint. It opens \(Self.readable(nextConfirmationAt))."
        }
        if let retreat = model.retreats.first(where: { $0.id == retreatID }), unlocksAt >= retreat.plannedEnd {
            return "This Retreat ends on its own at \(Self.readable(retreat.plannedEnd)), before you can edit or end it early."
        }
        return "You can edit or end this Retreat at \(Self.readable(unlocksAt))."
    }
    private func revision() throws -> String {
        // Include native-only policy fields, not merely the view model. Sorting
        // collections makes Set encoding stable without rewriting native data.
        func canonical(_ value: Any) -> Any {
            if let dictionary = value as? [String: Any] { return dictionary.mapValues(canonical) }
            if let array = value as? [Any] {
                return array.map(canonical).sorted {
                    let a = try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys])
                    let b = try? JSONSerialization.data(withJSONObject: $1, options: [.fragmentsAllowed, .sortedKeys])
                    return (a ?? Data()).lexicographicallyPrecedes(b ?? Data())
                }
            }
            return value
        }
        let document = CloudPreferencesDocument(activityGroups: model.activityGroups, baseline: model.baseline, retreats: model.retreats)
        var fingerprint = try object(document)
        #if os(macOS)
        fingerprint["nativeAppDefault"] = try object(model.appliedAppDefault)
        #else
        fingerprint["nativeAppDefault"] = try object(model.lockdownConfiguration)
        #endif
        let data = try JSONSerialization.data(withJSONObject: canonical(fingerprint), options: .sortedKeys)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + ":\(generation)"
    }
    private func owned(_ id: UUID) -> CloudBlockingGroup? {
        model.baseline.blockingGroups.first { $0.id == id }?.owningTargets(from: model.activityGroups, containerPolicy: model.baseline.modificationPolicy)
    }
    private func isUnlocked(_ id: UUID) -> Bool {
        #if os(macOS)
        if model.ruleEditPolicy(id)?.severity == "none" { return true }
        if case .unlocked = model.ruleEditPhase(id) { return true }
        return false
        #else
        return !model.isRuleEditingLocked(id)
        #endif
    }
    private func pause(_ id: UUID) -> Date? {
        #if os(macOS)
        // Include local pauses and the filter's own report.
        return model.temporaryAllowanceExpirations[id] ?? model.temporaryPause(for: id)?.expiresAt
        #else
        return model.activeTimeAllowance(for: id)?.expiresAt
        #endif
    }
    /// When a granted pause still inside its wait opens. The UI shows this;
    /// it never decides enforcement from it.
    private func accessOpens(_ id: UUID) -> Date? {
        #if os(macOS)
        return model.pendingTemporaryPause(for: id)?.opensAt
        #else
        return model.pendingTimeAllowance(for: id)?.opensAt
        #endif
    }
    private func livePause(_ id: UUID) -> RuleTimeAllowance? {
        #if os(macOS)
        return model.liveTemporaryPause(for: id)
        #else
        return model.liveTimeAllowance(for: id)
        #endif
    }
    /// What the person is committing to, said before they type the passage,
    /// and a refusal up front when a request could not be granted anyway.
    private func accessDetail(_ id: UUID, _ duration: TemporaryAccessDuration, expiresBy: Date? = nil) throws -> String? {
        let wait = model.temporaryAccessWaitMinutes(for: id)
        let existing = livePause(id)
        let now = Date()
        if case let .refused(endsAt) = TimeAllowancePolicy.timing(existing: existing, duration: duration, waitMinutes: wait, now: now) {
            throw SharedInterfaceError("Access is already scheduled. Request more after it ends at \(endsAt.formatted(date: .omitted, time: .shortened)).")
        }
        let typing = expiresBy.map { "Type the passage before the request expires at \(Self.readable($0)). A policy change invalidates it." }
            ?? "Type the passage within 30 minutes. A policy change invalidates it."
        guard wait > 0 else { return typing }
        if let existing, existing.isActive(at: now) {
            return "These \(duration.title) extend access already scheduled to end at \(existing.expiresAt.formatted(date: .omitted, time: .shortened)). \(typing)"
        }
        return "Access opens \(TemporaryAccessWait.describe(minutes: wait).lowercased()) after you finish the passage, then lasts \(duration.title). Blocking continues until then, and you can cancel before it opens. \(typing)"
    }
    /// The minutes a temporary-access request for this group is accepted
    /// with right now: the same model check `requestTemporaryAccess` makes
    /// (remaining session budget, lockdown), less any the timing rule would
    /// refuse. With nothing left, why — so the screen can say so up front.
    private func acceptedDurations(_ id: UUID, now: Date) -> (minutes: [Int], reason: String?) {
        #if os(macOS)
        let base = model.allowsTemporaryPause(for: id) ? model.availablePauseDurations(for: id, at: now) : []
        #else
        let base = model.lockdownExpirations[id] == nil ? model.availableTemporaryAccessDurations(for: id, now: now) : []
        #endif
        return SharedInterfaceTemporaryOffer.accepted(base: base, existing: livePause(id),
            waitMinutes: model.temporaryAccessWaitMinutes(for: id), lockdownUntil: model.lockdownExpirations[id], now: now)
    }
    private static let policyKinds = ["none": "none", "passageOnly": "passage", "delayed": "delay", "repeatedConfirmations": "checkpoints"]
    /// The models report sync as a sentence; the shared contract needs a state as well.
    static func syncState(_ status: String) -> String {
        let text = status.lowercased()
        if text.contains("fail") || text.contains("rejected") { return "unavailable" }
        if text == "not synced" || text.contains("pending") || text.contains("awaiting") || text.contains("proposed") { return "pending" }
        return "current"
    }
    /// Host-evaluated "what is this doing now". The renderer never derives this from a schedule.
    /// Works out, before any row is written, which group is actually holding
    /// each group's sites. A row cannot answer this alone: the answer depends
    /// on what every other group is doing at this instant.
    private func coverageHolders(
        liveRules: [CloudRulePreference],
        baselineIDs: Set<UUID>,
        usageShields: Set<UUID>,
        now: Date
    ) -> [UUID: GroupCoverage.Holder] {
        var subjects: [GroupCoverage.Subject] = []
        var seen = Set<UUID>()
        for rule in liveRules where seen.insert(rule.id).inserted {
            let state = GroupNowStatus.evaluate(
                isEnabled: rule.isEnabled, windows: rule.windows, now: now,
                allowanceUntil: pause(rule.id), lockdownUntil: model.lockdownExpirations[rule.id],
                accessOpensAt: accessOpens(rule.id), usageShieldActive: usageShields.contains(rule.id)
            )
            subjects.append(GroupCoverage.Subject(
                id: rule.id,
                name: rule.name,
                isRetreatCopy: !baselineIDs.contains(rule.id),
                isBlockingNow: state.isBlocking,
                isAllowListFortress: rule.enforcementMode == "fortressAllowList",
                targets: GroupCoverage.targets(of: rule)
            ))
        }
        // A disabled group never blocks, so it is only ever a subject — but it
        // is exactly the row most likely to claim "Off" while its sites are
        // held by a Retreat copy of itself.
        for group in model.baseline.blockingGroups where !seen.contains(group.id) {
            let owned = group.owningTargets(
                from: model.activityGroups,
                containerPolicy: model.baseline.modificationPolicy
            )
            subjects.append(GroupCoverage.Subject(
                id: group.id,
                name: group.name,
                isRetreatCopy: false,
                isBlockingNow: false,
                isAllowListFortress: false,
                targets: GroupCoverage.targets(of: owned.targets)
            ))
        }
        return GroupCoverage.holders(for: subjects)
    }

    #if os(macOS)
    private typealias OverlapToken = String
    #else
    private typealias OverlapToken = AnyHashable
    #endif

    /// The targets this device enforces for one group, as `AccessOverlap`
    /// compares them. iPhone: the compiled rule's Screen Time tokens and the
    /// domains it actually shields; Mac: domains and app bundle identifiers.
    private func overlapTargets(
        id: UUID,
        rule: CloudRulePreference?,
        group: CloudBlockingGroup?
    ) -> (domains: [String], items: Set<AccessOverlap.Item<OverlapToken>>) {
        #if os(macOS)
        let domains = rule?.domains.map(\.domain) ?? group?.targets?.domains.map(\.domain) ?? []
        let apps = rule?.macApplicationIdentifiers ?? group?.targets?.macApplicationIdentifiers ?? []
        return (domains, Set(apps.map { AccessOverlap.Item(kind: .app, token: $0.lowercased()) }))
        #else
        let compiled = model.rules.first { $0.id == id }
            ?? model.activeTimedLockdowns.lazy.flatMap(\.rules).first { $0.id == id }
        let selection = compiled?.selection ?? group.map(model.selectionForBlockingGroup) ?? FamilyActivitySelection()
        let domains: [String]
        if let compiled {
            domains = Array(compiled.enforcedDomains)
        } else if let rule {
            domains = rule.domains.filter { rule.websiteCategories.contains($0.category) }.map(\.domain)
        } else if let targets = group?.targets {
            domains = targets.domains.filter { targets.websiteCategories.contains($0.category) }.map(\.domain)
        } else {
            domains = []
        }
        var items = Set<AccessOverlap.Item<OverlapToken>>()
        for token in selection.applicationTokens { items.insert(.init(kind: .app, token: AnyHashable(token))) }
        for token in selection.categoryTokens { items.insert(.init(kind: .category, token: AnyHashable(token))) }
        for token in selection.webDomainTokens { items.insert(.init(kind: .website, token: AnyHashable(token))) }
        return (domains, items)
        #endif
    }

    /// Every group in force here, with whether it is blocking this instant.
    /// Built once per snapshot; each group's access line is then answered
    /// against it, so access on one group can say what another still holds.
    private func accessOverlapGroups(
        liveRules: [CloudRulePreference],
        baselineIDs: Set<UUID>,
        usageShields: Set<UUID>,
        blockingConfirmed: Bool,
        now: Date
    ) -> [AccessOverlap.Group<OverlapToken>] {
        var seen = Set<UUID>()
        return liveRules.filter { seen.insert($0.id).inserted }.map { rule in
            let state = GroupNowStatus.evaluate(
                isEnabled: rule.isEnabled, windows: rule.windows, now: now,
                allowanceUntil: pause(rule.id), lockdownUntil: model.lockdownExpirations[rule.id],
                accessOpensAt: accessOpens(rule.id), usageShieldActive: usageShields.contains(rule.id)
            )
            #if os(iOS)
            let monitored = usageShields.contains(rule.id) || !model.monitorBudgetUnmonitored.contains(rule.id)
            #else
            let monitored = true
            #endif
            let targets = overlapTargets(id: rule.id, rule: rule, group: nil)
            return AccessOverlap.Group(
                id: rule.id,
                name: baselineIDs.contains(rule.id) ? rule.name : "\(rule.name) (Retreat)",
                isBlockingNow: state.isBlocking,
                isEnforcedHere: blockingConfirmed && monitored && model.deviceRules.enforces(rule.id),
                isAllowList: rule.enforcementMode == "fortressAllowList",
                domains: targets.domains,
                items: targets.items
            )
        }
    }

    /// The contract's `alsoBlockedBy`, or nil when nothing overlaps.
    private func alsoBlockedBy(
        id: UUID,
        rule: CloudRulePreference?,
        group: CloudBlockingGroup?,
        isAllowList: Bool,
        among groups: [AccessOverlap.Group<OverlapToken>]
    ) -> [[String: Any]]? {
        let targets = overlapTargets(id: id, rule: rule, group: group)
        let subject = AccessOverlap.Group(id: id, name: "", isBlockingNow: false, isEnforcedHere: true,
            isAllowList: isAllowList, domains: targets.domains, items: targets.items)
        let findings = AccessOverlap.findings(for: subject, among: groups).prefix(8)
        guard !findings.isEmpty else { return nil }
        return findings.map {
            ["groupID": $0.groupID.uuidString, "groupName": $0.groupName, "items": $0.items,
             "websites": $0.websites, "apps": $0.apps, "categories": $0.categories, "examples": $0.examples]
        }
    }

    private func nowObject(
        _ state: GroupNowState,
        now: Date,
        coveredBy holder: GroupCoverage.Holder? = nil
    ) -> [String: Any] {
        let name: String
        switch state {
        case .lockdown: name = "lockdown"
        case .paused: name = "paused"
        case .blocking: name = "blocking"
        case .upcoming: name = "upcoming"
        case .waiting: name = "waiting"
        case .idle: name = "idle"
        case .off: name = "off"
        }
        var value: [String: Any] = [
            "state": name,
            "headline": GroupNowStatus.headline(state, now: now, coveredBy: holder)
        ]
        if let at = state.changesAt { value["changesAt"] = iso(at) }
        if let holder {
            value["coveredBy"] = ["name": holder.name, "isComplete": holder.isComplete]
        }
        return value
    }
    private func unlockObject(_ phase: UnlockPhase) -> [String: Any] {
        switch phase {
        case let .waiting(unlocksAt, _): return ["phase": "waiting", "at": iso(unlocksAt)]
        case let .confirmationDue(_, deadline, _, _): return ["phase": "confirmationDue", "at": iso(deadline)]
        case let .unlocked(editWindowEndsAt): return ["phase": "unlocked", "at": iso(editWindowEndsAt)]
        case .cancelled: return ["phase": "cancelled"]
        default: return ["phase": "idle"]
        }
    }
    /// Blocked intervals for the next seven local days, including retreats,
    /// lockdowns and daylight saving transitions.
    private func scheduleDays(now: Date) -> [[String: Any]] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let rules = model.dashboardCalendarRules
        return (0..<7).compactMap { offset -> [String: Any]? in
            guard let start = calendar.date(byAdding: .day, value: offset, to: today),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            var seen = Set<UUID>()
            let lanes: [[String: Any]] = rules.compactMap { entry in
                guard seen.insert(entry.rule.id).inserted else { return nil }
                return ["id": entry.rule.id.uuidString,
                        "intervals": ScheduleLanes.intervals(for: entry, from: start, to: end, calendar: calendar)
                            .map { ["start": iso($0.start), "end": iso($0.end)] }]
            }
            return ["start": iso(start), "end": iso(end), "lanes": lanes]
        }
    }
    private var historyDefaults: UserDefaults {
        #if os(macOS)
        .standard
        #else
        SharedConfiguration.bypassHistoryDefaults
        #endif
    }
    func snapshot() throws -> [String: Any] {
        let now = Date()
        let trustedNow = CloudTrustedTime.now()
        #if os(macOS)
        let platform = "macos"
        let detail = FilterEnforcementSummary.description(for: model.enforcementHealth)
        let enabled = !model.enforcement.isBlockingDisabled
        let confirmed: Bool
        // Catching up: the filter is healthy on the previous revision and has
        // seconds left (`FilterEnforcementSummary.catchUpGrace`) to report the
        // one just published; after that it reads as behind.
        switch model.enforcementHealth { case .enforcing, .idle, .catchingUp: confirmed = enabled; default: confirmed = false }
        // Hostname blocking is in force while only IP retry protection is
        // incomplete, so groups are blocking even though the filter needs a look.
        let blockingConfirmed: Bool
        if case .limited = model.enforcementHealth { blockingConfirmed = enabled } else { blockingConfirmed = confirmed }
        let controller = model.enforcement
        // A publish that keeps failing is a problem to show, but it does not
        // enter the action gate's `filterUnhealthy`, so it unlocks nothing.
        // Nor do a filter left off, an app older than the filter, an
        // unfinished update or a site macOS still sends to the block page.
        let deliveryProblem = controller.isBlockingDisabled ? nil
            : controller.blockingOffNotice ?? model.olderAppProblem ?? controller.filterHandoffNotice
                ?? model.policyPublishProblem ?? model.unreachableSitesNotice
        let publishProblem = deliveryProblem ?? model.givenBackNotice ?? model.helperProblem
        let warning = controller.activationSafetyRequiresRestart || controller.recoveryWarning != nil || controller.deliveryError != nil
            || deliveryProblem != nil
        let headline: String
        if controller.activationSafetyRequiresRestart { headline = "Safety locked" }
        else if controller.recoveryWarning != nil { headline = "Needs attention" }
        else if controller.deliveryError != nil { headline = "Delivery error" }
        else if !controller.isBlockingDisabled, controller.blockingOffNotice != nil { headline = "Web blocking is off" }
        else if deliveryProblem != nil { headline = "Needs attention" }
        else if controller.isBlockingDisabled, controller.temporaryDisableEndsAt != nil { headline = "Web filter paused" }
        else if controller.isBlockingDisabled { headline = "Web filter off" }
        else if controller.status == .active, case .catchingUp = model.enforcementHealth { headline = "Applying new rules…" }
        else if controller.status == .active { headline = FilterEnforcementSummary.isHealthy(model.enforcementHealth) ? "Web filter on" : "Needs attention" }
        else { headline = controller.status.description }
        var enforcement: [String: Any] = ["state": !enabled ? "disabled" : warning ? "error" : confirmed ? "active" : "unknown",
            "title": model.enforcement.status.description, "detail": detail, "headline": headline]
        // Recovery lives in the shared screens: a locked or failed filter says
        // why and offers the one step that clears it. Every action listed comes
        // from DesktopEnforcementActionGate, which the handler checks again.
        if controller.activationSafetyRequiresRestart {
            enforcement["problem"] = controller.isResettingEnforcement
                ? "Resetting enforcement safely. Blocking stays off until the reset has verified this Mac's connection."
                : "The web filter is safety locked after a failed start, so it cannot be turned on yet. Reset enforcement, or restart this Mac, then turn it on again."
        } else if controller.isBlockingDisabled, let failure = controller.deliveryError {
            enforcement["problem"] = failure
        } else if let off = controller.isBlockingDisabled ? nil : controller.blockingOffNotice ?? model.olderAppProblem {
            enforcement["problem"] = off
        } else if let recovery = controller.recoveryWarning {
            enforcement["problem"] = recovery
        } else if let publishProblem {
            enforcement["problem"] = publishProblem
        }
        // A time-boxed pause says when blocking returns, in plain words.
        if controller.isBlockingDisabled, !controller.isRemoving, let returns = controller.temporaryDisableEndsAt {
            let minutes = max(0, Int((returns.timeIntervalSince(now) / 60).rounded(.up)))
            let source = controller.disableIntent?.source ?? ""
            let why = source == MacEnforcementController.passageDisableTrigger
                ? "Paused with the passage because \(model.commitmentHold(at: now).summary) holds this Mac."
                : "Paused by a safety option (\(source)) outside the passage; it is recorded in bypass history."
            enforcement["detail"] = "Web blocking is off until \(returns.formatted(date: .omitted, time: .shortened))"
                + (minutes > 0 ? " (in \(minutes) minute\(minutes == 1 ? "" : "s"))." : ", any moment now.")
                + " \(why) It turns back on by itself while Holdfast is open, or as soon as Holdfast next opens."
                + (controller.activationSafetyRequiresRestart ? " The safety lock also holds it off until you reset enforcement or restart this Mac." : "")
        }
        let gateState = model.enforcementActionState
        let hold = model.commitmentHold()
        let removalTerms = DesktopRemovalGate.terms(for: hold)
        let pendingRemoval = controller.pendingRemovalRequest
        let offered: [[String: Any]] = DesktopEnforcementActionGate.offeredActions(in: gateState).map { action in
            switch action {
            case .resetEnforcement:
                return ["id": action.rawValue, "label": "Reset enforcement without restart",
                    "detail": "Keeps blocking off, removes and verifies the filter preference, and tests connectivity before clearing the safety lock.",
                    "running": controller.isResettingEnforcement]
            case .retryDisable:
                return ["id": action.rawValue, "label": "Retry turning the filter off"]
            case .openSystemSettings:
                return ["id": action.rawValue, "label": "Open System Settings", "placement": "controls",
                    "detail": "Approve the Holdfast web filter under Login Items & Extensions › Network Extensions."]
            case .cancelEnable:
                return DesktopEnforcementActionGate.cancelEnable(in: gateState) == .requiresPassage
                    ? ["id": action.rawValue, "label": "Cancel enable…", "placement": "controls", "danger": true,
                       "detail": "The web filter has been on before on this Mac, so turning it off needs a typed passage."]
                    : ["id": action.rawValue, "label": "Cancel enable", "placement": "controls"]
            case .removeNetworkExtension:
                return ["id": action.rawValue, "label": "Remove Network Extension…", "placement": gateState.isLocked ? "problem" : "controls", "danger": true,
                    "detail": gateState.isLocked
                        ? "The filter is not working properly, so it can be removed now even though \(hold.summary) holds this Mac. Needs an 80-word passage; recorded in bypass history."
                        : "Turns the web filter off and uninstalls it. Needs an 80-word passage, new for each request."]
            case .requestRemoval:
                let days = Int(removalTerms.delaySeconds / 86_400), hours = Int(removalTerms.confirmationWindowSeconds / 3_600)
                return ["id": action.rawValue, "label": "Request Network Extension removal…", "placement": "controls", "danger": true,
                    "detail": "Because \(hold.summary) holds this Mac, removal waits \(days) day\(days == 1 ? "" : "s"). Filtering continues during the wait; then you have \(hours) hour\(hours == 1 ? "" : "s") to type a \(removalTerms.passageWordCount)-word passage. You can cancel at any time."]
            case .cancelRemovalRequest:
                return ["id": action.rawValue, "label": "Cancel removal request", "placement": "controls",
                    "detail": "Filtering continues either way."]
            case .completeRemoval:
                let closes = pendingRemoval.map { $0.requestedAt.addingTimeInterval($0.delaySeconds + $0.confirmationWindowSeconds) }
                return ["id": action.rawValue, "label": "Remove Network Extension…", "placement": "controls", "danger": true,
                    "detail": "The removal wait is over. Type its passage" + (closes.map { " before \(Self.readable($0))" } ?? "") + " to turn the filter off and uninstall it."]
            }
        }
        if !controller.isRemoving, let request = pendingRemoval {
            let opens = request.requestedAt.addingTimeInterval(request.delaySeconds)
            switch controller.removalState {
            case .waiting:
                enforcement["detail"] = "\(enforcement["detail"] as? String ?? "") Removal requested: it can be completed from about \(Self.readable(opens)). Filtering continues until then."
            case .ready:
                enforcement["detail"] = "\(enforcement["detail"] as? String ?? "") Removal is ready: type its passage to finish, or cancel the request."
            default: break
            }
        }
        if !offered.isEmpty { enforcement["actions"] = offered }
        if controller.isRemoving {
            enforcement["detail"] = controller.status == .rebootRequired
                ? "Restart this Mac to finish removing the Network Extension."
                : "Removing the Network Extension…"
        }
        if !model.heldWeakenings.isEmpty {
            enforcement["held"] = model.heldWeakenings.map { ["name": $0.name, "appliesAt": iso($0.appliesAt)] }
        }
        let sync = model.syncStatus
        #else
        let platform = "ios"
        let enabled = model.isAuthorized
        let blockingConfirmed = enabled
        let enforcement: [String: Any] = ["state": enabled ? "active" : "disabled", "title": "Screen Time: \(model.authorizationDescription)",
            "headline": enabled ? "Screen Time on" : "Connect Screen Time",
            "detail": enabled
                ? "Status reflects the native rules and Screen Time authorization. System monitor timing can be approximate; foreground reconciliation uses the exact time."
                : "Allow Screen Time access so Holdfast can block on this device. Your groups and schedules stay saved."]
        let sync = model.cloudSyncStatus
        #endif
        var summaryGroups: [DashboardNowSummary.Group] = []
        // Groups in force only through a running Retreat or a lockdown: shown, never edited here.
        #if os(macOS)
        let liveRules = model.dashboardActiveRules
        let usageShields = Set<UUID>()
        #else
        let liveRules = model.dashboardBlockingRules
        let usageShields = Set(model.rules.compactMap { rule -> UUID? in
            guard rule.isEnabled, rule.usageLimitEnabled, EnforcementEngine.usageShieldIsConfigured(ruleID: rule.id) else { return nil }
            return rule.id
        })
        #endif
        let baselineIDs = Set(model.baseline.blockingGroups.map(\.id))
        let coverage = coverageHolders(liveRules: liveRules, baselineIDs: baselineIDs, usageShields: usageShields, now: now)
        let overlapGroups = accessOverlapGroups(liveRules: liveRules, baselineIDs: baselineIDs, usageShields: usageShields,
                                                blockingConfirmed: blockingConfirmed, now: now)
        let peekPenalties = model.peekPenalties()
        let localVerdicts = localPassVerdicts(now: now, penalties: peekPenalties)
        let groups: [[String: Any]] = try model.baseline.blockingGroups.map { original in
            let group = original.owningTargets(from: model.activityGroups, containerPolicy: model.baseline.modificationPolicy)
            var value = try object(SharedInterfaceGroup(group))
            // Optional resetDays must be explicit null in the shared contract.
            var temp = value["temporaryPolicy"] as! [String: Any]
            if temp["resetDays"] == nil { temp["resetDays"] = NSNull() }
            let offer = acceptedDurations(group.id, now: now)
            temp["durations"] = offer.minutes
            if let reason = offer.reason { temp["unavailableReason"] = reason }
            value["temporaryPolicy"] = temp
            #if os(macOS)
            let passageWords = model.pausePassageWordCount(for: group.id, at: now)
            #else
            let passageWords = model.timeAllowancePassageWordCount(for: group.id)
            #endif
            if passageWords >= 20 { value["temporaryPassageWords"] = min(38_400, passageWords) }
            let onDevice = model.deviceRules.enforces(group.id)
            // A group left off this device is not enforced here at all, whatever
            // its schedule says.
            let state = onDevice ? groupState(group, now: now, usageShieldActive: usageShields.contains(group.id)) : .off
            let hasWebTargets = !(group.targets?.domains.isEmpty ?? true) || !(group.targets?.websiteCategories.isEmpty ?? true)
            #if os(macOS)
            let hasDeviceTargets = hasWebTargets || !(group.targets?.macApplicationIdentifiers.isEmpty ?? true)
            #else
            let localSelection = model.selectionForBlockingGroup(group)
            let hasDeviceTargets = hasWebTargets || !localSelection.applicationTokens.isEmpty || !localSelection.categoryTokens.isEmpty || !localSelection.webDomainTokens.isEmpty
            #endif
            let status: String
            switch state {
            case .off: status = "disabled"
            case .paused: status = "suspended"
            case .lockdown: status = blockingConfirmed && hasDeviceTargets ? "lockdown" : "unsupported"
            case .blocking, .waiting: status = blockingConfirmed && hasDeviceTargets ? "blocking" : "unsupported"
            default: status = "allowed"
            }
            #if os(iOS)
            // A time block Screen Time gave no monitor is never shielded.
            let overBudget = onDevice && !usageShields.contains(group.id) && model.monitorBudgetUnmonitored.contains(group.id)
            #else
            let overBudget = false
            #endif
            value["status"] = overBudget && status != "disabled" ? "unsupported" : status
            let holder = coverage[group.id]
            let sentence = GroupNowStatus.headline(state, now: now, coveredBy: holder)
            if status != "unsupported" { value["detail"] = sentence }
            else if !hasDeviceTargets { value["detail"] = "No apps or websites are selected for this device. Other devices keep their own targets." }
            else {
                #if os(macOS)
                // An unhealthy filter may still be blocking; only "off" means nothing is blocked.
                value["detail"] = enabled
                    ? "The web filter has not confirmed this schedule, so blocking is not confirmed on this Mac."
                    : "The web filter is off, so nothing is being blocked on this Mac."
                #else
                value["detail"] = "Screen Time access is off, so nothing is being blocked."
                #endif
            }
            #if os(iOS)
            if overBudget && status != "disabled" {
                value["detail"] = MonitorBudget.notEnforcedDetail(maximum: RuleScheduler.maximumConcurrentActivities)
            }
            #endif
            // A lockdown on this group that trusted time still holds after its
            // wall-clock end (the clock is ahead and not yet confirmed).
            if let until = model.lockdownExpirations[group.id], until <= now, until > CloudTrustedTime.now() {
                value["detail"] = "\(value["detail"] as? String ?? "") \(Self.heldPastEndSentence)"
            }
            value["canEdit"] = isUnlocked(group.id)
            value["now"] = nowObject(state, now: now, coveredBy: holder)
            value["onDevice"] = onDevice
            if !onDevice {
                value["status"] = "unsupported"
                value["detail"] = "Not on this \(Self.deviceName). Add it under Settings › Groups on this \(Self.deviceName) to enforce it here."
                value["now"] = ["state": "off", "headline": "Not on this \(Self.deviceName)"]
            }
            if let until = model.lockdownExpirations[group.id], until > now { value["lockdownUntil"] = iso(until) }
            if group.modificationPolicy.severity != "none" {
                #if os(macOS)
                value["unlock"] = unlockObject(model.ruleEditPhase(group.id))
                #else
                value["unlock"] = unlockObject(model.ruleUnlockPhase(for: group.id))
                #endif
            }
            if let until = pause(group.id) { value["suspendedUntil"] = iso(until) }
            if let opens = accessOpens(group.id) { value["accessOpensAt"] = iso(opens) }
            // Hall passes and peeks: the host's verdicts, and an honest status
            // while one pauses this group on this device.
            if let verdict = localVerdicts[group.id] {
                value["hallPassEligible"] = verdictObject(verdict.hallPass)
                value["peekEligible"] = verdictObject(verdict.peek)
                if let at = verdict.peekAvailableAt { value["peekAvailableAt"] = iso(at) }
                var bonus = verdictObject(verdict.bonus)
                bonus["minutes"] = verdict.peekMinutes
                bonus["cost"] = Peek.bonusCost(minutes: verdict.peekMinutes)
                value["bonusPeek"] = bonus
            }
            if onDevice, case .paused = state, let local = localPassUntil(group.id, now: now) {
                let label = "\(local.bonus ? "Bonus peek" : local.kind.title) until \(Self.shortTime(local.until))"
                value[local.kind == .hallPass ? "hallPassUntil" : "peekUntil"] = iso(local.until)
                value["detail"] = "\(label). Paused on this \(Self.deviceName) only; your other devices keep blocking."
                value["now"] = ["state": "paused", "headline": label, "changesAt": iso(local.until)] as [String: Any]
            }
            // Used, but the filter has not confirmed it: no end time and no
            // claim that anything is open.
            if onDevice, isOpening(group.id) {
                for key in ["suspendedUntil", "hallPassUntil", "peekUntil"] { value.removeValue(forKey: key) }
                value["detail"] = "Opening on this \(Self.deviceName). It isn't open until the web filter confirms it."
                value["now"] = ["state": "waiting", "headline": "Opening…"] as [String: Any]
            }
            // What access on this group would leave blocked by others. Shown,
            // never used to decide or change the grant.
            if let overlap = alsoBlockedBy(id: group.id, rule: liveRules.first { $0.id == group.id }, group: group,
                                           isAllowList: group.enforcementMode == "fortressAllowList", among: overlapGroups) {
                value["alsoBlockedBy"] = overlap
            }
            // The headline counts only what this device confirms enforcing; a
            // group with no targets here, or left off this device, is not.
            summaryGroups.append(.init(name: group.name, state: state, isEnforced: value["status"] as? String != "unsupported"))
            #if os(iOS)
            let s = model.selectionForBlockingGroup(group)
            value["applicationSummary"] = "\(s.applicationTokens.count) apps · \(s.categoryTokens.count) categories · \(s.webDomainTokens.count) Screen Time websites"
            #endif
            return value
        }
        var seenLive = Set<UUID>()
        let retreatGroups: [[String: Any]] = liveRules.filter { !baselineIDs.contains($0.id) && seenLive.insert($0.id).inserted }.map { rule in
            let state = GroupNowStatus.evaluate(isEnabled: rule.isEnabled, windows: rule.windows, now: now,
                allowanceUntil: pause(rule.id), lockdownUntil: model.lockdownExpirations[rule.id],
                accessOpensAt: accessOpens(rule.id), usageShieldActive: usageShields.contains(rule.id))
            summaryGroups.append(.init(name: rule.name, state: state, isEnforced: blockingConfirmed))
            var value: [String: Any] = ["id": rule.id.uuidString, "name": rule.name,
                    "now": nowObject(state, now: now, coveredBy: coverage[rule.id]),
                    "enforced": blockingConfirmed,
                    "lock": Self.policyKinds[rule.lockdown.severity] ?? "inherited",
                    "delayDays": min(365, max(0, rule.lockdown.unlockDelayDays)),
                    "targets": HoldfastPresentation.targets(rule: rule)]
            if let until = pause(rule.id) { value["suspendedUntil"] = iso(until) }
            if let opens = accessOpens(rule.id) { value["accessOpensAt"] = iso(opens) }
            if let overlap = alsoBlockedBy(id: rule.id, rule: rule, group: nil,
                                           isAllowList: rule.enforcementMode == "fortressAllowList", among: overlapGroups) {
                value["alsoBlockedBy"] = overlap
            }
            #if os(iOS)
            // A block screen may name this copy; the answer needs its compiled
            // policy. `answerAccessRequest` re-checks it against `model.rules`.
            let p = rule.lockdown
            let offer = acceptedDurations(rule.id, now: now)
            var temporary: [String: Any] = ["allowed": p.allowsTimeExtensions,
                "words": min(300, max(20, p.effectiveTemporaryAccessPassageWordCount)),
                "maximumMinutes": min(1440, max(1, p.effectiveMaximumTemporaryAccessMinutes)),
                "resetDays": p.temporaryAllowanceResetDays.map { min(365, max(1, $0)) } ?? NSNull(),
                "waitMinutes": min(1440, max(0, p.effectiveTemporaryAccessWaitMinutes)),
                "durations": offer.minutes]
            if let reason = offer.reason { temporary["unavailableReason"] = reason }
            value["temporaryPolicy"] = temporary
            let passageWords = model.timeAllowancePassageWordCount(for: rule.id)
            if passageWords >= 20 { value["temporaryPassageWords"] = min(38_400, passageWords) }
            #endif
            return value
        }
        let summary = DashboardNowSummary(groups: summaryGroups)
        let presets: [[String: Any]] = HoldfastPresets.blockingPresets.map {
            ["id": $0.id, "name": $0.name, "summary": $0.summary, "lock": Self.policyKinds[$0.severity] ?? "inherited"]
        }
        let retreats: [[String: Any]] = model.retreats.map { r in
            var value: [String: Any] = ["id": r.id.uuidString, "name": r.name, "startsAt": iso(r.plannedStart), "endsAt": iso(r.plannedEnd),
             "state": r.state == .endedEarly ? "cancelled" : r.state.rawValue,
             "version": r.currentVersionNumber, "groupNames": r.currentVersion?.blockingGroups.map(\.name) ?? [],
             "changePolicyLabel": r.modificationPolicy.severity, "canRequestEnd": r.state == .active]
            let editable = Self.isEditable(r, now: trustedNow)
            value["canEdit"] = editable
            if r.state == .active, r.plannedEnd <= now, r.plannedEnd > CloudTrustedTime.now() {
                value["detail"] = Self.heldPastEndSentence
            }
            if r.state == .active, let policy = model.retreatChangePolicy(for: r.id), policy.requiresAuthorization {
                value["unlock"] = unlockObject(model.retreatUnlockPhase(for: r.id))
            }
            if editable {
                let policy = Self.retreatPolicy(r)
                value["goal"] = r.goal
                value["changePolicy"] = ["kind": Self.policyKinds[policy.severity] ?? "inherited",
                    "words": min(300, max(20, policy.passageWordCount)), "delayDays": min(365, max(0, policy.unlockDelayDays))]
                value["groupIDs"] = r.currentVersion?.blockingGroups.map(\.id.uuidString) ?? []
                value["groupChoices"] = retreatChoices(r).map { ["id": $0.id.uuidString, "name": $0.name] }
            }
            return value
        }
        let events = SharedInterfaceHistory.snapshotRows(BypassHistoryStore.read(defaults: historyDefaults).document.events, iso: iso)
        var capabilities = ["editGroups", "temporaryAccess", "pickApplications", "retreats", "lockdown", "diagnostics", "enforcementControl",
            "appearance", "presets", "lockdownForm", "diagnosticsReport", "retreatForm", "groupDetails", "cancelUnlock", "retreatChanges",
            "recreateRetreat", "diagnosticsExport", "syncNow", "deviceRules", "hallPass", "peek", "bonusPeek"]
        #if os(macOS)
        capabilities += ["lockdownPolicy", "debugTrace", "otherTargets"]
        #else
        capabilities += ["protection", "accessRequests", "classifyWebsites", "dailyLimit"]
        #endif
        var result: [String: Any] = ["schema": 1, "revision": try revision(), "platform": platform,
            "capabilities": capabilities,
            "appearance": appearance,
            "enforcementEnabled": enabled, "enforcement": enforcement,
            "sync": ["state": Self.syncState(sync), "detail": sync], "groups": groups, "retreats": retreats, "bypasses": events, "lockdown": NSNull(),
            "summary": ["headline": summary.headline, "next": summary.nextLine(now: now) ?? NSNull()] as [String: Any],
            "retreatGroups": retreatGroups, "schedule": ["days": scheduleDays(now: now)], "presets": presets]
        if let message = model.errorMessage, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result["errorMessage"] = message
        }
        result["hallPass"] = hallPassObject(now: now)
        result["peek"] = peekObject(now: now, verdicts: localVerdicts, penalties: peekPenalties)
        let selection = model.deviceRules
        result["deviceRules"] = [
            "deviceName": Self.deviceName,
            "addsNewGroups": selection.addsNewGroups,
            "setupPending": !selection.setupComplete && !model.baseline.blockingGroups.isEmpty,
            "groups": model.baseline.blockingGroups.map { group -> [String: Any] in
                ["id": group.id.uuidString, "name": group.name, "onDevice": selection.enforces(group.id),
                 "canRemove": model.canRemoveGroupFromDevice(group.id)]
            }
        ] as [String: Any]
        #if os(macOS)
        result["lockdownOptions"] = ["hours": DesktopLockdownSessionGate.offeredDurations.map { Int($0.seconds / 3_600) },
                                     "locks": ["passage", "delay", "checkpoints"]]
        result["debugTrace"] = ["recording": DesktopDiagnosticTrace.isEnabled]
        #else
        let lock = model.lockdownConfiguration
        result["protection"] = [
            "antiUninstall": ["on": model.antiUninstallEnabled],
            // Clamped like a group's policy, so one stored value outside the
            // contract cannot blank the screens; saveAppLock keeps it on an echo.
            "appLock": ["enabled": lock.isEnabled, "unlockDelayDays": SharedInterfaceGroup.clamp(lock.unlockDelayDays, LockdownConfiguration.delayRange),
                        "repeatConfirmations": lock.repeatConfirmations,
                        "passageWordCount": SharedInterfaceGroup.clamp(lock.passageWordCount, LockdownConfiguration.passageWordRange),
                        "confirmationWindowHours": SharedInterfaceGroup.clamp(lock.confirmationWindowHours, LockdownConfiguration.confirmationWindowRange),
                        "editWindowHours": SharedInterfaceGroup.clamp(lock.editWindowHours, LockdownConfiguration.editWindowRange),
                        "unlock": lock.isEnabled ? unlockObject(model.currentUnlockPhase(now: trustedNow)) : ["phase": "unlocked"] as [String: Any]] as [String: Any],
            "pendingSync": !model.pendingCloudRuleIDs.isEmpty]
        if let request = pendingAccessRequest(now: now) {
            var value: [String: Any] = ["id": request.id.uuidString, "groupIDs": request.eligibleRuleIDs.map(\.uuidString)]
            if let duration = request.duration { value["minutes"] = duration.rawValue }
            result["accessRequest"] = value
        }
        #endif
        if let end = model.lockdownExpirations.values.max() {
            #if os(macOS)
            let sessions: [[String: Any]] = model.activeLockdownSessions.map { session in
                ["id": session.id.uuidString, "endsAt": iso(session.endsAt),
                 "groupNames": model.rules.filter { session.ruleIDs.contains($0.id) }.map(\.name)]
            }
            #else
            let sessions: [[String: Any]] = model.activeTimedLockdowns.map { session in
                ["id": session.id.uuidString, "endsAt": iso(session.endsAt), "groupNames": session.rules.map(\.name)]
            }
            #endif
            result["lockdown"] = ["endsAt": iso(end), "groupNames": model.rules.filter { model.lockdownExpirations[$0.id] != nil }.map(\.name),
                "detail": model.lockdownSyncStatus, "sessions": sessions]
        }
        return result
    }
    private func issue(title: String, passage: String, detail: String? = nil, strict: Bool = false, expiresBy: Date? = nil,
                       action: @escaping @MainActor (String) async throws -> Void) throws -> [String: Any] {
        let issued = challenges.issue(passage: passage, revision: try revision(), strict: strict, expiresBy: expiresBy, action: action)
        var challenge: [String: Any] = ["id": issued.id, "title": title, "passage": passage, "expiresAt": iso(issued.expiry),
            "detail": detail ?? "Type the passage. You have 30 minutes; a change to these settings in the meantime invalidates it."]
        if strict { challenge["strict"] = true }
        return ["challenge": challenge]
    }
    /// A draft, a retreat that has not started, or a running one. A running
    /// retreat is held by its change policy: the models refuse any edit that
    /// would release something it enforces until that policy is satisfied.
    private static func isEditable(_ retreat: CloudRetreat, now: Date) -> Bool {
        ((retreat.state == .draft || retreat.state == .scheduled) && !retreat.isActive(at: now))
            || (retreat.state == .active && retreat.isActive(at: now))
    }
    #if os(iOS)
    /// Show the block screen's request only if a named group still allows extra time.
    private func pendingAccessRequest(now: Date) -> PendingTemporaryAccessRequest? {
        guard let request = ShieldTemporaryAccessCoordinator.loadPendingRequest(now: now) else { return nil }
        let allowed = Set(model.rules.lazy.filter { $0.isEnabled && $0.lockdownPolicy.allowsTimeExtensions }.map(\.id))
        return allowed.isDisjoint(with: request.eligibleRuleIDs) ? nil : request
    }
    #endif
    private static func retreatPolicy(_ retreat: CloudRetreat) -> CloudRuleLockdownPreference {
        retreat.currentVersion?.modificationPolicy ?? retreat.modificationPolicy
    }
    /// Offer the retreat's saved copies first so editing preserves their versions,
    /// followed by any groups the retreat does not hold yet.
    private func retreatChoices(_ retreat: CloudRetreat?) -> [CloudBlockingGroup] {
        guard let retreat else { return model.baseline.blockingGroups }
        let historical = retreat.currentVersion?.blockingGroups ?? []
        return historical + model.baseline.blockingGroups.filter { baseline in
            !historical.contains { CloudRetreatGroupVersioning.represents($0, baselineGroup: baseline) }
        }
    }
    /// ISO-8601 with a zone, with or without fractional seconds. Nothing looser.
    static func strictDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
    private func saveRetreat(_ input: Any?) throws -> [String: Any] {
        guard let r = input as? [String: Any], let rawName = r["name"] as? String, let goal = r["goal"] as? String,
              let sentStart = Self.strictDate(r["startsAt"]), let sentEnd = Self.strictDate(r["endsAt"]),
              let texts = r["groupIDs"] as? [String], let startNow = r["startNow"] as? Bool,
              let policy = r["changePolicy"] as? [String: Any], let kind = policy["kind"] as? String,
              let words = policy["words"] as? Int, let delayDays = policy["delayDays"] as? Int else {
            throw SharedInterfaceError("Invalid retreat.")
        }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120 else { throw SharedInterfaceError("Enter a retreat name of at most 120 characters.") }
        guard goal.count <= 2_000 else { throw SharedInterfaceError("Keep the purpose under 2,000 characters.") }
        guard sentEnd > sentStart else { throw SharedInterfaceError("The retreat has to end after it starts.") }
        let now = CloudTrustedTime.now()
        var existing: CloudRetreat?
        if let value = r["id"] {
            guard let text = value as? String, let id = UUID(uuidString: text),
                  let retreat = model.retreats.first(where: { $0.id == id }) else { throw SharedInterfaceError("This retreat no longer exists.") }
            guard Self.isEditable(retreat, now: now) else {
                throw SharedInterfaceError("This retreat has already started or finished, so it cannot be changed here.")
            }
            existing = retreat
        }
        let start = SharedInterfaceInstant.keepingStored(sentStart, stored: existing?.plannedStart)
        let end = SharedInterfaceInstant.keepingStored(sentEnd, stored: existing?.plannedEnd)
        if startNow {
            guard existing == nil || existing?.state == .draft else {
                throw SharedInterfaceError(existing?.state == .active ? "This retreat is already running." : "This retreat is already scheduled.")
            }
            guard end > now else { throw SharedInterfaceError("That retreat would already be over. Choose a later end.") }
        }
        let choices = retreatChoices(existing)
        let ids = texts.compactMap(UUID.init(uuidString:))
        guard !ids.isEmpty, ids.count == texts.count, Set(ids).count == ids.count else {
            throw SharedInterfaceError("Choose at least one Blocking Group.")
        }
        let groups = try ids.map { id in
            guard let group = choices.first(where: { $0.id == id }) else {
                throw SharedInterfaceError("A chosen Blocking Group no longer exists. Reopen the retreat and choose again.")
            }
            return group
        }
        let previous = existing.map(Self.retreatPolicy)
        var lock: CloudRuleLockdownPreference
        if kind == "inherited" {
            // Only an existing app-default policy may stay inherited.
            guard let previous, previous.severity == "appDefault" else { throw SharedInterfaceError("Invalid change policy.") }
            lock = previous
        } else {
            let severities = ["none": "none", "passage": "passageOnly", "delay": "delayed", "checkpoints": "repeatedConfirmations"]
            guard let severity = severities[kind], (20...300).contains(words), (0...365).contains(delayDays) else {
                throw SharedInterfaceError("Invalid change policy.")
            }
            lock = previous ?? CloudRuleLockdownPreference(severity: severity)
            lock.severity = severity
            lock.passageWordCount = words
            lock.unlockDelayDays = kind == "delay" || kind == "checkpoints" ? delayDays : 0
        }
        #if os(macOS)
        model.saveRetreat(id: existing?.id, name: name, goal: goal, plannedStart: start, plannedEnd: end,
            sourceBlockingGroups: groups, modificationPolicy: lock, startImmediately: startNow)
        try ensure(model.errorMessage == nil)
        #else
        try ensure(model.saveRetreat(id: existing?.id, name: name, goal: goal, plannedStart: start, plannedEnd: end,
            sourceBlockingGroups: groups, modificationPolicy: lock, startImmediately: startNow))
        #endif
        let message = startNow
            ? (start > now ? "Retreat scheduled." : "Retreat started.")
            : (existing?.state == .scheduled || existing?.state == .active ? "Retreat changes saved." : "Retreat draft saved.")
        generation += 1; challenges.removeAll()
        return ["snapshot": try snapshot(), "message": message]
    }
    /// A typed passage must leave an unlock in progress or open; never report
    /// success for one that started nothing.
    private func ensureStarted(_ phase: UnlockPhase) throws {
        // A missed checkpoint or a refused start cannot be retried with the
        // same passage: the unlock has to be requested again.
        if phase.isIdleOrCancelled {
            throw SharedInterfaceError((model.errorMessage.map { "\($0) " } ?? "The unlock could not be started. ") + "Request a new passage.", endsChallenge: true)
        }
    }
    #if os(macOS)
    /// The disable passage is bound to the filter policy it was issued for; a
    /// refusal (expired, policy changed) cannot be fixed by submitting again.
    private func ensureDisabled(_ validation: DesktopBlockingDisableGate.Validation) throws {
        guard validation == .authorized else {
            throw SharedInterfaceError((model.errorMessage.map { "\($0) " } ?? "The web filter's policy changed since this passage was shown. ") + "Request a new passage.", endsChallenge: true)
        }
    }
    #endif
    private func handleExit(_ result: LockdownExitResult) throws {
        switch result {
        case .ended: break
        case .recorded: challengeResultMessage = LockdownExitResult.pendingMessage
        case .failed: throw SharedInterfaceError(model.errorMessage ?? "The lockdown could not be ended.")
        }
    }

    private func ensure(_ success: Bool) throws {
        if !success {
            let message = model.errorMessage
            model.errorMessage = nil
            throw SharedInterfaceError(message ?? "The native policy did not authorize this change.")
        }
    }
    func handle(_ data: Data) async throws -> Data {
        guard let c = try JSONSerialization.jsonObject(with: data) as? [String: Any], let type = c["type"] as? String else { throw SharedInterfaceError("Invalid command.") }
        let reply = try await perform(type, c)
        return try SharedInterfaceHistory.encodeReply(reply)
    }
    private func perform(_ type: String, _ c: [String: Any]) async throws -> [String: Any] {
        if type == "snapshot" { return ["snapshot": try snapshot()] }
        if type == "dismissError" {
            model.errorMessage = nil
            return ["snapshot": try snapshot()]
        }
        if type == "setAppearance" {
            guard let key = c["key"] as? String, let value = c["value"] as? String else { throw SharedInterfaceError("Invalid appearance setting.") }
            if key == "theme", ["light", "dark"].contains(value) {
                UserDefaults.standard.set(value, forKey: "executiveDysfunction.interfaceTheme")
            } else if key == "accent", let native = Self.accentNames[value] {
                UserDefaults.standard.set(native, forKey: "executiveDysfunction.highlightColor")
            } else { throw SharedInterfaceError("Choose a supported theme or highlight color.") }
            #if os(iOS)
            IOSDynamicAppIcon.synchronize(theme: UserDefaults.standard.string(forKey: "executiveDysfunction.interfaceTheme") ?? "light",
                highlight: UserDefaults.standard.string(forKey: "executiveDysfunction.highlightColor") ?? "themeDefault")
            #endif
            return ["message": "Appearance saved."]
        }
        if type == "submitChallenge" {
            guard let id = c["challengeID"] as? String, let typed = c["typed"] as? String else { throw SharedInterfaceError("Invalid passage.") }
            challengeResultMessage = nil
            model.errorMessage = nil
            // Kept open when the action fails for a reason that can be fixed;
            // see SharedInterfaceChallengeStore.
            try await challenges.submit(id: id, typed: typed, revision: try revision())
            generation += 1
            let message = challengeResultMessage ?? "Passage accepted. The status below shows what changed."
            challengeResultMessage = nil
            return ["snapshot": try snapshot(), "message": message]
        }
        if type == "diagnostics" {
            let report = model.makeDiagnosticReport(redaction: c["names"] as? Bool == true ? .full : .standard)
            if c["copy"] as? Bool == true {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(report.renderedText(), forType: .string)
                #else
                UIPasteboard.general.string = report.renderedText()
                #endif
                return ["message": "Copied the readable report."]
            }
            #if os(macOS)
            let events = TamperJournal.shared.events()
            #else
            let events = TamperJournalCloudMirror.read()
            #endif
            let journal: [[String: Any]] = events.suffix(50).reversed().map {
                ["at": iso($0.at), "title": $0.title, "detail": $0.detail.isEmpty ? $0.origin : "\($0.origin) · \($0.detail)"]
            }
            return ["diagnostics": ["text": report.renderedText(), "journal": journal, "findings": report.warnings.sorted { $0.severity < $1.severity }.map { warning in
                var finding: [String: Any] = ["severity": warning.severity.rawValue, "message": warning.message]
                if let hint = warning.hint { finding["hint"] = hint }
                return finding
            }] as [String: Any]]
        }
        if type == "exportDiagnostics" {
            let report = model.makeDiagnosticReport(redaction: c["names"] as? Bool == true ? .full : .standard)
            #if os(macOS)
            // The system's own folder chooser decides where the files go.
            let panel = NSOpenPanel()
            panel.canChooseFiles = false; panel.canChooseDirectories = true
            panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
            panel.prompt = "Export"
            panel.message = "Choose where to write \(report.suggestedFileName).txt and .json"
            guard await panel.begin() == .OK, let directory = panel.url else { return ["message": "Export cancelled."] }
            let written = try model.writeDiagnosticReport(report, to: directory)
            return ["message": "Wrote \(written.count) files to \(directory.lastPathComponent)."]
            #else
            sharing = try model.writeDiagnosticReport(report)
            return ["message": "Choose where to send the report."]
            #endif
        }
        if type == "syncNow" {
            #if os(macOS)
            model.refresh()
            #else
            model.syncICloudPreferences(); model.synchronize()
            #endif
            return ["snapshot": try snapshot(), "message": "Sync requested."]
        }
        #if os(macOS)
        if type == "setDebugTrace" {
            guard let enabled = c["enabled"] as? Bool else { throw SharedInterfaceError("Invalid setting.") }
            DesktopDiagnosticTrace.setEnabled(enabled)
            return ["snapshot": try snapshot(), "message": enabled ? "Trace recording. New activity is being recorded." : "Trace paused. Existing events are kept."]
        }
        if type == "exportDebugTrace" {
            DesktopDiagnosticTrace.record(component: "diagnostics", event: "trace_export_requested")
            let panel = NSSavePanel()
            panel.title = "Export Holdfast Debug Trace"
            panel.nameFieldStringValue = "Holdfast-debug-trace-\(Int(Date().timeIntervalSince1970)).jsonl"
            panel.allowedContentTypes = [UTType(filenameExtension: "jsonl", conformingTo: .plainText) ?? .plainText]
            guard await panel.begin() == .OK, let url = panel.url else { return ["message": "Export cancelled."] }
            let data = try DesktopDiagnosticTrace.exportedData()
            try data.write(to: url, options: [.atomic])
            return ["message": "Exported \(data.count) bytes to \(url.lastPathComponent)."]
        }
        if type == "clearDebugTrace" {
            try DesktopDiagnosticTrace.clear()
            return ["message": "Trace cleared."]
        }
        #else
        if type == "classifyWebsites" {
            // On-device classification; nothing is saved until the group is.
            guard let texts = c["domains"] as? [String], texts.count <= 1000 else { throw SharedInterfaceError("Invalid websites.") }
            let domains = Array(Set(texts.compactMap(BlockingTargetInput.domain(from:)))).sorted()
            guard !domains.isEmpty else { throw SharedInterfaceError("Add websites before classifying them.") }
            let results = await DomainClassifier.classify(domains)
            return ["classified": results.map { ["domain": $0.domain, "category": $0.category.rawValue, "source": $0.source.rawValue] },
                    "message": "Classified \(results.count) website\(results.count == 1 ? "" : "s"). Review the categories, then save."]
        }
        if type == "dismissAccessRequest" {
            guard let text = c["requestID"] as? String, let id = UUID(uuidString: text) else { throw SharedInterfaceError("Invalid request.") }
            model.clearPendingTemporaryAccessRequest(id: id)
            return ["snapshot": try snapshot()]
        }
        #endif
        #if os(iOS)
        if type == "discardGroupSelection" {
            guard let text = c["groupID"] as? String, let id = UUID(uuidString: text) else { throw SharedInterfaceError("Invalid group.") }
            selections[id] = nil
            return [:]
        }
        #endif
        if type == "pickApplications" {
            guard let text = c["groupID"] as? String, let id = UUID(uuidString: text) else { throw SharedInterfaceError("Invalid group.") }
            #if os(macOS)
            let picker = NSOpenPanel(); picker.canChooseDirectories = false; picker.canChooseFiles = true
            picker.allowsMultipleSelection = true; picker.allowedContentTypes = [.applicationBundle]
            guard await picker.begin() == .OK else { return ["message": "Selection cancelled."] }
            let identifiers = try picker.urls.map { url -> String in
                guard let id = Bundle(url: url)?.bundleIdentifier else { throw SharedInterfaceError("That application has no bundle identifier.") }; return id
            }
            return ["applications": Array(Set(identifiers)).sorted()]
            #else
            guard picker == nil else { throw SharedInterfaceError("The application picker is already open.") }
            pickerGroup = id
            selection = selections[id]?.selection ?? owned(id).map(model.selectionForBlockingGroup) ?? FamilyActivitySelection()
            return try await withCheckedThrowingContinuation { continuation in picker = continuation; pickingApplications = true }
            #endif
        }
        guard c["revision"] as? String == (try revision()) else { throw SharedInterfaceError("Settings changed. Close this dialog and reopen it before saving.") }
        model.errorMessage = nil
        if let reply = try performDeviceRules(type, c) { return reply }
        if let reply = try performLocalPass(type, c) { return reply }
        if type == "saveRetreat" { return try saveRetreat(c["retreat"]) }
        if type == "startLockdown" {
            let texts = c["groupIDs"] as? [String] ?? [], hours = c["hours"] as? Int ?? 0
            let ids = Set(texts.compactMap(UUID.init(uuidString:)))
            guard !ids.isEmpty, ids.count == texts.count, (1...720).contains(hours) else {
                throw SharedInterfaceError("Choose at least one group and one of the offered durations.")
            }
            #if os(iOS)
            guard hours <= 168, c["lock"] == nil else { throw SharedInterfaceError("Choose a duration between one hour and seven days.") }
            #endif
            #if os(macOS)
            // Without a lock, the defaults the Mac lockdown window starts with:
            // one typed passage to leave early. With one, the window's options.
            var severity = "passageOnly", words = 80, delay = 0
            if let lock = c["lock"] as? [String: Any] {
                let severities = ["passage": "passageOnly", "delay": "delayed", "checkpoints": "repeatedConfirmations"]
                guard let kind = lock["kind"] as? String, let chosen = severities[kind], let w = lock["words"] as? Int, (20...300).contains(w),
                      let d = lock["delayDays"] as? Int, (0...30).contains(d) else {
                    throw SharedInterfaceError("Choose a lock mode, a passage of 20 to 300 words and a delay of up to 30 days.")
                }
                severity = chosen; words = w; delay = kind == "passage" ? 0 : d
            }
            guard DesktopLockdownSessionGate.offeredDurations.contains(where: { Int($0.seconds) == hours * 3_600 }) else {
                throw SharedInterfaceError("Choose one of the offered durations.")
            }
            let before = Set(model.activeLockdownSessions.map(\.id))
            model.startLockdownSession(ruleIDs: ids, duration: Double(hours) * 3_600,
                lockdown: DesktopLockdownPolicy(severity: severity, unlockDelayDays: delay, passageWordCount: words,
                    confirmationWindowHours: 24, editWindowHours: 1, allowsTimeExtensions: false, maximumTimeExtensionHours: 0))
            try ensure(model.errorMessage == nil)
            guard Set(model.activeLockdownSessions.map(\.id)) != before else {
                throw SharedInterfaceError("The lockdown did not start. Check that the selected groups still exist and have websites or apps this Mac can filter.")
            }
            #else
            try ensure(model.startTimedLockdown(ruleIDs: ids, hours: hours))
            #endif
            generation += 1; challenges.removeAll()
            return ["snapshot": try snapshot(), "message": "Lockdown started."]
        }
        if type == "endLockdown" {
            guard let text = c["sessionID"] as? String, let id = UUID(uuidString: text) else { throw SharedInterfaceError("Invalid lockdown.") }
            #if os(macOS)
            guard let session = model.activeLockdownSessions.first(where: { $0.id == id }) else { throw SharedInterfaceError("That lockdown is no longer running.") }
            return try issue(title: "End lockdown early", passage: session.earlyExitPassage) { [weak self] typed in
                guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                try handleExit(model.submitLockdownExit(id: id, passage: typed))
            }
            #else
            guard let session = model.activeTimedLockdowns.first(where: { $0.id == id }) else { throw SharedInterfaceError("That lockdown is no longer running.") }
            return try issue(title: "End lockdown early", passage: session.earlyExitPassage) { [weak self] typed in
                guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                try handleExit(model.submitTimedLockdownExit(session, passage: typed))
            }
            #endif
        }
        if type == "enforcementAction" {
            #if os(macOS)
            // Re-check the exact condition under which the snapshot offered
            // this id; a stale or crafted request is refused.
            guard let id = c["id"] as? String, let action = DesktopEnforcementActionGate.Action(rawValue: id) else {
                throw SharedInterfaceError("Unknown recovery step.")
            }
            guard DesktopEnforcementActionGate.offers(action, in: model.enforcementActionState) else {
                throw SharedInterfaceError("That step is not available in the web filter's current state. Refresh to see its state.")
            }
            switch action {
            case .resetEnforcement: model.resetDesktopEnforcementWithoutRestart()
            case .retryDisable: model.retryDesktopDisable()
            case .openSystemSettings: model.openNetworkExtensionSettings()
            case .cancelEnable:
                switch model.cancelDesktopEnable() {
                case .cancelled: break
                case .unavailable: throw SharedInterfaceError("The web filter is no longer starting. Refresh to see its state.")
                case let .needsPassage(challenge):
                    // Same passage, bypass-history event and journal entry as
                    // "Disable web blocking".
                    let text = DesktopBlockingDisableGate.explanation(for: challenge.mode, hold: model.commitmentHold(), at: Date())
                    return try issue(title: text.title, passage: challenge.requiredPassage, detail: text.detail) { [weak self] typed in
                        guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                        try ensureDisabled(model.disableDesktopBlocking(challenge: challenge, passage: typed))
                    }
                }
            case .removeNetworkExtension:
                let challenge = model.makeNetworkExtensionRemovalChallenge()
                return try issue(title: "Remove Network Extension", passage: challenge.requiredPassage,
                    detail: DesktopNetworkExtensionRemovalGate.explanation) { [weak self] typed in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    switch model.removeDesktopNetworkExtension(challenge: challenge, passage: typed) {
                    case .authorized: break
                    case .notAllowed: throw SharedInterfaceError("Something is locked and the filter is working, so removal now waits. Refresh to request it.", endsChallenge: true)
                    case .expired: throw SharedInterfaceError("This passage expired. Ask for a new one.", endsChallenge: true)
                    case .passageMismatch: throw SharedInterfaceError("That does not match the passage.")
                    }
                }
            case .requestRemoval:
                guard model.beginDesktopEnforcementRemoval() else { throw SharedInterfaceError("Removal could not be requested in the filter's current state.") }
                generation += 1; challenges.removeAll()
                let opens = model.enforcement.pendingRemovalRequest.map { Self.readable($0.requestedAt.addingTimeInterval($0.delaySeconds)) } ?? "later"
                return ["snapshot": try snapshot(), "message": "Removal requested. Filtering continues; you can finish removing the Network Extension from about \(opens). You can cancel before then."]
            case .cancelRemovalRequest:
                model.cancelDesktopEnforcementRemoval()
                generation += 1; challenges.removeAll()
                return ["snapshot": try snapshot(), "message": "Removal request cancelled. Filtering continues."]
            case .completeRemoval:
                guard case let .ready(_, passage) = model.enforcement.removalState else {
                    throw SharedInterfaceError("The removal wait is not over. Refresh to see its state.")
                }
                return try issue(title: "Remove Network Extension", passage: passage,
                    detail: DesktopNetworkExtensionRemovalGate.explanation) { [weak self] typed in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    guard model.completeDesktopEnforcementRemoval(passage: typed) else {
                        throw SharedInterfaceError("That does not match the passage, or the removal window has closed.")
                    }
                }
            }
            generation += 1; challenges.removeAll()
            return ["snapshot": try snapshot()]
            #else
            throw SharedInterfaceError("Unknown recovery step.")
            #endif
        }
        if type == "setEnforcement" {
            #if os(macOS)
            if c["enabled"] as? Bool == true {
                model.installDesktopEnforcement(); try ensure(model.errorMessage == nil)
                // A refused install only sets the controller's own error. Without
                // this the button would appear to do nothing.
                if model.enforcement.isBlockingDisabled, model.enforcement.activationSafetyRequiresRestart {
                    throw SharedInterfaceError("The web filter is safety locked after a failed start, so it was not turned on. Choose “Reset enforcement without restart” in the status banner above, or restart this Mac, then try again.")
                }
                if model.enforcement.isBlockingDisabled, let reason = model.enforcement.deliveryError {
                    throw SharedInterfaceError(reason)
                }
            }
            else {
                let challenge = model.makeDesktopBlockingDisableChallenge()
                // Says before the passage whether this is an off switch or a
                // pause that ends on its own, and when.
                let text = DesktopBlockingDisableGate.explanation(for: challenge.mode, hold: model.commitmentHold(), at: Date())
                return try issue(title: text.title, passage: challenge.requiredPassage, detail: text.detail) { [weak self] typed in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    try ensureDisabled(model.disableDesktopBlocking(challenge: challenge, passage: typed))
                }
            }
            #else
            // Disabling Screen Time is a distinct native recovery workflow;
            // it must not be conflated with the Mac's web-only switch.
            if c["enabled"] as? Bool == true {
                await model.requestAuthorization()
                if !model.isAuthorized {
                    // Say what happened in plain words here; the raw system error stays in diagnostics.
                    model.errorMessage = nil
                    throw SharedInterfaceError("Screen Time access was not granted, so nothing is being blocked yet. You can try again at any time.")
                }
            }
            else {
                // Holdfast never switches Screen Time off itself; iOS owns that.
                return ["message": "Screen Time access stays on while Holdfast is blocking. To stop it, remove Holdfast under Settings › Screen Time on this iPhone, or use Reset Screen Time restrictions in Settings › Protection › Recovery here."]
            }
            #endif
        } else if type == "installPreset" {
            guard let id = c["presetID"] as? String, let preset = HoldfastPresets.blockingPresets.first(where: { $0.id == id }) else { throw SharedInterfaceError("Unknown preset.") }
            #if os(macOS)
            model.installPreset(preset); try ensure(model.errorMessage == nil)
            #else
            try ensure(model.installPreset(preset))
            #endif
        } else if type == "requestRetreatEnd" || type == "requestRetreatUnlock" {
            let finish = type == "requestRetreatEnd"
            guard let text = c["retreatID"] as? String, let id = UUID(uuidString: text), let policy = model.retreatChangePolicy(for: id) else { throw SharedInterfaceError("Retreat no longer exists.") }
            guard model.retreats.first(where: { $0.id == id })?.state == .active else { throw SharedInterfaceError("This retreat is not running.") }
            let phase = model.retreatUnlockPhase(for: id)
            if !policy.requiresAuthorization || { if case .unlocked = phase { return true }; return false }() {
                if finish { try ensure(model.finishRetreat(id)) }
                else {
                    generation += 1; challenges.removeAll()
                    return ["snapshot": try snapshot(), "message": policy.requiresAuthorization
                        ? "Changes to this retreat are unlocked. Save them before the window closes."
                        : "This retreat has no change policy; any change saves."]
                }
            }
            else {
                if case let .waiting(unlocksAt, nextConfirmationAt) = phase {
                    throw SharedInterfaceError(waitingMessage(
                        retreatID: id, unlocksAt: unlocksAt, nextConfirmationAt: nextConfirmationAt
                    ))
                }
                guard phase.acceptsRetreatPassage else {
                    throw SharedInterfaceError("Check the current Retreat status before editing or ending it.")
                }
                var title = finish ? "End retreat early" : "Unlock retreat changes"
                var detail: String?
                var expiresBy: Date?
                if case let .confirmationDue(_, deadline, checkpoint, total) = phase {
                    // The passage store uses wall time, but checkpoint
                    // deadlines are judged by trusted time.
                    expiresBy = Date().addingTimeInterval(deadline.timeIntervalSince(CloudTrustedTime.now()))
                    title = "Confirm checkpoint \(checkpoint) of \(total)"
                    detail = "Complete this checkpoint by \(Self.readable(deadline)). The passage expires after 30 minutes or when the checkpoint closes, whichever comes first."
                }
                return try issue(title: title, passage: CommitmentPassage.generate(wordCount: policy.passageWordCount), detail: detail, expiresBy: expiresBy) { [weak self] _ in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    let current = model.retreatUnlockPhase(for: id)
                    guard model.retreatChangePolicy(for: id) == policy,
                          current == phase || (phase.isIdleOrCancelled && current.isIdleOrCancelled) else {
                        throw SharedInterfaceError("The Retreat or its checkpoint changed. Request a new passage.", endsChallenge: true)
                    }
                    if case .confirmationDue = phase { model.confirmRetreatUnlock(id) }
                    else { model.startRetreatUnlock(id) }
                    if let error = model.errorMessage { throw SharedInterfaceError(error, endsChallenge: true) }
                    try ensureStarted(model.retreatUnlockPhase(for: id))
                    if finish, case .unlocked = model.retreatUnlockPhase(for: id), !model.finishRetreat(id) {
                        // The unlock is open now; ending needs no passage from here.
                        throw SharedInterfaceError((model.errorMessage.map { "\($0) " } ?? "")
                            + "Changes to this retreat are unlocked, but it did not end. Choose Request early end again.", endsChallenge: true)
                    }
                }
            }
        } else if type == "cancelRetreatUnlock" {
            // Only ever re-locks: abandoning an unlock or closing its window.
            guard let text = c["retreatID"] as? String, let id = UUID(uuidString: text) else { throw SharedInterfaceError("Retreat no longer exists.") }
            model.cancelRetreatUnlock(id)
        } else if type == "recreateRetreat" {
            guard let text = c["retreatID"] as? String, let id = UUID(uuidString: text),
                  let retreat = model.retreats.first(where: { $0.id == id }) else { throw SharedInterfaceError("Retreat no longer exists.") }
            guard retreat.state == .completed || retreat.state == .endedEarly else { throw SharedInterfaceError("Only a finished retreat can be recreated.") }
            #if os(macOS)
            try ensure(model.recreateRetreat(id))
            #else
            try ensure(model.recreateRetreat(retreat))
            #endif
            generation += 1; challenges.removeAll()
            return ["snapshot": try snapshot(), "message": "Recreated as a draft. Review it before starting."]
        } else if type == "saveGroup" {
            let input = try JSONSerialization.data(withJSONObject: c["group"] ?? [:])
            let dto = try JSONDecoder().decode(SharedInterfaceGroup.self, from: input)
            let group = try dto.merging(into: owned(dto.id))
            #if os(iOS)
            if let token = dto.selectionToken {
                guard let staged = selections[dto.id], staged.token == token else { throw SharedInterfaceError("The selection expired. Open the system picker again.") }
                try ensure(model.saveBlockingGroup(group, selection: staged.selection))
            } else { try ensure(model.saveBlockingGroup(group)) }
            selections[dto.id] = nil
            #else
            try ensure(model.saveBlockingGroup(group))
            #endif
        } else if type == "cancelTemporaryAccess" {
            guard let text = c["groupID"] as? String, let id = UUID(uuidString: text),
                  owned(id) != nil || model.rules.contains(where: { $0.id == id }) else {
                throw SharedInterfaceError("This group no longer exists.")
            }
            try ensure(model.cancelTemporaryPause(for: id))
        } else if let reply = try await performProtection(type, c) {
            return reply
        } else {
            guard let text = c["groupID"] as? String, let id = UUID(uuidString: text), let group = owned(id) else { throw SharedInterfaceError("This group no longer exists.") }
            switch type {
            case "deleteGroup":
                try ensure(model.deleteBlockingGroup(group))
            case "cancelGroupUnlock":
                // Only ever re-locks: abandoning an unlock or closing its window.
                #if os(macOS)
                model.cancelRuleEditUnlock(id)
                #else
                model.cancelRuleUnlock(id)
                #endif
            case "requestGroupUnlock":
                #if os(macOS)
                guard let policy = model.ruleEditPolicy(id) else { throw SharedInterfaceError("No saved change policy.") }
                if case .waiting = model.ruleEditPhase(id) { throw SharedInterfaceError("The unlock waiting period has not ended.") }
                guard let passage = model.ruleEditPassage(id) else { throw SharedInterfaceError("No saved change policy.") }
                return try issue(title: "Unlock group changes", passage: passage) { [weak self] typed in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    try ensure(model.submitRuleEditPassage(id, typed: typed, expectedPolicy: policy))
                }
                #else
                guard let rule = model.rules.first(where: { $0.id == id }) else { throw SharedInterfaceError("No saved rule.") }
                let expectedPolicy = model.ruleLockdownConfiguration(for: rule)
                if case .waiting = model.ruleUnlockPhase(for: id) { throw SharedInterfaceError("The unlock waiting period has not ended.") }
                return try issue(title: "Unlock group changes", passage: CommitmentPassage.generate(wordCount: model.ruleLockdownConfiguration(for: rule).passageWordCount)) { [weak self] _ in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    guard let current = model.rules.first(where: { $0.id == id }), model.ruleLockdownConfiguration(for: current) == expectedPolicy else { throw SharedInterfaceError("The change policy changed. Request a new passage.", endsChallenge: true) }
                    if case .confirmationDue = model.ruleUnlockPhase(for: id) { model.confirmRuleUnlock(id) }
                    else { model.startRuleUnlock(id) }
                    try ensureStarted(model.ruleUnlockPhase(for: id))
                }
                #endif
            case "requestTemporaryAccess":
                guard let minutes = c["minutes"] as? Int, let duration = TemporaryAccessDuration(rawValue: minutes),
                      let reason = c["reason"] as? String, ["conscious", "edulgence"].contains(reason),
                      let reflection = c["reflection"] as? String, let answer = ReflectionPrompt.normalized(reflection) else { throw SharedInterfaceError("Choose a duration and briefly describe what this time is for (at least four words).") }
                let intent: BypassEvent.Intent = reason == "conscious" ? .consciousIntervention : .eDulgance
                #if os(macOS)
                guard model.allowsTemporaryPause(for: id), model.availablePauseDurations(for: id).contains(duration) else { throw SharedInterfaceError("This group cannot grant that temporary allowance.") }
                let words = model.pausePassageWordCount(for: id, duration: duration)
                #else
                guard model.lockdownExpirations[id] == nil, model.availableTemporaryAccessDurations(for: id).contains(duration) else { throw SharedInterfaceError("This group cannot grant that temporary allowance.") }
                let words = model.timeAllowancePassageWordCount(for: id, duration: duration)
                #endif
                let detail = try accessDetail(id, duration)
                return try issue(title: "Temporary access", passage: CommitmentPassage.generate(wordCount: words), detail: detail) { [weak self] _ in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    #if os(macOS)
                    guard model.pausePassageWordCount(for: id, duration: duration) == words else { throw SharedInterfaceError("The required passage changed. Request a new passage.", endsChallenge: true) }
                    try ensure(model.grantTemporaryPause(for: id, duration: duration, verifiedWordCount: words, intent: intent, reflection: answer))
                    #else
                    guard model.timeAllowancePassageWordCount(for: id, duration: duration) == words else { throw SharedInterfaceError("The required passage changed. Request a new passage.", endsChallenge: true) }
                    try ensure(model.grantTimeAllowance(for: id, duration: duration, verifiedWordCount: words, intent: intent, reflection: answer))
                    #endif
                }
            default: throw SharedInterfaceError("Unsupported native command.")
            }
        }
        generation += 1; challenges.removeAll()
        return ["snapshot": try snapshot()]
    }
    #if os(macOS)
    static let deviceName = "Mac"
    #else
    static let deviceName = "iPhone"
    #endif

    // MARK: Hall passes and peeks

    /// "Thu 3:10 PM": the weekday matters for anything up to a week away.
    static func shortTime(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
    private func verdictObject(_ verdict: HallPassEligibility.Verdict) -> [String: Any] {
        var value: [String: Any] = ["ok": verdict.ok]
        if let reason = verdict.reason { value["reason"] = reason }
        return value
    }
    /// The group's state now, with temporary access and this device's hall
    /// pass or peek folded in as a pause (never over a lockdown).
    private func groupState(_ group: CloudBlockingGroup, now: Date, usageShieldActive: Bool = false) -> GroupNowState {
        var until = pause(group.id)
        if let local = localPassUntil(group.id, now: now) { until = max(until ?? local.until, local.until) }
        return GroupNowStatus.evaluate(isEnabled: group.isEnabled, windows: group.timeWindow.effectiveBlockingSlots(), now: now,
            allowanceUntil: until, lockdownUntil: model.lockdownExpirations[group.id], accessOpensAt: accessOpens(group.id),
            usageShieldActive: usageShieldActive)
    }
    /// The hall pass or peek pausing this group on this device now, if any:
    /// never a group held by a lockdown, left off this device, or whose
    /// enforced policy turned them off (the enforcers check the same).
    private func localPassUntil(_ id: UUID, now: Date) -> (kind: LocalPassKind, until: Date, bonus: Bool)? {
        guard model.deviceRules.enforces(id), (model.lockdownExpirations[id] ?? .distantPast) <= now,
              model.allowsLocalPasses(for: id) else { return nil }
        return model.runningLocalPasses.filter { $0.ruleIDs.contains(id) }
            .map { ($0.kind, $0.boundedEnd, $0.bonus) }.max { $0.1 < $1.1 }
    }
    /// True while a pass or temporary access on this group waits for the
    /// filter. Only the Mac has a filter to wait for.
    private func isOpening(_ id: UUID) -> Bool {
        #if os(macOS)
        return model.openingPauses[id] != nil || model.unconfirmedPasses.contains {
            $0.pass.ruleIDs.contains(id) && $0.pass.boundedEnd > Date() }
        #else
        return false
        #endif
    }
    private func isOpening(_ pass: LocalPass) -> Bool {
        #if os(macOS)
        return model.isOpening(pass.id)
        #else
        return false
        #endif
    }
    private func runningRetreatName(holding id: UUID) -> String? {
        model.retreats.first { retreat in
            retreat.state == .active && (retreat.currentVersion?.blockingGroups.contains {
                $0.id == id || $0.sourceBlockingGroupID == id } ?? false)
        }?.name
    }
    private var enforcementOn: Bool {
        #if os(macOS)
        return !model.enforcement.isBlockingDisabled
        #else
        return model.isAuthorized
        #endif
    }
    typealias LocalPassVerdicts = [UUID: (name: String, hallPass: HallPassEligibility.Verdict,
                                          peek: HallPassEligibility.Verdict, peekAvailableAt: Date?,
                                          bonus: HallPassEligibility.Verdict, peekMinutes: Int)]
    /// Each Blocking Group's hall-pass, peek and bonus-peek verdict. The
    /// snapshot shows these and the commands check against these, so they
    /// never disagree. A peek's verdict includes the group's own peek: one per
    /// group per interval, so peeking one group never uses another's. A bonus
    /// peek needs everything a peek does except that its own peek is used.
    private func localPassVerdicts(now: Date, penalties: [PeekPenalty]) -> LocalPassVerdicts {
        let trusted = CloudTrustedTime.now()
        let hallPass = model.runningLocalPass(.hallPass)
        let peeks = model.runningLocalPasses(.peek)
        let uses = model.localPassLedger(.peek).peekUses()
        let terms = model.peekSettings.effective(at: trusted)
        let minutes = Peek.effectiveMinutes(configured: terms.minutes,
                                            penaltyMinutes: penalties.reduce(0) { $0 + $1.minutes })
        let storageProblem = model.localPassStorageProblem
        var result: LocalPassVerdicts = [:]
        for group in model.baseline.blockingGroups {
            let hall = HallPassEligibility.evaluate(
                isOnDevice: model.deviceRules.enforces(group.id), isEnabled: group.isEnabled,
                lockdownUntil: model.lockdownExpirations[group.id], retreatName: runningRetreatName(holding: group.id),
                allowsHallPasses: model.allowsLocalPasses(for: group.id), deviceName: Self.deviceName, now: now)
            let availableAt = Peek.availableAt(for: group.id, uses: uses, intervalHours: terms.intervalHours, now: trusted)
            // Everything but the group's own interval.
            var otherwise = hall
            if hall.ok {
                let running = peeks.first { $0.ruleIDs.contains(group.id) }
                if hallPass?.ruleIDs.contains(group.id) == true {
                    otherwise = .init(ok: false, reason: "Already paused by the hall pass.")
                } else if let running {
                    otherwise = .init(ok: false, reason: isOpening(running) ? "Opening now." : "A \(running.bonus ? "bonus peek" : "peek") is running until \(Self.shortTime(running.boundedEnd)).")
                } else if !enforcementOn || !groupState(group, now: now).isBlocking {
                    otherwise = .init(ok: false, reason: "Not blocking right now.")
                } else if let storageProblem {
                    otherwise = .init(ok: false, reason: storageProblem)
                }
            }
            var peek = otherwise
            if otherwise.ok, let reason = Peek.unavailableReason(for: group.id, availableAt: availableAt, active: peeks,
                                                               now: trusted, format: Self.shortTime) {
                peek = .init(ok: false, reason: reason)
            }
            let bonus = Peek.bonusVerdict(otherwise: otherwise, regularAvailableAt: availableAt, minutes: minutes)
            result[group.id] = (group.name, hall, peek, model.deviceRules.enforces(group.id) ? availableAt : nil,
                                bonus, minutes)
        }
        return result
    }
    private func hallPassObject(now: Date) -> [String: Any] {
        let trusted = CloudTrustedTime.now()
        let settings = model.hallPassSettings
        let ledger = model.localPassLedger(.hallPass)
        let allowance = ledger.allowance(perWeek: settings.effectivePerWeek(at: trusted), now: trusted)
        let active = model.runningLocalPass(.hallPass)
        var value: [String: Any] = ["perWeek": allowance.perWeek, "left": allowance.left,
                                    "durations": HallPass.durations, "minimumReason": HallPass.minimumReasonCharacters]
        if let next = allowance.nextBackAt { value["nextBackAt"] = iso(next) }
        if let waiting = settings.waiting(at: trusted) {
            value["pendingPerWeek"] = ["value": waiting.value.perWeek, "effectiveAt": iso(waiting.effectiveAt)] as [String: Any]
        }
        if let reason = model.localPassStorageProblem
            ?? HallPassRequest.unavailableReason(allowance: allowance, active: active, now: now, format: Self.shortTime) {
            value["unavailableReason"] = reason
        }
        if let active {
            var entry: [String: Any] = ["groupIDs": active.ruleIDs.map(\.uuidString), "startedAt": iso(active.startedAt),
                                        "endsAt": iso(active.boundedEnd), "reason": active.reason]
            if isOpening(active) { entry["opening"] = true }
            value["active"] = entry
        }
        return value
    }
    /// This device's peeks: the settings, how many groups can peek now, when
    /// the next group's peek comes back, and every running peek (one group
    /// each).
    private func peekObject(now: Date, verdicts: LocalPassVerdicts, penalties: [PeekPenalty]) -> [String: Any] {
        let trusted = CloudTrustedTime.now()
        let settings = model.peekSettings
        let terms = settings.effective(at: trusted)
        let effective = Peek.effectiveMinutes(configured: terms.minutes,
                                              penaltyMinutes: penalties.reduce(0) { $0 + $1.minutes })
        var value: [String: Any] = ["minutes": terms.minutes, "intervalHours": terms.intervalHours,
                                    "effectiveMinutes": effective, "bonusPenaltyDays": terms.bonusPenaltyDays,
                                    "availableCount": verdicts.values.filter { $0.peek.ok }.count]
        if !penalties.isEmpty {
            value["penalties"] = penalties.map { ["minutes": $0.minutes, "expiresAt": iso($0.expiresAt)] as [String: Any] }
        }
        let comingBack = verdicts.values.filter { $0.hallPass.ok }.compactMap { $0.peekAvailableAt }
        if let next = comingBack.min() { value["nextAvailableAt"] = iso(next) }
        if let reason = model.localPassStorageProblem { value["unavailableReason"] = reason }
        if let waiting = settings.waiting(at: trusted) {
            if waiting.value.minutes != terms.minutes || waiting.value.intervalHours != terms.intervalHours {
                value["pending"] = ["minutes": waiting.value.minutes, "intervalHours": waiting.value.intervalHours,
                                    "effectiveAt": iso(waiting.effectiveAt)] as [String: Any]
            }
            if waiting.value.bonusPenaltyDays != terms.bonusPenaltyDays {
                value["pendingBonusPenaltyDays"] = ["value": waiting.value.bonusPenaltyDays,
                                                    "effectiveAt": iso(waiting.effectiveAt)] as [String: Any]
            }
        }
        let running = model.runningLocalPasses(.peek).flatMap { pass in
            pass.ruleIDs.map { (groupID: $0, pass: pass) }
        }.sorted { $0.pass.boundedEnd < $1.pass.boundedEnd }
        if !running.isEmpty {
            value["activePeeks"] = running.map {
                var entry: [String: Any] = ["groupID": $0.groupID.uuidString, "startedAt": iso($0.pass.startedAt),
                                            "endsAt": iso($0.pass.boundedEnd)]
                if $0.pass.bonus { entry["bonus"] = true }
                if isOpening($0.pass) { entry["opening"] = true }
                return entry
            }
        }
        return value
    }
    private func requestedGroupIDs(_ c: [String: Any]) throws -> [UUID] {
        guard let texts = c["groupIDs"] as? [String], texts.count <= HallPass.maximumGroups else {
            throw SharedInterfaceError("Choose at least one group.")
        }
        return try texts.map { text in
            guard let id = UUID(uuidString: text) else { throw SharedInterfaceError("A chosen group no longer exists.") }
            return id
        }
    }
    /// Hall-pass and peek commands; nil when `type` is not one of them. No
    /// passage and no wait: everything is validated here and in the model.
    private func performLocalPass(_ type: String, _ c: [String: Any]) throws -> [String: Any]? {
        let now = Date()
        let trusted = CloudTrustedTime.now()
        var message: String
        switch type {
        case "useHallPass":
            if let problem = model.localPassStorageProblem { throw SharedInterfaceError(problem) }
            guard let minutes = c["minutes"] as? Int, let reason = c["reason"] as? String else {
                throw SharedInterfaceError("Choose how long, and explain what you are doing and why.")
            }
            let verdicts = localPassVerdicts(now: now, penalties: model.peekPenalties())
            let ledger = model.localPassLedger(.hallPass)
            let pass: LocalPass
            do {
                pass = try HallPassRequest.validate(
                    groupIDs: try requestedGroupIDs(c), minutes: minutes, reason: reason,
                    allowance: ledger.allowance(perWeek: model.hallPassSettings.effectivePerWeek(at: trusted), now: trusted),
                    active: model.runningLocalPass(.hallPass),
                    candidates: verdicts.map { .init(id: $0.key, name: $0.value.name, verdict: $0.value.hallPass) },
                    startedAt: trusted, format: Self.shortTime)
            } catch let refusal as HallPassRequest.Refusal { throw SharedInterfaceError(refusal.message) }
            model.errorMessage = nil
            try ensure(model.startLocalPass(pass))
            let names = pass.ruleIDs.compactMap { verdicts[$0]?.name }
            message = isOpening(pass) ? "Hall pass used. Opening \(HallPass.joinedNames(names)) on this \(Self.deviceName)…" : "Hall pass on: \(HallPass.joinedNames(names)) stop blocking on this \(Self.deviceName) until \(Self.shortTime(pass.boundedEnd)). Your other devices keep blocking."
        case "endHallPass":
            message = model.endLocalPass(.hallPass) ? "Hall pass ended. Blocking is back on this \(Self.deviceName)." : "No hall pass is running."
        case "setHallPassesPerWeek":
            guard let value = c["value"] as? Int, HallPass.perWeekRange.contains(value) else {
                throw SharedInterfaceError("Choose 0 to 7 hall passes per week.")
            }
            let next = model.hallPassSettings.setting(HallPassCount(perWeek: value), at: trusted)
            try ensure(model.updateLocalPassSettings { $0.hallPasses = next })
            message = next.pending.map { "Goes up to \($0.value.perWeek) on \(Self.shortTime($0.effectiveAt))." } ?? "Hall passes per week: \(value)."
        case "cancelHallPassChange":
            let next = model.hallPassSettings.cancellingPending(at: trusted)
            try ensure(model.updateLocalPassSettings { $0.hallPasses = next })
            message = "The change was cancelled."
        case "usePeek":
            if let problem = model.localPassStorageProblem { throw SharedInterfaceError(problem) }
            let penalties = model.peekPenalties()
            let verdicts = localPassVerdicts(now: now, penalties: penalties)
            let pass: LocalPass
            do {
                // One group per peek, from that group's own allowance, as
                // long as bonus peek costs leave it.
                pass = try Peek.validate(
                    groupID: try Peek.requestedGroupID(c), terms: model.peekSettings.effective(at: trusted),
                    uses: model.localPassLedger(.peek).peekUses(), active: model.runningLocalPasses(.peek),
                    candidates: verdicts.map { .init(id: $0.key, name: $0.value.name, verdict: $0.value.peek) },
                    startedAt: trusted, penaltyMinutes: penalties.reduce(0) { $0 + $1.minutes }, format: Self.shortTime)
            } catch let refusal as HallPassRequest.Refusal { throw SharedInterfaceError(refusal.message) }
            model.errorMessage = nil
            try ensure(model.startLocalPass(pass))
            let names = pass.ruleIDs.compactMap { verdicts[$0]?.name }
            message = isOpening(pass) ? "Opening \(HallPass.joinedNames(names)) on this \(Self.deviceName)…" : "Peek: \(HallPass.joinedNames(names)) open on this \(Self.deviceName) until \(Self.shortTime(pass.boundedEnd))."
        case "useBonusPeek":
            if let problem = model.localPassStorageProblem { throw SharedInterfaceError(problem) }
            let penalties = model.peekPenalties()
            let verdicts = localPassVerdicts(now: now, penalties: penalties)
            let terms = model.peekSettings.effective(at: trusted)
            let started: (pass: LocalPass, penalty: PeekPenalty)
            do {
                started = try Peek.validateBonus(
                    groupID: try Peek.requestedGroupID(c), terms: terms,
                    penaltyMinutes: penalties.reduce(0) { $0 + $1.minutes }, active: model.runningLocalPasses(.peek),
                    candidates: verdicts.map { .init(id: $0.key, name: $0.value.name, verdict: $0.value.bonus) },
                    startedAt: trusted, deviceID: model.peekPenaltyDeviceID)
            } catch let refusal as HallPassRequest.Refusal { throw SharedInterfaceError(refusal.message) }
            model.errorMessage = nil
            try ensure(model.startBonusPeek(started.pass, penalty: started.penalty))
            let names = started.pass.ruleIDs.compactMap { verdicts[$0]?.name }
            let after = Peek.effectiveMinutes(configured: terms.minutes,
                penaltyMinutes: penalties.reduce(0) { $0 + $1.minutes } + started.penalty.minutes)
            let opened = isOpening(started.pass) ? "Opening \(HallPass.joinedNames(names)) on this \(Self.deviceName)…"
                : "Bonus peek: \(HallPass.joinedNames(names)) open on this \(Self.deviceName) until \(Self.shortTime(started.pass.boundedEnd))."
            message = "\(opened) Peeks are \(after) min until \(Self.shortTime(started.penalty.expiresAt))."
        case "setPeekSettings":
            guard let minutes = c["minutes"] as? Int, Peek.minutesRange.contains(minutes),
                  let hours = c["intervalHours"] as? Int, Peek.intervalHoursRange.contains(hours) else {
                throw SharedInterfaceError("Choose a peek of 1 to 30 minutes, every 1 to 24 hours.")
            }
            let requestedDays: Int
            if let raw = c["bonusPenaltyDays"] {
                guard let days = raw as? Int, Peek.bonusPenaltyDaysRange.contains(days) else {
                    throw SharedInterfaceError("Choose a bonus peek cost lasting 1 to 14 days.")
                }
                requestedDays = days
            } else {
                // Absent: keep what is asked for now (a waiting value, else the one in force).
                requestedDays = (model.peekSettings.waiting(at: trusted)?.value ?? model.peekSettings.effective(at: trusted)).bonusPenaltyDays
            }
            let next = model.peekSettings.setting(PeekTerms(minutes: minutes, intervalHours: hours,
                                                            bonusPenaltyDays: requestedDays), at: trusted)
            try ensure(model.updateLocalPassSettings { $0.peeks = next })
            message = next.pending.map { "Changes to \($0.value.minutes) min every \($0.value.intervalHours) h, bonus peek cost \($0.value.bonusPenaltyDays) days, on \(Self.shortTime($0.effectiveAt))." }
                ?? "Peeks: \(minutes) min every \(hours) h; a bonus peek's cost lasts \(requestedDays) days."
        case "cancelPeekChange":
            let next = model.peekSettings.cancellingPending(at: trusted)
            try ensure(model.updateLocalPassSettings { $0.peeks = next })
            message = "The change was cancelled."
        default:
            return nil
        }
        generation += 1; challenges.removeAll()
        return ["snapshot": try snapshot(), "message": message]
    }
    /// Which groups this device enforces. Adding is free; removing is checked
    /// by the model against the group's own unlock. Nil when
    /// `type` is not one of these commands.
    private func performDeviceRules(_ type: String, _ c: [String: Any]) throws -> [String: Any]? {
        switch type {
        case "setGroupOnDevice":
            guard let text = c["groupID"] as? String, let id = UUID(uuidString: text),
                  model.baseline.blockingGroups.contains(where: { $0.id == id }) else { throw SharedInterfaceError("This group no longer exists.") }
            guard let onDevice = c["onDevice"] as? Bool else { throw SharedInterfaceError("Invalid setting.") }
            try ensure(onDevice ? model.addGroupToDevice(id) : model.removeGroupFromDevice(id))
        case "setAddsNewGroups":
            guard let enabled = c["enabled"] as? Bool else { throw SharedInterfaceError("Invalid setting.") }
            model.setAddsNewGroupsToDevice(enabled)
        case "completeDeviceSetup":
            guard let texts = c["groupIDs"] as? [String], let adds = c["addsNewGroups"] as? Bool else { throw SharedInterfaceError("Invalid setup answer.") }
            let ids = Set(texts.compactMap(UUID.init(uuidString:)))
            guard ids.count == texts.count else { throw SharedInterfaceError("Invalid setup answer.") }
            try ensure(model.completeDeviceRuleSetup(included: ids, addsNewGroups: adds))
            generation += 1; challenges.removeAll()
            // A locked group the answer asked to leave off stays on; say so.
            if let notice = model.deviceSetupNotice { return ["snapshot": try snapshot(), "message": notice] }
            return ["snapshot": try snapshot()]
        default:
            return nil
        }
        generation += 1; challenges.removeAll()
        return ["snapshot": try snapshot()]
    }
    /// App-wide protection and block-screen requests. Nil when `type` is not one of them.
    private func performProtection(_ type: String, _ c: [String: Any]) async throws -> [String: Any]? {
        #if os(iOS)
        switch type {
        case "setAntiUninstall":
            // Turning it off is refused by the model while any lock holds.
            guard let enabled = c["enabled"] as? Bool else { throw SharedInterfaceError("Invalid setting.") }
            model.setAntiUninstall(enabled); try ensure(model.errorMessage == nil)
        case "saveAppLock":
            guard let v = c["settings"] as? [String: Any], let enabled = v["enabled"] as? Bool, let delay = v["unlockDelayDays"] as? Int,
                  let repeats = v["repeatConfirmations"] as? Bool, let words = v["passageWordCount"] as? Int,
                  let checkpoint = v["confirmationWindowHours"] as? Int, let window = v["editWindowHours"] as? Int else {
                throw SharedInterfaceError("Invalid change protection.")
            }
            var configuration = model.lockdownConfiguration
            configuration.isEnabled = enabled; configuration.unlockDelayDays = delay
            configuration.repeatConfirmations = repeats; configuration.passageWordCount = words
            configuration.confirmationWindowHours = checkpoint; configuration.editWindowHours = window
            guard LockdownConfiguration.delayRange.contains(delay), LockdownConfiguration.passageWordRange.contains(words),
                  LockdownConfiguration.confirmationWindowRange.contains(checkpoint), LockdownConfiguration.editWindowRange.contains(window) else {
                throw SharedInterfaceError("A value is outside the range change protection allows.")
            }
            // A value shown clamped and sent back unchanged keeps what is stored.
            let stored = model.lockdownConfiguration
            configuration.unlockDelayDays = SharedInterfaceGroup.keepingStored(delay, stored: stored.unlockDelayDays, range: LockdownConfiguration.delayRange)
            configuration.passageWordCount = SharedInterfaceGroup.keepingStored(words, stored: stored.passageWordCount, range: LockdownConfiguration.passageWordRange)
            configuration.confirmationWindowHours = SharedInterfaceGroup.keepingStored(checkpoint, stored: stored.confirmationWindowHours, range: LockdownConfiguration.confirmationWindowRange)
            configuration.editWindowHours = SharedInterfaceGroup.keepingStored(window, stored: stored.editWindowHours, range: LockdownConfiguration.editWindowRange)
            // Loosening while locked is refused by the model, as natively.
            model.updateLockdownConfiguration(configuration); try ensure(model.errorMessage == nil)
        case "requestAppUnlock":
            let expected = model.lockdownConfiguration
            guard expected.isEnabled else { throw SharedInterfaceError("Change protection is off.") }
            switch model.currentUnlockPhase() {
            case let .waiting(unlocksAt, next):
                throw SharedInterfaceError("The unlock is waiting. " + (next.map { "The next checkpoint is due by \(Self.readable($0)); " } ?? "")
                    + "editing opens \(Self.readable(unlocksAt)).")
            case .unlocked: throw SharedInterfaceError("Settings are already unlocked.")
            case .confirmationDue:
                return try issue(title: "Today's confirmation", passage: CommitmentPassage.generate(wordCount: expected.passageWordCount),
                    detail: "Type the passage to keep the unlock going. Missing a checkpoint cancels it.") { [weak self] _ in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    guard model.lockdownConfiguration == expected else { throw SharedInterfaceError("Change protection changed. Request a new passage.", endsChallenge: true) }
                    model.confirmUnlock(); try ensure(model.errorMessage == nil)
                }
            default:
                return try issue(title: "Unlock app-wide settings", passage: CommitmentPassage.generate(wordCount: expected.passageWordCount),
                    detail: "Type the passage to start the unlock. Editing opens after \(expected.unlockDelayDays) day(s)\(expected.repeatConfirmations ? ", with a passage at each daily checkpoint" : "").") { [weak self] _ in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    guard model.lockdownConfiguration == expected else { throw SharedInterfaceError("Change protection changed. Request a new passage.", endsChallenge: true) }
                    model.startUnlock()
                    try ensureStarted(model.currentUnlockPhase())
                }
            }
        case "cancelAppUnlock":
            // Only ever re-locks.
            model.cancelUnlock()
        case "resetScreenTime":
            // Revoking access removes every shield and anti-uninstall at once.
            // With nothing holding, the confirmation the person already gave
            // is enough; while a lock, Retreat or lockdown holds, it costs the
            // strictest passage, and a lock with a wait must be unlocked first.
            // Every reset is recorded in bypass history and the tamper journal.
            let requirement = model.screenTimeResetRequirement()
            switch requirement {
            case .confirmation:
                model.recordScreenTimeReset(whileLocked: false)
                let message = await model.resetAllScreenTimeRestrictions()
                generation += 1; challenges.removeAll()
                return ["snapshot": try snapshot(), "message": message]
            case let .unlockFirst(reason):
                throw SharedInterfaceError(reason)
            case let .passage(words):
                return try issue(title: "Clear all Screen Time restrictions", passage: CommitmentPassage.generate(wordCount: words),
                    detail: "Something is locked right now, so clearing every restriction requires typing this passage. Nothing is blocked until Screen Time access is granted again, and the reset is recorded in your bypass history.") { [weak self] _ in
                    guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                    guard model.screenTimeResetRequirement() == requirement else {
                        throw SharedInterfaceError("What is locked changed. Request the reset again.", endsChallenge: true)
                    }
                    model.recordScreenTimeReset(whileLocked: true)
                    challengeResultMessage = await model.resetAllScreenTimeRestrictions()
                }
            }
        case "answerAccessRequest":
            guard let requestText = c["requestID"] as? String, let requestID = UUID(uuidString: requestText),
                  let groupText = c["groupID"] as? String, let groupID = UUID(uuidString: groupText),
                  let minutes = c["minutes"] as? Int, let duration = TemporaryAccessDuration(rawValue: minutes),
                  let reason = c["reason"] as? String, ["conscious", "edulgence"].contains(reason),
                  let reflection = c["reflection"] as? String, let answer = ReflectionPrompt.normalized(reflection) else {
                throw SharedInterfaceError("Choose a duration and briefly describe what this time is for (at least four words).")
            }
            guard let request = pendingAccessRequest(now: Date()), request.id == requestID, request.eligibleRuleIDs.contains(groupID),
                  request.duration == nil || request.duration == duration else {
                throw SharedInterfaceError("This request expired or no longer matches that group.", endsChallenge: true)
            }
            guard model.lockdownExpirations[groupID] == nil,
                  model.availableTemporaryAccessDurations(for: groupID).contains(duration) else {
                throw SharedInterfaceError("This group cannot grant that temporary allowance.")
            }
            let intent: BypassEvent.Intent = reason == "conscious" ? .consciousIntervention : .eDulgance
            let words = model.timeAllowancePassageWordCount(for: groupID, duration: duration)
            let detail = try accessDetail(groupID, duration, expiresBy: request.expiresAt)
            return try issue(title: "Temporary access", passage: CommitmentPassage.generate(wordCount: words),
                             detail: detail, expiresBy: request.expiresAt) { [weak self] _ in
                guard let self else { throw SharedInterfaceError("The window was closed.", endsChallenge: true) }
                guard pendingAccessRequest(now: Date())?.id == requestID,
                      model.lockdownExpirations[groupID] == nil,
                      model.availableTemporaryAccessDurations(for: groupID).contains(duration) else {
                    throw SharedInterfaceError("The request expired or access is no longer available.", endsChallenge: true)
                }
                guard model.timeAllowancePassageWordCount(for: groupID, duration: duration) == words else { throw SharedInterfaceError("The required passage changed. Request a new passage.", endsChallenge: true) }
                try ensure(model.grantPendingTemporaryAccess(requestID: requestID, for: groupID, duration: duration,
                    verifiedWordCount: words, intent: intent, reflection: answer))
            }
        default: return nil
        }
        generation += 1; challenges.removeAll()
        return ["snapshot": try snapshot()]
        #else
        return nil
        #endif
    }
    #if os(iOS)
    func closePickers() {
        finishPicker(accept: false)
        selections.removeAll()
    }

    func finishPicker(accept: Bool) {
        defer { selection = FamilyActivitySelection() }
        guard let continuation = picker, let id = pickerGroup else { return }
        picker = nil; pickerGroup = nil; pickingApplications = false
        if accept {
            let token = UUID().uuidString
            selections[id] = (token, selection)
            continuation.resume(returning: ["applications": [], "replaces": true, "selectionToken": token,
                "applicationSummary": "\(selection.applicationTokens.count) apps · \(selection.categoryTokens.count) categories · \(selection.webDomainTokens.count) Screen Time websites"])
        } else { continuation.resume(returning: ["message": "Selection cancelled."]) }
    }
    #endif
}
