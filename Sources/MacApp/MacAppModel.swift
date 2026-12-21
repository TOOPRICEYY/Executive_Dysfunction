import AppKit
import Foundation
import OSLog

@MainActor
final class MacAppModel: ObservableObject {
    @Published private(set) var browserBypassRecordingAvailable = false
    private var lastImportedBrowserBypasses: [BypassEvent] = []
    @Published private(set) var rules: [CloudRulePreference] = []
    @Published private(set) var activityGroups: [CloudActivityGroup] = []
    @Published private(set) var baseline = CloudBaseline()
    private(set) var appliedAppDefault = CloudAppDefaultPolicy.unprotected
    @Published private(set) var retreats: [CloudRetreat] = []
    @Published private(set) var timeWindowTemplates: [CloudTimeWindowTemplate] = []
    @Published private(set) var syncStatus = "Not synced"
    /// Which Baseline groups this Mac enforces. Device-local, in the protected ledger.
    @Published private(set) var deviceRules = DeviceRuleSelection()
    /// The synced hall-pass and peek settings as last loaded.
    @Published private(set) var hallPassSettings = CloudHallPassSettings.standard
    @Published private(set) var peekSettings = CloudPeekSettings.standard
    /// The running hall pass and peek last published, so their end republishes.
    private var publishedLocalPassIDs: Set<UUID> = []
    @Published var errorMessage: String?
    @Published private(set) var smokeTestStatus: String?
    /// What the filter says it is enforcing, next to what this app published.
    /// A mismatch is the symptom of a policy that never took effect.
    @Published private(set) var enforcementHealth: FilterEnforcementSummary.Health = .notReporting
    /// The revision this process last published and when, for the short
    /// grace while the filter restarts to read it (never persisted).
    /// When the first revision the filter has not reported yet was published,
    /// so publishing again never extends the grace.
    private var firstUnconfirmedPublishAt: Date?
    /// Set while this app is older than the filter: it publishes nothing.
    @Published private(set) var olderAppProblem: String?
    /// Hall passes and peeks the filter has not confirmed; see `LocalPassConfirmation`.
    @Published private(set) var unconfirmedPasses: [UnconfirmedLocalPass] = []
    /// Temporary access the filter has not confirmed: group to revision.
    @Published private(set) var openingPauses: [UUID: UInt64] = [:]
    /// Says that a pass which never opened was given back.
    @Published private(set) var givenBackNotice: String?
    @Published private(set) var helperProblem: String?
    private var isSettlingPasses = false
    /// Sites being opened that macOS still sends to the block page, and for
    /// which set of sites that was looked up. Nil: not looked up yet.
    private var loopbackSites: (asked: Set<String>, found: Set<String>)?
    private var isCheckingSites = false
    @Published private(set) var retreatUnlockPhases: [UUID: UnlockPhase] = [:]
    let enforcement = MacEnforcementController()

    private let store = ICloudPreferencesStore()
    /// The replica lives in the protected ledger: a cancellation written into
    /// the preferences plist while the app was quit must not end a lockdown
    /// here and then, through iCloud, on every other device.
    private let lockdownCloudStore = ICloudLockdownStore(ledger: MacLockLedger.shared, legacyDefaults: .standard)
    /// Spend replicates between devices even though a pause itself does not, so
    /// a session maximum is a budget for the person rather than one per machine.
    private let temporaryAccessCloudStore = ICloudTemporaryAccessStore(ledger: MacLockLedger.shared)
    /// Bonus peek costs: synced through iCloud, with `MacLockLedger` (the
    /// data-protection Keychain) holding the protected local copy.
    let peekPenaltyStore = ICloudPeekPenaltyStore(ledger: MacLockLedger.shared)
    @Published private(set) var lockdownSyncStatus = "Lockdowns use all devices"
    private let desktopPolicyStore = DesktopPolicyFileStore()
    private let desktopRevisionKey = "desktop-enforcement-policy.revision"

    private var statusTimer: Timer?
    /// Sessions live in the published policy; this is the app's working copy.
    @Published private var lockdownSessions: [DesktopLockdownSession] = []
    private var retreatUnlockProcesses: [UUID: UnlockProcess] = [:]
    private var ruleEditUnlocks: [UUID: DesktopRuleEditUnlock] = [:]
    /// Seeds for unlock requests shown but not yet started; see `ruleEditPassage`.
    private var pendingRuleEditSeeds: [UUID: UUID] = [:]
    /// Guards against republishing identical content, which restarts the
    /// provider for no benefit. See `publishDesktopPolicy`.
    private var lastPublishedPolicy: DesktopEnforcementPolicy?
    /// Retries a failed publish (1 s, 5 s, 15 s, 60 s, then every 60 s) until
    /// the current revision is on disk and delivered.
    private let publishRetrier = DesktopPolicyPublishRetrier()
    /// Shown as an enforcement problem once publishing has kept failing. Kept
    /// apart from the controller's `recoveryWarning`/`deliveryError`, which
    /// mark the filter unhealthy and so offer immediate removal while locked:
    /// the policy file is the user's to make unwritable, and that must never
    /// turn into a way around a lock.
    @Published private(set) var policyPublishProblem: String?
    private let diagnosticsLogger = Logger(
        subsystem: "com.GabrielPrice.ExecutiveDysfunction",
        category: "filter-health"
    )
    private var lastStatusReadSignature: String?
    private var lastHealthSignature: String?
    private var notReportingSince: Date?
    private var applyingSince: Date?
    private var applyingSessionID: String?
    private var smokeTestDeadlineTask: Task<Void, Never>?
    private static let smokeTestActiveKey = "desktop-enforcement.smoke-test.active"
    private static let smokeTestDeadlineKey = "desktop-enforcement.smoke-test.deadline"
    private static let smokeTestIdentifierKey = "desktop-enforcement.smoke-test.identifier"
    private let smokeTestLogger = Logger(
        subsystem: "com.GabrielPrice.ExecutiveDysfunction",
        category: "filter-smoke-test"
    )
    private let blockingDisableLogger = Logger(
        subsystem: "com.GabrielPrice.ExecutiveDysfunction",
        category: "blocking-disable"
    )

    var baselineRules: [CloudRulePreference] {
        var document = CloudPreferencesDocument(
            activityGroups: activityGroups,
            baseline: baseline
        )
        document.rebuildLegacyRuleProjection()
        return document.rules.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    var dashboardActiveRules: [CloudRulePreference] {
        let document = CloudPreferencesDocument(
            activityGroups: activityGroups,
            baseline: baseline,
            retreats: retreats
        )
        let normal = document.dashboardBlockingRules()
        let existing = Set(normal.map(\.id))
        return normal + lockdownDisplayRules.filter { !existing.contains($0.id) }
    }

    var dashboardCalendarRules: [BlockStatusCalendarRule] {
        let document = CloudPreferencesDocument(
            activityGroups: activityGroups,
            baseline: baseline,
            retreats: retreats
        )
        return BlockStatusCalendarRule.applyingLockdowns(to: document.dashboardCalendarRules(), rules: rules + lockdownDisplayRules.filter { held in !rules.contains { $0.id == held.id } }, intervals: lockdownIntervals)
    }

    init() {
        DesktopDiagnosticTrace.record(
            component: "app",
            event: "app_launch",
            fields: DesktopDiagnosticTrace.runtimeEvidence()
        )
        // Establish the authenticated on-disk policy as the launch baseline
        // before iCloud refresh can publish or the controller can reassert.
        // This prevents an unchanged launch from inventing a revision and
        // overlapping preference saves with system-extension activation.
        let launchLoad = Result { try desktopPolicyStore.loadVerified() }
        if case let .failure(error) = launchLoad {
            let nsError = error as NSError
            DesktopDiagnosticTrace.record(
                component: "policy",
                event: "policy_baseline_load_failed",
                fields: [
                    "error_domain": nsError.domain,
                    "error_code": nsError.code,
                    "transient": DesktopPolicyFileStore.isTransientReadFailure(error)
                ]
            )
        }
        if case let .success(persistedPolicy) = launchLoad {
            lastPublishedPolicy = persistedPolicy
            lockdownSessions = persistedPolicy.lockdownSessions ?? []
            enforcement.seedLatestPolicyForLaunch(persistedPolicy)
            let storedRevision = UInt64(max(0, UserDefaults.standard.integer(forKey: desktopRevisionKey)))
            if persistedPolicy.revision > storedRevision {
                UserDefaults.standard.set(
                    Int(min(persistedPolicy.revision, UInt64(Int.max))),
                    forKey: desktopRevisionKey
                )
            }
        }
        // The Mac has no app-wide setting of its own: it resolves "App
        // default" groups with the iPhone's published one, and keeps the last
        // value it saw when a document arrives without it.
        MacLockLedger.migrateLegacyState()
        // In the protected ledger (moved once from the old plist location).
        store.appDefaultResolver = CloudAppDefaultRetention.resolver(defaults: MacLockLedger.shared)
        // Hall-pass and peek settings: an older build that drops them cannot
        // reset them, and a loosening that skipped its week waits here.
        store.hallPassResolver = LocalPassSettingsRetention.resolver(
            key: LocalPassSettingsRetention.hallPassKey, defaults: MacLockLedger.shared, now: { CloudTrustedTime.now() })
        store.peekResolver = PeekIntervalCorrection.resolver(
            defaults: MacLockLedger.shared, now: { CloudTrustedTime.now() })
        // A Mac that has already published a policy was enforcing every group
        // before per-device selection existed; it keeps them and skips setup.
        deviceRules = DeviceRuleSelectionStore.loadOrCreate(
            from: MacLockLedger.shared,
            existingInstall: lastPublishedPolicy != nil,
            currentGroups: []
        )
        TamperJournal.shared.install(storage: MacLockLedger.shared, origin: "mac-app")
        ClockTamperGuard.shared.install(defaults: MacLockLedger.shared)
        // Retreat starts and ends, and the compiled rules, are judged by
        // trusted time: moving the clock forward cannot end a Retreat early.
        CloudTrustedTime.provider = { ClockTamperGuard.shared.conservativeNow() }
        // After a restart with the clock ahead of the lower bound, ask network
        // time in the background; until it answers, commitments run long.
        ClockTamperGuard.shared.confirmWithNetworkTimeIfNeeded()
        enforcement.startExternalToggleMonitoring()
        unconfirmedPasses = LocalPassConfirmation.load(from: MacLockLedger.shared)
        peekPenaltyStore.unconfirmedIDs = Set(unconfirmedPasses.compactMap(\.penaltyID))
        enforcement.onDirectDeliveryFinished = { [weak self] in self?.refreshEnforcementHealth() }
        retreatUnlockProcesses = loadRetreatUnlockProcesses()
        if let data = retreatUnlockDefaults.data(forKey: "lockdown.mac-rule-edits.v1") {
            ruleEditUnlocks = (try? JSONDecoder().decode([UUID: DesktopRuleEditUnlock].self, from: data)) ?? [:]
        }
        refresh()
        refreshRetreatLockdowns()
        refreshEnforcementHealth()
        // The filter heartbeats every 5s; poll at the same cadence so a wedged or
        // stopped filter becomes visible quickly.
        statusTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshEnforcementHealth()
                // Keeps the uninstall countdown live, and lets a confirmation
                // window expire on screen rather than only on next launch.
                self?.enforcement.refreshRemovalState()
                // A time-boxed pause re-arms on its own at its end.
                self?.enforcement.rearmTemporaryDisableIfDue()
                ClockTamperGuard.shared.confirmWithNetworkTimeIfNeeded()
                self?.pruneExpiredSessions()
                self?.pruneExpiredTemporaryPauses()
                self?.republishFinishedLocalPasses()
                self?.publishOpenedPendingPauses()
                let now = ClockTamperGuard.shared.conservativeNow()
                if self?.retreats.contains(where: {
                    ($0.state == .scheduled && $0.plannedStart <= now) || ($0.state == .active && $0.plannedEnd <= now)
                }) == true {
                    // Loading reconciles lifecycles and refresh republishes the compiled policy.
                    self?.refresh()
                }
                self?.refreshRetreatLockdowns(now: now)
                self?.objectWillChange.send()
            }
        }
        applyLaunchEnforcementMode()
    }

    private func applyLaunchEnforcementMode(now: Date = Date()) {
        let request: MacFilterSmokeTestRequest?
        do {
            request = try MacFilterSmokeTestRequest.parse(now: now)
        } catch {
            smokeTestLogger.fault(
                "smoke_test_rejected reason=invalid-request description=\(error.localizedDescription, privacy: .public) action=disable"
            )
            errorMessage = "Connectivity smoke test refused: \(error.localizedDescription)"
            clearSmokeTestRecoveryMarker()
            enforcement.disableBlockingTemporarily(trigger: "smoke-test-invalid-request")
            return
        }

        if let request {
            guard !enforcement.activationSafetyRequiresRestart else {
                smokeTestLogger.fault(
                    "smoke_test_rejected id=\(request.identifier.uuidString, privacy: .public) reason=activation-safety-interlock action=remain-disabled"
                )
                errorMessage = "Connectivity smoke test refused because this boot already had a Network Extension startup failure. Run Reset Enforcement Without Restart before any guarded retry."
                clearSmokeTestRecoveryMarker()
                enforcement.disableBlockingImmediately()
                return
            }
            guard enforcement.isBlockingDisabled else {
                smokeTestLogger.fault(
                    "smoke_test_rejected id=\(request.identifier.uuidString, privacy: .public) reason=filter-not-paused action=disable"
                )
                errorMessage = "Connectivity smoke test refused because filtering was not paused first."
                enforcement.disableBlockingTemporarily(trigger: "smoke-test-started-with-filter-active",
                                                       requireRestartBeforeReenable: true)
                return
            }
            beginBoundedSmokeTest(request, now: now)
            return
        }

        let defaults = UserDefaults.standard
        switch MacFilterSmokeTestRecoveryDisposition.resolve(
            arguments: CommandLine.arguments,
            hasActiveMarker: defaults.bool(forKey: Self.smokeTestActiveKey)
        ) {
        // Each of these can be reached by hand (a launch option, a marker in
        // the preferences plist), so each is a 30-minute pause, journaled and
        // counted as a bypass. The latch is kept exactly where it was set
        // before: connectivity comes first.
        case .forcedHealthyDisable:
            clearSmokeTestRecoveryMarker()
            enforcement.disableBlockingTemporarily(trigger: "smoke-test-cooperative-deadline")
        case .forcedUnsafeDisable:
            clearSmokeTestRecoveryMarker()
            enforcement.disableBlockingTemporarily(trigger: "smoke-test-connectivity-outage", requireRestartBeforeReenable: true)
        case .abandonedRun:
            let identifier = defaults.string(forKey: Self.smokeTestIdentifierKey) ?? "unknown"
            smokeTestLogger.fault(
                "smoke_test_recovery id=\(identifier, privacy: .public) reason=launch-with-active-marker action=disable"
            )
            clearSmokeTestRecoveryMarker()
            enforcement.disableBlockingTemporarily(trigger: "abandoned-smoke-test", requireRestartBeforeReenable: true)
        case .none:
            if CommandLine.arguments.contains("--reset-enforcement-safely") {
                // Acts only while the activation latch is set, and keeps
                // blocking off; it never turns an enforcing filter off.
                enforcement.resetEnforcementWithoutRestart()
            } else if enforcement.isBlockingDisabled {
                // Re-arm a pause that ended while the app was closed (the
                // controller's launch resolution leaves it recorded only when
                // the latch also holds); otherwise keep the recorded off state.
                if !enforcement.rearmTemporaryDisableIfDue(now: now) {
                    enforcement.disableBlockingImmediately()
                }
            } else {
                enforcement.reassert(
                    knownPublishedRevision: UInt64(max(0, UserDefaults.standard.integer(forKey: desktopRevisionKey)))
                )
            }
        }
    }

    private func beginBoundedSmokeTest(_ request: MacFilterSmokeTestRequest, now: Date) {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: Self.smokeTestActiveKey)
        defaults.set(request.deadline.timeIntervalSince1970, forKey: Self.smokeTestDeadlineKey)
        defaults.set(request.identifier.uuidString, forKey: Self.smokeTestIdentifierKey)

        let remainingMilliseconds = max(0, Int(request.deadline.timeIntervalSince(now) * 1_000))
        smokeTestStatus = "Connectivity smoke test active. Hard disable in \(remainingMilliseconds / 1_000)s."
        smokeTestLogger.notice(
            "smoke_test_started id=\(request.identifier.uuidString, privacy: .public) hard_deadline_ms=\(Int(request.deadline.timeIntervalSince1970 * 1_000), privacy: .public) remaining_ms=\(remainingMilliseconds, privacy: .public) independent_watchdog_required=true"
        )
        enforcement.install()

        smokeTestDeadlineTask?.cancel()
        smokeTestDeadlineTask = Task { @MainActor [weak self] in
            let nanoseconds = UInt64(max(0, request.deadline.timeIntervalSinceNow) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.smokeTestLogger.fault(
                "smoke_test_internal_deadline_reached id=\(request.identifier.uuidString, privacy: .public) action=disable"
            )
            self.smokeTestStatus = "Smoke-test deadline reached; disabling filtering…"
            self.enforcement.disableBlockingTemporarily(trigger: "smoke-test-hard-deadline", requireRestartBeforeReenable: true)
            self.clearSmokeTestRecoveryMarker()
        }
    }

    private func clearSmokeTestRecoveryMarker() {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: Self.smokeTestActiveKey)
        defaults.removeObject(forKey: Self.smokeTestDeadlineKey)
        defaults.removeObject(forKey: Self.smokeTestIdentifierKey)
    }

    func refresh() {
        defer {
            reconcileSharedLockdowns()
            refreshSharedTemporaryAccess()
        }
        do {
            store.synchronize()
            apply(try store.load())
            syncStatus = "Synced"
            errorMessage = nil
            publishDesktopPolicy()
        } catch {
            syncStatus = "Sync failed"
            errorMessage = error.localizedDescription
        }
    }

    /// Adds a ready-made Blocking Group (and any Activity Groups it needs).
    /// Purely additive, so it never needs an unlock.
    func installPreset(_ preset: HoldfastPresets.BlockingPreset) {
        do {
            var document = try store.load()
            let before = Set(document.baseline.blockingGroups.map(\.id))
            HoldfastPresets.install(preset, into: &document)
            try store.save(document)
            markLocallyCreated(Set(document.baseline.blockingGroups.map(\.id)).subtracting(before))
            apply(document)
            syncStatus = "\(preset.name) added"
            publishDesktopPolicy()
        } catch {
            syncStatus = "Sync failed"
            errorMessage = error.localizedDescription
        }
    }

    /// The bridge checked the submitted revision against this model. iCloud
    /// may already have changed underneath it before notification delivery.
    private func loadForGroupEdit(_ id: UUID) throws -> CloudPreferencesDocument {
        let fresh = try store.load()
        guard fresh.matchesGroupRevision(id, baseline: baseline, appDefault: appliedAppDefault) else {
            refresh()
            throw SharedInterfaceError("This group or its protection changed in iCloud. Reopen the editor to review the latest settings.")
        }
        return fresh
    }

    @discardableResult
    func saveBlockingGroup(_ value: CloudBlockingGroup) -> Bool {
        do {
            let previous = try loadForGroupEdit(value.id)
            var document = previous
            var group = value
            group.modifiedAt = Date()
            group.name = normalizedName(group.name, fallback: "Blocking group")
            group.activityGroupIDs = Array(Set(group.activityGroupIDs))
            guard group.targets != nil || !group.activityGroupIDs.isEmpty else {
                errorMessage = "Add this Blocking Group's apps or websites before saving."
                return false
            }
            guard deviceRules.enforces(group.id) || canRemoveGroupFromDevice(group.id) else {
                errorMessage = Self.offDeviceEditRefusal
                return false
            }
            let isNew = !document.baseline.blockingGroups.contains { $0.id == group.id }
            if let index = document.baseline.blockingGroups.firstIndex(where: { $0.id == group.id }) {
                document.baseline.blockingGroups[index] = group
            } else {
                document.baseline.blockingGroups.append(group)
            }
            document.baseline.modifiedAt = group.modifiedAt
            document.rebuildLegacyRuleProjection()
            let candidate = DesktopEnforcementPolicy(blockProfile: DesktopBlockProfile(cloudRules: document.rules), revision: 1,
                lockdownSessions: lockdownSessions.isEmpty ? nil : lockdownSessions)
            var authorization: Date?
            if let existing = lastPublishedPolicy,
               case .unlocked = ruleEditPhase(group.id),
               DesktopRuleEditUnlock.canAuthorize(ruleID: group.id, existing: existing, proposed: candidate) {
                authorization = Date().addingTimeInterval(120)
            }
            if let existing = lastPublishedPolicy,
               !DesktopPolicyRestrictionEvaluator.canReplace(existing: existing, with: candidate) {
                guard authorization != nil else {
                    errorMessage = "Unlock this Blocking Group for changes first. Other locked groups must be unlocked separately."
                    return false
                }
            }
            if authorization == nil, let locked = lastPublishedPolicy?.rules.first(where: { $0.id == group.id }),
               locked.isEnabled, locked.lockdown.severity != "none",
               let old = previous.rules.first(where: { $0.id == group.id }),
               let new = document.rules.first(where: { $0.id == group.id }),
               !DesktopPolicyRestrictionEvaluator.keepsCategorizedDomains(old: old, new: new) {
                if case .unlocked = ruleEditPhase(group.id) {} else {
                    errorMessage = "Turning off a website category unblocks its sites on iPhone. Unlock this Blocking Group for changes first."
                    return false
                }
            }
            try store.save(document)
            let previousSelection = deviceRules
            // Stage local inclusion for policy compilation, persisting it only
            // when the policy was accepted. Remote groups follow normal setup.
            if isNew { deviceRules.observeLocalCreation(group.id) }
            apply(document)
            guard publishDesktopPolicy(
                weakeningAuthorizationExpiresAt: authorization,
                authorizedRuleIDs: authorization == nil ? [] : [group.id]
            ) else {
                deviceRules = previousSelection
                DeviceRuleSelectionStore.save(deviceRules, to: MacLockLedger.shared)
                apply(previous)
                syncStatus = "Blocking Group change rejected"
                try store.save(previous)
                return false
            }
            if isNew { DeviceRuleSelectionStore.save(deviceRules, to: MacLockLedger.shared) }
            syncStatus = "Blocking Group saved"
            return true
        } catch let error as SharedInterfaceError {
            syncStatus = "Conflict — reload required"
            errorMessage = error.localizedDescription
            return false
        } catch {
            syncStatus = "Sync failed"
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func deleteBlockingGroup(_ group: CloudBlockingGroup) -> Bool {
        do {
            let previous = try loadForGroupEdit(group.id)
            var document = previous
            guard document.baseline.blockingGroups.contains(where: { $0.id == group.id }) else { return false }
            // This Mac's published policy no longer holds a group that is off
            // this Mac, so the comparison below cannot see its lock. Ask for it.
            guard deviceRules.enforces(group.id) || canRemoveGroupFromDevice(group.id) else {
                errorMessage = Self.offDeviceEditRefusal
                return false
            }
            document.baseline.blockingGroups.removeAll { $0.id == group.id }
            document.baseline.modifiedAt = Date()
            document.rebuildLegacyRuleProjection()
            let candidate = DesktopEnforcementPolicy(blockProfile: DesktopBlockProfile(cloudRules: document.rules), revision: 1,
                lockdownSessions: lockdownSessions.isEmpty ? nil : lockdownSessions)
            var authorization: Date?
            if let existing = lastPublishedPolicy, !DesktopPolicyRestrictionEvaluator.canReplace(existing: existing, with: candidate) {
                guard case .unlocked = ruleEditPhase(group.id),
                      DesktopRuleEditUnlock.canAuthorize(ruleID: group.id, existing: existing, proposed: candidate) else {
                    errorMessage = "Unlock this Blocking Group before deleting it."
                    return false
                }
                authorization = Date().addingTimeInterval(120)
            }
            try store.save(document); apply(document)
            guard publishDesktopPolicy(weakeningAuthorizationExpiresAt: authorization,
                authorizedRuleIDs: authorization == nil ? [] : [group.id]) else {
                try store.save(previous); apply(previous)
                return false
            }
            syncStatus = "Blocking Group deleted"
            return true
        } catch { errorMessage = error.localizedDescription; return false }
    }

    // MARK: - Groups on this Mac

    static let offDeviceEditRefusal = "This group is off this Mac, so this Mac cannot check it against its lock. Add it back to this Mac, or unlock it, before changing it here."

    private func markLocallyCreated(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        ids.forEach { deviceRules.observeLocalCreation($0) }
        DeviceRuleSelectionStore.save(deviceRules, to: MacLockLedger.shared)
    }

    /// The Mac has no app-wide settings lock, so the group's own change
    /// unlock decides. A group without change protection is already unlocked;
    /// one this Mac cannot resolve counts as locked.
    func canRemoveGroupFromDevice(_ id: UUID) -> Bool {
        let unlocked: Bool
        guard let policy = ruleEditPolicy(id) else { return false }
        if policy.severity == "none" { unlocked = true }
        else if case .unlocked = ruleEditPhase(id) { unlocked = true }
        else { unlocked = false }
        return DeviceRuleRemovalGate.canRemove(groupUnlocked: unlocked)
    }

    /// Set by the setup answer when it could not leave every chosen group off.
    private(set) var deviceSetupNotice: String?

    @discardableResult
    func addGroupToDevice(_ id: UUID) -> Bool {
        guard baseline.blockingGroups.contains(where: { $0.id == id }) else { return false }
        deviceRules.add(id)
        DeviceRuleSelectionStore.save(deviceRules, to: MacLockLedger.shared)
        return publishDesktopPolicy()
    }

    @discardableResult
    func removeGroupFromDevice(_ id: UUID) -> Bool {
        guard baseline.blockingGroups.contains(where: { $0.id == id }) else { return false }
        guard deviceRules.enforces(id) else { return true }
        guard canRemoveGroupFromDevice(id) else {
            errorMessage = DeviceRuleRemovalGate.refusal
            return false
        }
        let previous = deviceRules
        var next = deviceRules
        next.remove(id)
        guard let authorization = deviceRemovalAuthorization(removing: [id], after: next) else {
            errorMessage = DeviceRuleRemovalGate.refusal
            return false
        }
        deviceRules = next
        DeviceRuleSelectionStore.save(deviceRules, to: MacLockLedger.shared)
        guard publishDesktopPolicy(weakeningAuthorizationExpiresAt: authorization.expiresAt, authorizedRuleIDs: [id]) else {
            deviceRules = previous
            DeviceRuleSelectionStore.save(previous, to: MacLockLedger.shared)
            return false
        }
        TamperJournal.shared.record(.groupRemovedFromDevice, detail: "group=\(id.uuidString)")
        return true
    }

    struct DeviceRemovalAuthorization { let expiresAt: Date? }

    /// The filter refuses a weaker policy unless it carries a short
    /// authorization, as group saves and deletes do. Grant one only when the
    /// change is exactly these groups leaving this Mac (each unlocked, unless
    /// this is the setup answer). `expiresAt` is nil when nothing weakens.
    private func deviceRemovalAuthorization(
        removing ids: Set<UUID>,
        after next: DeviceRuleSelection
    ) -> DeviceRemovalAuthorization? {
        guard let existing = lastPublishedPolicy else { return DeviceRemovalAuthorization(expiresAt: nil) }
        let sessions = lockdownSessions.isEmpty ? nil : lockdownSessions
        let candidate = DesktopEnforcementPolicy(blockProfile: DesktopBlockProfile(cloudRules: next.enforced(rules, id: \.id)),
            revision: 1, lockdownSessions: sessions)
        if DesktopPolicyRestrictionEvaluator.canReplace(existing: existing, with: candidate) { return DeviceRemovalAuthorization(expiresAt: nil) }
        if !ids.allSatisfy(canRemoveGroupFromDevice) { return nil }
        // Put the leaving groups back: what remains must be same-or-stronger.
        var comparison = candidate
        comparison.rules.removeAll { ids.contains($0.id) }
        comparison.rules += existing.rules.filter { ids.contains($0.id) }
        guard comparison.lockdownSessions == existing.lockdownSessions,
              DesktopPolicyRestrictionEvaluator.canReplace(existing: existing, with: comparison) else { return nil }
        return DeviceRemovalAuthorization(expiresAt: Date().addingTimeInterval(120))
    }

    /// Only changes what happens to groups this Mac has not seen yet, so it
    /// removes nothing that is enforced now.
    func setAddsNewGroupsToDevice(_ enabled: Bool) {
        deviceRules.addsNewGroups = enabled
        DeviceRuleSelectionStore.save(deviceRules, to: MacLockLedger.shared)
    }

    /// The one-time setup answer. Only groups that are not locked can be
    /// left off by it; a locked group stays on until its own unlock is done.
    @discardableResult
    func completeDeviceRuleSetup(included: Set<UUID>, addsNewGroups: Bool) -> Bool {
        let available = baseline.blockingGroups.map(\.id)
        let previous = deviceRules
        var next = deviceRules
        guard let leftOff = next.completeSetup(available: available, included: included,
                                               addsNewGroups: addsNewGroups, removable: canRemoveGroupFromDevice) else {
            errorMessage = "This Mac's groups were already chosen. Change them in Settings."
            return false
        }
        let kept = Set(available).subtracting(included).subtracting(leftOff)
        // The filter still only accepts a weaker policy that carries an
        // authorization, and every group leaving must be unlocked.
        guard let authorization = deviceRemovalAuthorization(removing: leftOff, after: next) else {
            errorMessage = "Something else in this Mac's policy changed. Sync, then answer again."
            return false
        }
        deviceRules = next
        DeviceRuleSelectionStore.save(deviceRules, to: MacLockLedger.shared)
        guard publishDesktopPolicy(weakeningAuthorizationExpiresAt: authorization.expiresAt, authorizedRuleIDs: leftOff) else {
            deviceRules = previous
            DeviceRuleSelectionStore.save(previous, to: MacLockLedger.shared)
            return false
        }
        deviceSetupNotice = DeviceRuleRemovalGate.keptLockedMessage(
            names: baseline.blockingGroups.filter { kept.contains($0.id) }.map(\.name), device: "Mac")
        TamperJournal.shared.record(.deviceSetupAnswered,
            detail: "left_off=\(leftOff.count) kept_locked=\(kept.count) adds_new=\(addsNewGroups)")
        return true
    }

    func ruleEditPolicy(_ id: UUID) -> DesktopLockdownPolicy? {
        // Use the durable published policy, not the in-progress editor draft.
        lastPublishedPolicy?.rules.first(where: { $0.id == id })?.lockdown ?? desktopRule(for: id)?.lockdown
    }

    func ruleEditPhase(_ id: UUID, now: Date = ClockTamperGuard.shared.conservativeNow()) -> UnlockPhase {
        guard let policy = ruleEditPolicy(id) else { return .idle }
        return ruleEditUnlocks[id]?.phase(for: policy, at: now) ?? .idle
    }

    /// The passage this group's current unlock request asks for: new for each
    /// request, the same for every checkpoint within one.
    func ruleEditPassage(_ id: UUID, now: Date = ClockTamperGuard.shared.conservativeNow()) -> String? {
        guard let policy = ruleEditPolicy(id) else { return nil }
        let seed = DesktopRuleEditUnlock.passageSeed(ruleID: id, unlock: ruleEditUnlocks[id],
            phase: ruleEditPhase(id, now: now), pending: &pendingRuleEditSeeds)
        return DesktopRemovalGate.passage(wordCount: DesktopRuleEditUnlock.configuration(policy).passageWordCount, seed: seed)
    }

    func submitRuleEditPassage(_ id: UUID, typed: String, expectedPolicy: DesktopLockdownPolicy, now: Date = ClockTamperGuard.shared.conservativeNow()) -> Bool {
        guard ledgerAllowsUnlockProgress(), ruleEditPolicy(id) == expectedPolicy,
              let required = ruleEditPassage(id, now: now),
              DesktopRemovalGate.passageMatches(typed, requiredPassage: required) else { return false }
        switch ruleEditPhase(id, now: now) {
        case .idle, .cancelled:
            ruleEditUnlocks[id] = DesktopRuleEditUnlock(policy: expectedPolicy, process: UnlockProcess(startedAt: now),
                passageSeed: pendingRuleEditSeeds.removeValue(forKey: id))
        case .confirmationDue:
            ruleEditUnlocks[id]?.process.confirmedAt.append(now)
        default: return false
        }
        persistRuleEditUnlocks()
        return true
    }

    /// Unlock progress is only recorded in the protected ledger. While it has
    /// fallen back to the editable preferences plist (an unsigned build, no
    /// data-protection keychain), no unlock can start or advance.
    private func ledgerAllowsUnlockProgress() -> Bool {
        guard MacLockLedger.shared.isUsingFallback else { return true }
        errorMessage = "Holdfast cannot reach its protected lock storage on this Mac, so unlocks cannot start or advance right now. Locks stay in force."
        return false
    }

    func cancelRuleEditUnlock(_ id: UUID) {
        ruleEditUnlocks[id] = nil
        pendingRuleEditSeeds[id] = nil
        persistRuleEditUnlocks()
    }

    private func persistRuleEditUnlocks() {
        if let data = try? JSONEncoder().encode(ruleEditUnlocks) {
            retreatUnlockDefaults.set(data, forKey: "lockdown.mac-rule-edits.v1")
        }
        objectWillChange.send()
    }

    func saveRetreat(
        id: UUID? = nil,
        name: String,
        goal: String,
        plannedStart: Date,
        plannedEnd: Date,
        sourceBlockingGroups: [CloudBlockingGroup],
        modificationPolicy: CloudRuleLockdownPreference,
        startImmediately: Bool
    ) {
        // The same rule as iPhone: a Retreat with nothing in it enforces nothing.
        guard !sourceBlockingGroups.isEmpty else {
            errorMessage = "A Retreat must contain at least one Blocking Group."
            return
        }
        do {
            let previous = try store.load()
            var document = previous
            let copyDate = ClockTamperGuard.shared.conservativeNow()
            var authorizedRuleIDs: Set<UUID> = []
            var authorizationExpiresAt: Date?

            var retreat: CloudRetreat
            if let id, let index = document.retreats.firstIndex(where: { $0.id == id }) {
                retreat = document.retreats[index]
                let original = retreat
                let clampedEnd = max(plannedStart.addingTimeInterval(60), plannedEnd)
                let retreatGroups = CloudRetreatGroupVersioning.versionedGroups(
                    from: sourceBlockingGroups,
                    replacing: retreat.currentVersion?.blockingGroups ?? [],
                    at: copyDate
                )
                retreat.name = normalizedName(name, fallback: "Retreat")
                retreat.goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
                retreat.plannedStart = plannedStart
                retreat.plannedEnd = clampedEnd
                retreat.appendVersion(
                    blockingGroups: retreatGroups,
                    modificationPolicy: modificationPolicy,
                    at: copyDate
                )
                if startImmediately { retreat.start(at: copyDate) }
                // Shortening a running Retreat, dropping or loosening one of
                // its groups, or lowering its change policy all release
                // enforcement exactly as ending it early does, so they pass the
                // same gate rather than slipping past it as an ordinary edit.
                // Without this the edit was written to iCloud at once and only
                // the filter's own refusal stood between it and enforcement.
                if CloudRetreatEarlyEndGate.weakensActiveRetreat(
                    original, proposed: retreat,
                    activityGroups: document.activityGroups,
                    appDefault: retreatAppDefaultPolicy
                ) {
                    let authorized: Bool
                    if case .unlocked = retreatUnlockPhase(for: original.id, now: copyDate) {
                        authorized = true
                    } else {
                        authorized = false
                    }
                    guard CloudRetreatEarlyEndGate.canEndEarly(
                        original,
                        authorizationIsUnlocked: authorized,
                        appDefault: retreatAppDefaultPolicy
                    ) else {
                        errorMessage = "Complete this Retreat\u{2019}s change policy before removing its groups, loosening its protection or shortening it."
                        return
                    }
                    // Only this Retreat's own copies may loosen.
                    authorizedRuleIDs = Set(original.versions.flatMap { $0.blockingGroups.map(\.id) })
                    if CloudRetreatEarlyEndGate.policy(for: original, appDefault: retreatAppDefaultPolicy).requiresAuthorization {
                        authorizationExpiresAt = copyDate.addingTimeInterval(120)
                    }
                }
                document.retreats[index] = retreat
            } else {
                let retreatGroups = CloudRetreatGroupVersioning.versionedGroups(
                    from: sourceBlockingGroups,
                    replacing: [],
                    at: copyDate
                )
                retreat = CloudRetreat(
                    name: normalizedName(name, fallback: "Retreat"),
                    goal: goal.trimmingCharacters(in: .whitespacesAndNewlines),
                    plannedStart: plannedStart,
                    plannedEnd: max(plannedStart.addingTimeInterval(60), plannedEnd),
                    state: .draft,
                    modificationPolicy: modificationPolicy
                )
                retreat.appendVersion(
                    blockingGroups: retreatGroups,
                    modificationPolicy: modificationPolicy,
                    at: copyDate
                )
                if startImmediately {
                    retreat.start(at: copyDate)
                }
                document.retreats.append(retreat)
            }
            document.rebuildLegacyRuleProjection()
            try store.save(document)
            apply(document)
            guard publishDesktopPolicy(
                weakeningAuthorizationExpiresAt: authorizationExpiresAt,
                authorizedRuleIDs: authorizedRuleIDs
            ) else {
                // Never leave a saved document the filter did not take.
                try? store.save(previous)
                apply(previous)
                syncStatus = "Retreat change rejected"
                return
            }
            syncStatus = startImmediately
                ? (retreat.state == .scheduled ? "Retreat scheduled" : "Retreat active")
                : (retreat.state == .draft ? "Retreat draft saved" : "Retreat changes saved")
        } catch {
            syncStatus = "Sync failed"
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func finishRetreat(_ id: UUID, early: Bool = true, now: Date = ClockTamperGuard.shared.conservativeNow()) -> Bool {
        do {
            let original = try store.load()
            var document = original
            guard let index = document.retreats.firstIndex(where: { $0.id == id }) else { return false }
            let retreat = document.retreats[index]
            let policy = CloudRetreatEarlyEndGate.policy(
                for: retreat,
                appDefault: retreatAppDefaultPolicy
            )
            let authorizationIsUnlocked: Bool
            if case .unlocked = retreatUnlockPhase(for: id, now: now) {
                authorizationIsUnlocked = true
            } else {
                authorizationIsUnlocked = false
            }
            if early, !CloudRetreatEarlyEndGate.canEndEarly(
                retreat,
                authorizationIsUnlocked: authorizationIsUnlocked,
                appDefault: retreatAppDefaultPolicy
            ) {
                errorMessage = "Complete this Retreat’s change policy before ending it early."
                return false
            }
            document.retreats[index].finish(early: early, at: now)
            document.rebuildLegacyRuleProjection()
            try store.save(document)
            apply(document)
            let published = publishDesktopPolicy(
                weakeningAuthorizationExpiresAt: early && policy.requiresAuthorization
                    ? now.addingTimeInterval(120)
                    : nil,
                // Ending passed this Mac's Retreat gate, so its groups may go.
                authorizedRuleIDs: Set(retreat.versions.flatMap { $0.blockingGroups.map(\.id) })
            )
            guard published else {
                try? store.save(original)
                apply(original)
                syncStatus = "Retreat end rejected"
                return false
            }
            retreatUnlockProcesses[id] = nil
            saveRetreatUnlockProcesses()
            refreshRetreatLockdowns(now: now)
            syncStatus = "Retreat ended through change policy"
            return true
        } catch let error as SharedInterfaceError {
            syncStatus = "Conflict — reload required"
            errorMessage = error.localizedDescription
            return false
        } catch {
            syncStatus = "Sync failed"
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Copies a finished Retreat into a new draft, as the iPhone does. A draft
    /// enforces nothing until it is started, so this needs no unlock.
    @discardableResult
    func recreateRetreat(_ id: UUID) -> Bool {
        do {
            var document = try store.load()
            guard let source = document.retreats.first(where: { $0.id == id }),
                  source.state == .completed || source.state == .endedEarly else {
                errorMessage = "Only a finished Retreat can be recreated."
                return false
            }
            document.retreats.append(source.recreatedDraft())
            document.rebuildLegacyRuleProjection()
            try store.save(document)
            apply(document)
            syncStatus = "Retreat recreated as draft"
            return publishDesktopPolicy()
        } catch let error as SharedInterfaceError {
            syncStatus = "Conflict — reload required"
            errorMessage = error.localizedDescription
            return false
        } catch {
            syncStatus = "Sync failed"
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Retreat change policy

    func retreatChangePolicy(for id: UUID) -> CloudRetreatChangePolicy? {
        guard let retreat = retreats.first(where: { $0.id == id }) else { return nil }
        return CloudRetreatEarlyEndGate.policy(for: retreat, appDefault: retreatAppDefaultPolicy)
    }

    func retreatUnlockPhase(for id: UUID, now: Date = ClockTamperGuard.shared.conservativeNow()) -> UnlockPhase {
        guard let policy = retreatChangePolicy(for: id) else { return .idle }
        let ceiling = retreats.first(where: { $0.id == id })?.plannedEnd
        return Lockdown.phase(of: retreatUnlockProcesses[id],
            configuration: policy.lockdownConfiguration(endingNoLaterThan: ceiling), at: now)
    }

    func refreshRetreatLockdowns(now: Date = ClockTamperGuard.shared.conservativeNow()) {
        let knownIDs = Set(retreats.filter { $0.state == .active }.map(\.id))
        retreatUnlockProcesses = retreatUnlockProcesses.filter { knownIDs.contains($0.key) }
        var phases: [UUID: UnlockPhase] = [:]
        for retreat in retreats where retreat.state == .active {
            let phase = retreatUnlockPhase(for: retreat.id, now: now)
            switch phase {
            case .cancelled, .idle:
                retreatUnlockProcesses[retreat.id] = nil
                phases[retreat.id] = .idle
            default:
                phases[retreat.id] = phase
            }
        }
        retreatUnlockPhases = phases
        saveRetreatUnlockProcesses()
    }

    func startRetreatUnlock(_ id: UUID, now: Date = ClockTamperGuard.shared.conservativeNow()) {
        guard ledgerAllowsUnlockProgress(), let policy = retreatChangePolicy(for: id),
              policy.requiresAuthorization,
              retreatUnlockPhase(for: id, now: now).isIdleOrCancelled
        else { return }
        retreatUnlockProcesses[id] = UnlockProcess(startedAt: now)
        saveRetreatUnlockProcesses()
        refreshRetreatLockdowns(now: now)
    }

    func confirmRetreatUnlock(_ id: UUID, now: Date = ClockTamperGuard.shared.conservativeNow()) {
        guard ledgerAllowsUnlockProgress() else { return }
        guard var process = retreatUnlockProcesses[id],
              case .confirmationDue = retreatUnlockPhase(for: id, now: now) else {
            errorMessage = "This Retreat confirmation is not due yet, or its deadline has passed."
            refreshRetreatLockdowns(now: now)
            return
        }
        process.confirmedAt.append(now)
        retreatUnlockProcesses[id] = process
        saveRetreatUnlockProcesses()
        refreshRetreatLockdowns(now: now)
    }

    func cancelRetreatUnlock(_ id: UUID) {
        retreatUnlockProcesses[id] = nil
        saveRetreatUnlockProcesses()
        refreshRetreatLockdowns()
    }

    private var retreatAppDefaultPolicy: CloudRuleLockdownPreference {
        CloudAppDefaultRetention.retreatPolicy(in: MacLockLedger.shared, fallback: appliedAppDefault)
    }

    /// Unlock progress lives in the protected ledger, not the app-group plist,
    /// so it cannot be backdated by editing a preferences file.
    private var retreatUnlockDefaults: any KeyValueLedger {
        MacLockLedger.shared
    }

    private var retreatUnlockKey: String { "lockdown.retreat-unlocks.v1" }

    private func loadRetreatUnlockProcesses() -> [UUID: UnlockProcess] {
        guard let data = retreatUnlockDefaults.data(forKey: retreatUnlockKey),
              let value = try? JSONDecoder().decode([UUID: UnlockProcess].self, from: data)
        else { return [:] }
        return value
    }

    private func saveRetreatUnlockProcesses() {
        if retreatUnlockProcesses.isEmpty {
            retreatUnlockDefaults.removeObject(forKey: retreatUnlockKey)
        } else {
            retreatUnlockDefaults.set(
                try? JSONEncoder().encode(retreatUnlockProcesses),
                forKey: retreatUnlockKey
            )
        }
    }

    private func apply(_ source: CloudPreferencesDocument) {
        var document = source
        document.migrateLegacyRulesIfNeeded()
        document.migrateBlockingGroupOwnership()
        document.rebuildLegacyRuleProjection()
        activityGroups = document.activityGroups.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        baseline = document.baseline
        appliedAppDefault = document.effectiveAppDefault
        hallPassSettings = document.effectiveHallPasses
        peekSettings = document.effectivePeeks
        retreats = document.retreats.sorted { $0.modifiedAt > $1.modifiedAt }
        timeWindowTemplates = document.timeWindowTemplates.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        rules = document.rules.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        // After `rules`, so a new group's own lock is known when deciding
        // whether "don't add new groups" may leave it off.
        if deviceRules.observe(baseline.blockingGroups.map(\.id), removable: canRemoveGroupFromDevice) {
            DeviceRuleSelectionStore.save(deviceRules, to: MacLockLedger.shared)
        }
    }

    private func normalizedName(_ value: String, fallback: String) -> String {
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? fallback : result
    }

    func installDesktopEnforcement() {
        publishDesktopPolicy()
        guard errorMessage == nil else { return }
        enforcement.install()
    }

    enum CancelEnableOutcome: Equatable {
        case cancelled
        /// The filter has enforced on this Mac before, so backing out of a
        /// re-activation is an ordinary disable and needs its passage.
        case needsPassage(DesktopBlockingDisableChallenge)
        case unavailable
    }

    /// Backs out of an activation. Free only for a first activation that never
    /// ran (`DesktopEnforcementActionGate.cancelEnable`); otherwise it returns
    /// the same passage challenge as "Disable blocking".
    func cancelDesktopEnable(now: Date = Date()) -> CancelEnableOutcome {
        switch DesktopEnforcementActionGate.cancelEnable(in: enforcement.actionGateState) {
        case .unavailable:
            return .unavailable
        case .requiresPassage:
            return .needsPassage(makeDesktopBlockingDisableChallenge(now: now))
        case .immediate:
            enforcement.disableBlockingForSafety(trigger: "cancel-first-enable")
            mirrorTamperJournal()
            return .cancelled
        }
    }

    /// Repeats a disable whose preference write failed. Only offered, and only
    /// accepted, while blocking is already disabled, so it never turns an
    /// enforcing filter off.
    @discardableResult
    func retryDesktopDisable() -> Bool {
        guard DesktopEnforcementActionGate.offers(.retryDisable, in: enforcement.actionGateState) else { return false }
        enforcement.disableBlockingForSafety(trigger: "retry-disable")
        return true
    }

    func resetDesktopEnforcementWithoutRestart() {
        enforcement.resetEnforcementWithoutRestart()
    }

    func openNetworkExtensionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"),
           NSWorkspace.shared.open(url) { return }
        NSWorkspace.shared.open(
            URL(fileURLWithPath: "/System/Applications/System Settings.app")
        )
    }

    /// Creates the offline challenge for settings and diagnostic-error recovery.
    /// Low-level uncertain preference writes and bounded smoke-test cleanup
    /// retain their independent safety removal path.
    func makeDesktopBlockingDisableChallenge(
        now: Date = Date(),
        id: UUID = UUID()
    ) -> DesktopBlockingDisableChallenge {
        let policy = lastPublishedPolicy ?? .empty
        let challenge = DesktopBlockingDisableGate.makeChallenge(
            for: policy, hold: commitmentHold(at: now),
            priorUses: DesktopDisablePassageGrowth.priorUses(ledger: MacLockLedger.shared,
                                                             at: ClockTamperGuard.shared.conservativeNow(wall: now)),
            at: now, id: id)
        let wordCount = challenge.requiredPassage.split(separator: " ").count
        let expiresMilliseconds = Int(challenge.expiresAt.timeIntervalSince1970 * 1_000)
        blockingDisableLogger.notice(
            "blocking_disable_challenge_issued id=\(challenge.id.uuidString, privacy: .public) revision=\(challenge.policyRevision, privacy: .public) words=\(wordCount, privacy: .public) expires_ms=\(expiresMilliseconds, privacy: .public)"
        )
        return challenge
    }

    @discardableResult
    func disableDesktopBlocking(
        challenge: DesktopBlockingDisableChallenge,
        passage: String,
        now: Date = Date()
    ) -> DesktopBlockingDisableGate.Validation {
        let currentPolicy = lastPublishedPolicy ?? .empty
        let validation = DesktopBlockingDisableGate.validate(
            typedPassage: passage,
            challenge: challenge,
            currentPolicy: currentPolicy,
            at: now
        )
        guard validation == .authorized else {
            blockingDisableLogger.error(
                "blocking_disable_challenge_rejected id=\(challenge.id.uuidString, privacy: .public) reason=\(validation.rawValue, privacy: .public) challenge_revision=\(challenge.policyRevision, privacy: .public) current_revision=\(currentPolicy.revision, privacy: .public)"
            )
            return validation
        }

        blockingDisableLogger.notice(
            "blocking_disable_challenge_accepted id=\(challenge.id.uuidString, privacy: .public) revision=\(challenge.policyRevision, privacy: .public) action=disable"
        )
        // Kept as the always-available fallback, but never silent: each use is
        // counted in bypass history with whether the filter was misbehaving.
        // While something with a wait holds this Mac it is a pause that
        // re-arms on its own; the stricter of the mode shown with the passage
        // and the mode right now applies.
        let recoveryWarningLive = enforcement.recoveryWarning != nil || enforcement.deliveryError != nil
        let mode: DesktopBlockingDisableGate.Mode
        switch (challenge.mode, DesktopBlockingDisableGate.mode(for: commitmentHold(at: now))) {
        case (.persistent, .persistent): mode = .persistent
        case let (.timeBoxed(a), .timeBoxed(b)): mode = .timeBoxed(min(a, b))
        case let (.timeBoxed(a), .persistent), let (.persistent, .timeBoxed(a)): mode = .timeBoxed(a)
        }
        let pauseMinutes: Int? = { if case let .timeBoxed(duration) = mode { return Int((duration / 60).rounded()) }; return nil }()
        BypassHistoryStore.record(
            [BypassEvent.emergencyDisable(
                at: now, recoveryWarningLive: recoveryWarningLive, minutes: pauseMinutes ?? 1,
                label: pauseMinutes.map { "All web blocks (paused \($0) min with passage\(recoveryWarningLive ? " during a filter warning" : ""))" })],
            defaults: .standard,
            at: now
        )
        DesktopDiagnosticTrace.record(
            component: "enforcement",
            event: "emergency_disable_recorded",
            fields: ["recovery_warning_live": recoveryWarningLive, "pause_minutes": pauseMinutes ?? 0]
        )
        TamperJournal.shared.record(
            pauseMinutes == nil ? .emergencyDisable : .temporaryDisable,
            detail: (recoveryWarningLive ? "filter warning was live" : "filter was healthy")
                + (pauseMinutes.map { "; re-arms in \($0) min" } ?? ""),
            at: now
        )
        mirrorTamperJournal()
        if case let .timeBoxed(duration) = mode {
            DesktopDisablePassageGrowth.recordUse(ledger: MacLockLedger.shared,
                                                  at: ClockTamperGuard.shared.conservativeNow(wall: now))
            enforcement.pauseBlockingWithPassage(for: duration)
        } else {
            enforcement.disableBlockingImmediately(trigger: MacEnforcementController.passageDisableTrigger)
        }
        return .authorized
    }

    // MARK: - What holds this Mac

    /// Retreats running now, by trusted time, with their change policies.
    private func runningRetreatPolicies(at now: Date) -> [CloudRetreatChangePolicy] {
        let trusted = min(now, CloudTrustedTime.now())
        return retreats.filter { $0.state == .active && $0.isActive(at: trusted) }
            .map { CloudRetreatEarlyEndGate.policy(for: $0, appDefault: retreatAppDefaultPolicy) }
    }

    /// Locked groups and lockdown sessions in the published policy, plus
    /// running Retreats. Decides the passage disable's mode and whether
    /// removal is immediate or delayed.
    func commitmentHold(at now: Date = ClockTamperGuard.shared.conservativeNow()) -> DesktopCommitmentHold {
        var policy = lastPublishedPolicy ?? .empty
        // Sessions still running here count even before the next publish.
        if policy.lockdownSessions == nil, !lockdownSessions.isEmpty { policy.lockdownSessions = lockdownSessions }
        return DesktopCommitmentHold.current(policy: policy, runningRetreats: runningRetreatPolicies(at: now), at: now)
    }

    /// The controller's state plus what only the model knows (locks, health,
    /// a pending removal). The single input the shared screens and the native
    /// window use to decide which enforcement actions to offer and accept.
    var enforcementActionState: DesktopEnforcementActionGate.State {
        var state = enforcement.actionGateState
        state.isLocked = commitmentHold().isLocked
        state.filterUnhealthy = enforcement.recoveryWarning != nil || enforcement.deliveryError != nil
            || enforcement.activationSafetyRequiresRestart
        switch enforcement.removalState {
        case .waiting: state.removalRequest = .waiting
        case .ready: state.removalRequest = .ready
        case .notRequested, .expired: state.removalRequest = .none
        }
        return state
    }

    /// Starts the delayed removal while something holds this Mac and the
    /// filter is healthy. Terms are the strictest of every lock, lockdown
    /// session and running Retreat. Nothing is torn down; filtering continues.
    @discardableResult
    func beginDesktopEnforcementRemoval(now: Date = Date()) -> Bool {
        guard DesktopEnforcementActionGate.offers(.requestRemoval, in: enforcementActionState) else { return false }
        let terms = DesktopRemovalGate.terms(for: commitmentHold(at: now))
        enforcement.beginRemoval(terms: terms)
        TamperJournal.shared.record(.removalRequested,
            detail: "delayed wait_hours=\(Int(terms.delaySeconds / 3_600)) passage_words=\(terms.passageWordCount)", at: now)
        mirrorTamperJournal()
        return true
    }

    func cancelDesktopEnforcementRemoval() {
        enforcement.cancelRemoval()
    }

    /// Completes a delayed removal whose wait has run, with its passage.
    func completeDesktopEnforcementRemoval(passage: String) -> Bool {
        guard DesktopEnforcementActionGate.offers(.completeRemoval, in: enforcementActionState) else { return false }
        guard enforcement.completeRemoval(passage: passage) else { return false }
        TamperJournal.shared.record(.removalRequested, detail: "completed after the wait")
        mirrorTamperJournal()
        return true
    }

    /// A fresh 80-word passage for the immediate removal path.
    func makeNetworkExtensionRemovalChallenge(now: Date = Date()) -> DesktopNetworkExtensionRemovalChallenge {
        DesktopNetworkExtensionRemovalGate.makeChallenge(at: now)
    }

    /// The immediate removal. Accepted only where the action gate offers it:
    /// nothing is locked, or the filter is unhealthy. In the second case it is
    /// journaled and recorded as a bypass.
    @discardableResult
    func removeDesktopNetworkExtension(
        challenge: DesktopNetworkExtensionRemovalChallenge,
        passage: String,
        now: Date = Date()
    ) -> DesktopNetworkExtensionRemovalGate.Validation {
        let state = enforcementActionState
        guard DesktopEnforcementActionGate.offers(.removeNetworkExtension, in: state) else { return .notAllowed }
        let validation = DesktopNetworkExtensionRemovalGate.validate(typedPassage: passage, challenge: challenge, at: now)
        guard validation == .authorized else { return validation }
        if state.isLocked {
            TamperJournal.shared.record(.removalRequested, detail: "immediate removal while the filter was unhealthy", at: now)
            BypassHistoryStore.record([BypassEvent.emergencyDisable(at: now, recoveryWarningLive: true,
                label: "All web blocks (filter removed during a filter warning)")], defaults: .standard, at: now)
        } else {
            TamperJournal.shared.record(.removalRequested, detail: "immediate removal, nothing locked", at: now)
        }
        mirrorTamperJournal()
        return enforcement.removeNetworkExtension(passage: passage, challenge: challenge, now: now)
    }

    // MARK: - Temporary pauses

    var temporaryAllowanceExpirations: [UUID: Date] {
        let now = Date()
        var values = MacTemporaryPauseStore.activeExpirations(at: now, defaults: MacLockLedger.shared)
        if let status = FilterStatusStore.readResult().status,
           abs(status.updatedAt.timeIntervalSince(now)) < 20 {
            values.merge((status.temporaryAllowanceExpirations ?? [:]).filter { $0.value > now }, uniquingKeysWith: max)
        }
        return values.filter { lockdownExpirations[$0.key] == nil }
    }

    /// The pause currently open for a Blocking Group, if any. A granted pause
    /// still inside its wait is not returned: the group is still blocked.
    func temporaryPause(for ruleID: UUID, at now: Date = Date()) -> RuleTimeAllowance? {
        guard !lockdownSessions.contains(where: { $0.isActive(at: now) && $0.ruleIDs.contains(ruleID) }) else { return nil }
        return MacTemporaryPauseStore.open(for: ruleID, at: now, defaults: MacLockLedger.shared)
    }

    /// The live pause, pending or open. For bookkeeping and cancellation.
    func liveTemporaryPause(for ruleID: UUID, at now: Date = Date()) -> RuleTimeAllowance? {
        guard !lockdownSessions.contains(where: { $0.isActive(at: now) && $0.ruleIDs.contains(ruleID) }) else { return nil }
        return MacTemporaryPauseStore.active(for: ruleID, at: now, defaults: MacLockLedger.shared)
    }

    /// The group's saved wait before temporary access opens.
    func temporaryAccessWaitMinutes(for ruleID: UUID) -> Int {
        desktopRule(for: ruleID)?.lockdown.effectiveTemporaryAccessWaitMinutes ?? 0
    }

    /// A granted pause still inside its wait.
    func pendingTemporaryPause(for ruleID: UUID, at now: Date = Date()) -> RuleTimeAllowance? {
        guard !lockdownSessions.contains(where: { $0.isActive(at: now) && $0.ruleIDs.contains(ruleID) }),
              let pause = MacTemporaryPauseStore.active(for: ruleID, at: now, defaults: MacLockLedger.shared),
              pause.isPending(at: now) else { return nil }
        return pause
    }

    /// When a pending pause this app published reaches its opening, publish
    /// again: the opened pause then goes out as `pausedUntil`, which is what an
    /// older installed filter needs to open it (a current filter has already
    /// opened it from the pending window by itself), and the shared record is
    /// rewritten as an ordinary pause for older iPhone/Mac builds. Driven by
    /// the 5-second timer, so it needs this app running; until then an older
    /// filter keeps blocking (late, never early). The app's own pause store is
    /// the source, so a pending pause the published policy never carried
    /// still opens here (see `openedPausesNeedingPublication`).
    private func publishOpenedPendingPauses(at now: Date = Date()) {
        guard let published = lastPublishedPolicy else { return }
        let due = MacTemporaryPauseStore.openedPausesNeedingPublication(
            stored: MacTemporaryPauseStore.load(defaults: MacLockLedger.shared),
            published: published.rules, at: now)
        guard !due.isEmpty else { return }
        publishDesktopPolicy()
        let replica = temporaryAccessCloudStore.load()
        for id in due where MacTemporaryPauseStore.open(for: id, at: now, defaults: MacLockLedger.shared) != nil
            && replica.ownEntryIsLatestPending(rule: id, device: temporaryAccessCloudStore.deviceID) {
            publishTemporaryAccessSpend(for: id, at: now)
        }
        objectWillChange.send()
    }

    func availablePauseDurations(
        for ruleID: UUID,
        at now: Date = Date()
    ) -> [TemporaryAccessDuration] {
        guard let rule = desktopRule(for: ruleID) else { return [] }
        return MacTemporaryPauseStore.availableDurations(
            for: rule, at: now, defaults: MacLockLedger.shared,
            otherDeviceMinutes: otherDeviceAllowanceMinutes(for: ruleID, at: now)
        )
    }

    /// The passage a pause of `duration` needs now. Longer than an hour costs
    /// more (`TimeAllowancePolicy.passageWordCount(oneHour:for:)`).
    func pausePassageWordCount(for ruleID: UUID, duration: TemporaryAccessDuration, at now: Date = Date()) -> Int {
        guard let rule = desktopRule(for: ruleID) else { return 0 }
        return MacTemporaryPauseStore.passageWordCount(
            for: rule, duration: duration, at: now, defaults: MacLockLedger.shared,
            otherDeviceGrants: rule.lockdown.temporaryAllowanceResetDays.map {
                otherDeviceAllowanceGrants(for: ruleID, resetDays: $0, at: now)
            } ?? 0
        )
    }

    /// The passage a pause of an hour or less needs now.
    func pausePassageWordCount(for ruleID: UUID, at now: Date = Date()) -> Int {
        guard let rule = desktopRule(for: ruleID) else { return 0 }
        return MacTemporaryPauseStore.passageWordCount(
            for: rule, at: now, defaults: MacLockLedger.shared,
            otherDeviceGrants: rule.lockdown.temporaryAllowanceResetDays.map {
                otherDeviceAllowanceGrants(for: ruleID, resetDays: $0, at: now)
            } ?? 0
        )
    }

    /// Minutes this person's other devices currently hold against the rule.
    func otherDeviceAllowanceMinutes(for ruleID: UUID, at now: Date = Date()) -> Int {
        temporaryAccessCloudStore.load().additionalCommittedMinutes(
            forRule: ruleID,
            localMinutes: MacTemporaryPauseStore.active(for: ruleID, at: now, defaults: MacLockLedger.shared)?.totalMinutesGranted ?? 0, at: now
        )
    }

    func otherDeviceAllowanceGrants(for ruleID: UUID, resetDays: Int, at now: Date = Date()) -> Int {
        temporaryAccessCloudStore.load().backoffGrants(
            forRule: ruleID, excluding: temporaryAccessCloudStore.deviceID,
            resetDays: resetDays, at: now
        )
    }

    /// Pulls the other devices' spend. An unreachable iCloud simply leaves the
    /// last known replica in place.
    func refreshSharedTemporaryAccess(at now: Date = Date()) {
        let replica = temporaryAccessCloudStore.reconcile(at: now)
        let stored = MacTemporaryPauseStore.load(defaults: MacLockLedger.shared)
        let limits = Dictionary(rules.compactMap { rule -> (UUID, Int)? in
            guard rule.isEnabled, rule.lockdown.allowsTimeExtensions,
                  lockdownExpirations[rule.id] == nil else { return nil }
            return (rule.id, rule.lockdown.effectiveMaximumTemporaryAccessMinutes)
        }, uniquingKeysWith: { first, _ in first })
        let waits = Dictionary(rules.map { ($0.id, $0.lockdown.effectiveTemporaryAccessWaitMinutes) },
                               uniquingKeysWith: { first, _ in first })
        let merged = replica.applyingSharedPauses(to: stored, device: temporaryAccessCloudStore.deviceID,
            maximumMinutes: limits, waitMinutes: waits, at: now)
        if merged != stored {
            MacTemporaryPauseStore.save(merged, defaults: MacLockLedger.shared)
            publishDesktopPolicy()
            objectWillChange.send()
        }
    }

    private static let sharedBrowserPausesKey = "temporary-access.shared-browser-pauses.v1"

    /// Publishes block-page grants to the shared temporary-access record, so
    /// the iPhone opens the same group for the same time. Each grant is
    /// published once; the ids are kept in the protected ledger.
    private func shareBrowserPauses(_ events: [BypassEvent], at now: Date) {
        let ledger = MacLockLedger.shared
        let shared = (ledger.data(forKey: Self.sharedBrowserPausesKey)
            .flatMap { try? JSONDecoder().decode([UUID].self, from: $0) }) ?? []
        let appPauses = MacTemporaryPauseStore.load(defaults: ledger)
            .compactMapValues { $0.isOpen(at: now) || $0.isPending(at: now) ? $0.expiresAt : nil }
        let shares = BrowserPauseSharing.sharesToPublish(
            events: events, alreadyShared: Set(shared), appPauseEnds: appPauses, at: now)
        guard !shares.isEmpty else { return }
        for share in shares {
            let history = TemporaryAllowanceBackoff.history(for: share.ruleID, defaults: ledger)
            temporaryAccessCloudStore.record(
                rule: share.ruleID,
                minutesGranted: share.minutesGranted,
                pauseEndsAt: share.endsAt,
                backoffGrants: history?.grants ?? 0,
                backoffStartedAt: history?.startedAt ?? now,
                at: now
            )
            DesktopDiagnosticTrace.record(component: "policy", event: "browser_pause_shared",
                fields: ["minutes": share.minutesGranted])
        }
        // Keep a bounded list: the filter reports at most its recent events.
        let updated = Array((shared + shares.map(\.eventID)).suffix(2_000))
        ledger.set(try? JSONEncoder().encode(updated), forKey: Self.sharedBrowserPausesKey)
    }

    private func publishTemporaryAccessSpend(for ruleID: UUID, at now: Date) {
        let pause = MacTemporaryPauseStore.active(for: ruleID, at: now, defaults: MacLockLedger.shared)
        let history = TemporaryAllowanceBackoff.history(for: ruleID, defaults: MacLockLedger.shared)
        temporaryAccessCloudStore.record(
            rule: ruleID,
            allowance: pause,
            backoffGrants: history?.grants ?? 0,
            backoffStartedAt: history?.startedAt ?? now,
            at: now
        )
    }

    func allowsTemporaryPause(for ruleID: UUID) -> Bool {
        lockdownExpirations[ruleID] == nil && (desktopRule(for: ruleID)?.lockdown.allowsTimeExtensions ?? false)
    }

    func pausePassageExplanation(for ruleID: UUID) -> String {
        TemporaryAllowanceBackoff.description(resetDays: desktopRule(for: ruleID)?.lockdown.temporaryAllowanceResetDays)
    }

    func maximumPauseHours(for ruleID: UUID) -> Int {
        desktopRule(for: ruleID)?.lockdown.maximumTimeExtensionHours ?? 0
    }

    /// Records a pause and republishes, so the filter stops enforcing the rule
    /// until the pause expires. Enforcement resumes on its own: the expiry is
    /// carried in the published policy rather than depending on this app.
    @discardableResult
    func grantTemporaryPause(
        for ruleID: UUID,
        duration: TemporaryAccessDuration,
        verifiedWordCount: Int? = nil,
        intent: BypassEvent.Intent? = nil,
        reflection: String? = nil,
        // A batch request: the longest wait among its groups. It can only
        // lengthen this group's own wait.
        minimumWaitMinutes: Int = 0,
        // Trusted time, so the expiry recorded for a pause granted under a
        // forward-moved clock does not outlast the grant once it is set back.
        at now: Date = ClockTamperGuard.shared.conservativeNow()
    ) -> Bool {
        guard !lockdownSessions.contains(where: { $0.isActive(at: now) && $0.ruleIDs.contains(ruleID) }) else {
            errorMessage = "This group is held by a lockdown. End the lockdown before requesting temporary access."
            return false
        }
        guard let rule = desktopRule(for: ruleID) else {
            errorMessage = "This Blocking Group is no longer part of the published policy."
            return false
        }
        // A pause longer than an hour always proves its longer passage, so no
        // caller can grant one for the price of a short one.
        if rule.lockdown.temporaryAllowanceResetDays != nil || rule.lockdown.temporaryAccessPassageWordCount != nil
            || duration.isLong,
           (verifiedWordCount ?? 0) < pausePassageWordCount(for: ruleID, duration: duration, at: now) {
            errorMessage = "The required passage changed. Reopen temporary access and type the new passage."
            return false
        }
        if let refusal = grantRefusal() {
            errorMessage = refusal
            return false
        }
        let previousPauses = MacTemporaryPauseStore.load(defaults: MacLockLedger.shared)
        let previousBackoff = MacLockLedger.shared.data(forKey: TemporaryAllowanceBackoff.defaultsKey)
        switch MacTemporaryPauseStore.grant(
            duration, for: rule, at: now, defaults: MacLockLedger.shared,
            otherDeviceMinutes: otherDeviceAllowanceMinutes(for: ruleID, at: now),
            minimumWaitMinutes: minimumWaitMinutes
        ) {
        case let .success(allowance):
            guard publishDesktopPolicy() else {
                MacTemporaryPauseStore.save(previousPauses, defaults: MacLockLedger.shared)
                MacLockLedger.shared.set(previousBackoff, forKey: TemporaryAllowanceBackoff.defaultsKey)
                return false
            }
            if !enforcement.isBlockingDisabled, (allowance.opensAt ?? now) <= now, let revision = lastPublishedPolicy?.revision {
                openingPauses[ruleID] = revision
            }
            BypassHistoryStore.record([BypassEvent(id: UUID(), groupID: ruleID, groupName: rule.name,
                grantedAt: now, expiresAt: allowance.expiresAt, grantedMinutes: duration.minutes, source: .app, intent: intent,
                reflection: reflection, opensAt: (allowance.opensAt ?? now) > now ? allowance.opensAt : nil)],
                defaults: .standard, at: now)
            DesktopDiagnosticTrace.record(
                component: "policy",
                event: "temporary_pause_granted",
                fields: ["duration_minutes": duration.minutes]
            )
            publishTemporaryAccessSpend(for: ruleID, at: now)
            objectWillChange.send()
            return true
        case let .failure(error):
            errorMessage = error.message
            return false
        }
    }

    // MARK: Batch temporary access

    /// Where the batch anchors are kept: protected, device-local.
    var temporaryAccessBatchLedger: any KeyValueLedger { MacLockLedger.shared }

    /// The passage a request of `minutes` on this group needs now.
    func temporaryAccessWords(for ruleID: UUID, minutes: Int, at now: Date = Date()) -> Int? {
        let oneHour = pausePassageWordCount(for: ruleID, at: now)
        return oneHour > 0 ? TimeAllowancePolicy.passageWordCount(oneHour: oneHour, forMinutes: minutes) : nil
    }

    /// The saved temporary-access policy as one comparable string, or nil
    /// when the group is not in the published policy.
    func temporaryAccessPolicyFingerprint(for ruleID: UUID) -> String? {
        guard let policy = desktopRule(for: ruleID)?.lockdown else { return nil }
        return [policy.allowsTimeExtensions ? "1" : "0", "\(policy.effectiveTemporaryAccessPassageWordCount)",
                "\(policy.effectiveTemporaryAccessWaitMinutes)", "\(policy.effectiveMaximumTemporaryAccessMinutes)",
                policy.temporaryAllowanceResetDays.map(String.init) ?? "-"].joined(separator: "|")
    }

    /// Minutes left in the group's session maximum, every device counted.
    func temporaryAccessRemainingMinutes(for ruleID: UUID, at now: Date = Date()) -> Int {
        guard let rule = desktopRule(for: ruleID) else { return 0 }
        return MacTemporaryPauseStore.remainingMinutes(for: rule, at: now, defaults: MacLockLedger.shared,
            otherDeviceMinutes: otherDeviceAllowanceMinutes(for: ruleID, at: now))
    }

    /// The Mac has no monitor budget.
    func temporaryAccessMonitorRefusal(adding count: Int) -> String? { nil }

    /// Adds a group to an access already open on another group, until
    /// `until` (that access's end) or the group's own session limit,
    /// whichever is first. No passage: the host has checked the group is
    /// strictly weaker than the anchor. Every gate a single request has
    /// still applies here, and the grant is recorded like any other (session
    /// spend, backoff, shared ledger, bypass history).
    func grantBatchAddOn(
        for ruleID: UUID,
        until: Date,
        anchorName: String,
        at now: Date = ClockTamperGuard.shared.conservativeNow()
    ) -> RuleTimeAllowance? {
        guard !lockdownSessions.contains(where: { $0.isActive(at: now) && $0.ruleIDs.contains(ruleID) }) else {
            errorMessage = "This group is held by a lockdown."
            return nil
        }
        guard let rule = desktopRule(for: ruleID) else {
            errorMessage = "This Blocking Group is no longer part of the published policy."
            return nil
        }
        if let refusal = grantRefusal() {
            errorMessage = refusal
            return nil
        }
        let previousPauses = MacTemporaryPauseStore.load(defaults: MacLockLedger.shared)
        let previousBackoff = MacLockLedger.shared.data(forKey: TemporaryAllowanceBackoff.defaultsKey)
        switch MacTemporaryPauseStore.grantAddOn(
            until: until, for: rule, at: now, defaults: MacLockLedger.shared,
            otherDeviceMinutes: otherDeviceAllowanceMinutes(for: ruleID, at: now)
        ) {
        case let .success(allowance):
            guard publishDesktopPolicy() else {
                MacTemporaryPauseStore.save(previousPauses, defaults: MacLockLedger.shared)
                MacLockLedger.shared.set(previousBackoff, forKey: TemporaryAllowanceBackoff.defaultsKey)
                return nil
            }
            if !enforcement.isBlockingDisabled, let revision = lastPublishedPolicy?.revision {
                openingPauses[ruleID] = revision
            }
            let minutes = TemporaryAccessBatch.remainingMinutes(until: allowance.expiresAt, now: now)
            BypassHistoryStore.record([BypassEvent(id: UUID(), groupID: ruleID, groupName: rule.name,
                grantedAt: now, expiresAt: allowance.expiresAt, grantedMinutes: minutes, source: .app, intent: nil,
                reflection: "Added to \(anchorName)'s temporary access.")],
                defaults: .standard, at: now)
            DesktopDiagnosticTrace.record(component: "policy", event: "temporary_pause_added_to_batch",
                                          fields: ["duration_minutes": minutes])
            publishTemporaryAccessSpend(for: ruleID, at: now)
            objectWillChange.send()
            return allowance
        case let .failure(error):
            errorMessage = error.message
            return nil
        }
    }

    @discardableResult
    func cancelTemporaryPause(for ruleID: UUID) -> Bool {
        let now = Date()
        // A pause typed on the block page may be open instead of, or under,
        // the app's own; both end.
        let browserPaused = (FilterStatusStore.readResult().status?.browserBypassEvents ?? [])
            .contains { $0.groupID == ruleID && $0.expiresAt > now }
        let hadPause = MacTemporaryPauseStore.cancel(ruleID: ruleID, defaults: MacLockLedger.shared)
        guard hadPause || browserPaused else { return false }
        if browserPaused { MacTemporaryPauseStore.voidBrowserPauses(ruleID: ruleID, at: now, defaults: MacLockLedger.shared) }
        DesktopDiagnosticTrace.record(component: "policy", event: "temporary_pause_cancelled")
        // The minutes stop counting against the other devices; the grant that
        // bought them still cost a passage and keeps counting.
        let history = TemporaryAllowanceBackoff.history(for: ruleID, defaults: MacLockLedger.shared)
        temporaryAccessCloudStore.releasePause(
            rule: ruleID,
            backoffGrants: history?.grants ?? 0,
            backoffStartedAt: history?.startedAt ?? Date()
        )
        publishDesktopPolicy()
        objectWillChange.send()
        return true
    }

    /// Drops records that have run out and republishes, so the session maximum
    /// resets and the policy stops carrying a spent pause.
    private func pruneExpiredTemporaryPauses(at now: Date = Date()) {
        guard MacTemporaryPauseStore.pruneExpired(at: now, defaults: MacLockLedger.shared) > 0 else { return }
        publishDesktopPolicy()
    }

    private func desktopRule(for ruleID: UUID) -> DesktopEnforcementRule? {
        DesktopBlockProfile(cloudRules: rules).rules.first { $0.id == ruleID }
    }

    /// A full interpretable snapshot of this Mac's state, including what the
    /// filter itself reports rather than only what this app believes.
    func makeDiagnosticReport(
        redaction: HoldfastDiagnosticRedaction,
        now: Date = Date()
    ) -> HoldfastDiagnosticReport {
        MacDiagnosticsReport.build(
            document: CloudPreferencesDocument(
                rules: rules,
                activityGroups: activityGroups,
                baseline: baseline,
                retreats: retreats,
                timeWindowTemplates: timeWindowTemplates
            ),
            syncStatus: syncStatus,
            enforcementStatus: enforcement.status,
            enforcementHealth: enforcementHealth,
            filterStatus: FilterStatusStore.readResult().status,
            publishedRevision: UInt64(max(0, UserDefaults.standard.integer(forKey: desktopRevisionKey))),
            isBlockingDisabled: enforcement.isBlockingDisabled,
            removalState: enforcement.removalState,
            deliveryError: enforcement.deliveryError,
            recoveryWarning: enforcement.recoveryWarning,
            filterHandoffHold: enforcement.filterHandoffHold,
            filterHandoffNotice: enforcement.filterHandoffNotice,
            activationSafetyRequiresRestart: enforcement.activationSafetyRequiresRestart,
            activationSafetyReason: enforcement.activationSafetyReason,
            retreatUnlockPhases: retreatUnlockPhases,
            traceEvents: MacDiagnosticsReport.recentTraceEvents(),
            redaction: redaction,
            now: now
        )
    }

    /// Writes the report beside a readable rendering of itself. The text file is
    /// what a person opens; the JSON is what a diff or a script reads.
    func writeDiagnosticReport(
        _ report: HoldfastDiagnosticReport,
        to directory: URL
    ) throws -> [URL] {
        let textURL = directory.appendingPathComponent("\(report.suggestedFileName).txt")
        let jsonURL = directory.appendingPathComponent("\(report.suggestedFileName).json")
        try Data(report.renderedText().utf8).write(to: textURL, options: .atomic)
        try report.jsonData().write(to: jsonURL, options: .atomic)
        return [textURL, jsonURL]
    }

    private var tamperJournalMirrored = false
    private var lastMirroredTamperEventID: UUID?

    /// Locked rules whose weakening arrived without this Mac's unlock and is
    /// waiting out the rule's delay. Shown so a held change is never silent.
    @Published private(set) var heldWeakenings: [RemoteWeakeningHold.HeldWeakening] = []
    private static let weakeningHoldsKey = "desktop-enforcement.weakening-holds.v1"

    private func loadWeakeningHolds() -> [UUID: Date] {
        MacLockLedger.shared.data(forKey: Self.weakeningHoldsKey)
            .flatMap { try? JSONDecoder().decode([UUID: Date].self, from: $0) } ?? [:]
    }

    private func saveWeakeningHolds(_ holds: [UUID: Date]) {
        guard holds != loadWeakeningHolds() else { return }
        if holds.isEmpty {
            MacLockLedger.shared.removeObject(forKey: Self.weakeningHoldsKey)
        } else {
            MacLockLedger.shared.set(try? JSONEncoder().encode(holds), forKey: Self.weakeningHoldsKey)
        }
    }

    /// Rules whose weakening is legitimate without a hold: ones this Mac has
    /// unlocked, and groups of a Retreat that reached its planned end.
    private func weakeningHoldExemptions(now: Date = ClockTamperGuard.shared.conservativeNow()) -> Set<UUID> {
        var exempt = Set<UUID>()
        for id in lastPublishedPolicy?.rules.map(\.id) ?? [] {
            if case .unlocked = ruleEditPhase(id) { exempt.insert(id) }
        }
        // Copies held only by Retreats past their planned end at trusted time
        // (never a group the Baseline or a running Retreat also holds).
        let document = CloudPreferencesDocument(activityGroups: activityGroups, baseline: baseline, retreats: retreats)
        exempt.formUnion(CloudPreferencesDocument.ruleIDsReleasedByFinishedRetreats(
            current: document, proposed: document, trustedNow: now))
        return exempt
    }

    /// Mirrors newly recorded app-side events (emergency disable, removal
    /// request) without waiting for the next health poll.
    private func mirrorTamperJournal() {
        TamperJournalCloudMirror.publish(TamperJournal.shared.events())
    }

    func refreshEnforcementHealth() {
        let now = Date()
        let published = UInt64(max(0, UserDefaults.standard.integer(forKey: desktopRevisionKey)))
        let readResult = FilterStatusStore.readResult()
        let supportsBypassHistory = readResult.status?.browserBypassEvents != nil
        if browserBypassRecordingAvailable != supportsBypassHistory {
            browserBypassRecordingAvailable = supportsBypassHistory
        }
        if let events = readResult.status?.browserBypassEvents, events != lastImportedBrowserBypasses,
           BypassHistoryStore.record(events, defaults: .standard) {
            lastImportedBrowserBypasses = events
        }
        if let events = readResult.status?.browserBypassEvents {
            shareBrowserPauses(events, at: now)
        }
        // Fold the filter's own tamper observations into the journal, then keep
        // the iCloud copy current so the iPhone (and an accountability
        // partner) can see them.
        let filterTamperEvents = readResult.status?.tamperEvents ?? []
        // Also republish when this process recorded something itself (the
        // controller journals every passage-free disable).
        let newestTamperEventID = TamperJournal.shared.events().last?.id
        if TamperJournal.shared.merge(filterTamperEvents) || !tamperJournalMirrored
            || newestTamperEventID != lastMirroredTamperEventID {
            tamperJournalMirrored = true
            lastMirroredTamperEventID = TamperJournal.shared.events().last?.id
            TamperJournalCloudMirror.publish(TamperJournal.shared.events())
        }
        logStatusReadTransition(readResult)
        let filterStatus = readResult.status
        enforcementHealth = FilterEnforcementSummary.health(
            published: published > 0 ? published : nil,
            status: filterStatus,
            now: now,
            publishedAt: firstUnconfirmedPublishAt
        )
        if let reported = filterStatus?.revision, reported >= published { firstUnconfirmedPublishAt = nil }
        noteOlderApp(filterStatus, now: now)
        let helper = BlockPageHelperStatus.problem(BlockPageHelperStatus.current())
        if helperProblem != helper { helperProblem = helper }
        settleUnconfirmedPasses(filterStatus, now: now)
        enforcement.recoverFilterLeftOff(heartbeatIsFresh: filterStatus.map {
            abs(now.timeIntervalSince($0.updatedAt)) <= FilterEnforcementSummary.staleAfter } ?? false)
        // A kept previous (or newer) filter is shown as running only while its
        // own heartbeat says so.
        enforcement.observeFilterHeartbeat(filterStatus, now: now)
        logHealthTransition(
            enforcementHealth,
            published: published > 0 ? published : nil,
            status: filterStatus
        )
        // `behind` means the filter is enforcing an older policy than the one
        // this app published, so re-send it. Detecting the condition and then
        // waiting for the user to notice the banner is what let revision 199
        // stay in force for sixteen minutes. The controller throttles this.
        // Missing/delayed telemetry is not proof of an outage: macOS can suspend
        // an idle provider. Warn without mutating preferences; the user can
        // deliberately recover via the offline passage if browsing is affected.
        switch enforcementHealth {
        case .behind, .noPolicy:
            // `noPolicy` with nothing published yet is a first install; the
            // controller sends a policy only once it holds one (revision > 0).
            notReportingSince = nil
            applyingSince = nil
            applyingSessionID = nil
            enforcement.redeliverPolicy()
        case .stale:
            notReportingSince = nil
            applyingSince = nil
            applyingSessionID = nil
            let staleAction = MacFilterStartupWatchdog.staleHeartbeatAction(
                isBlockingDisabled: enforcement.isBlockingDisabled,
                startupTransitionInProgress: enforcement.isProviderStartupTransitionInProgress
            )
            diagnosticsLogger.notice(
                "filter_health_recovery state=stale action=\(staleAction.rawValue, privacy: .public) reason=idle-provider-suspension-possible transition=\(self.enforcement.isProviderStartupTransitionInProgress, privacy: .public) blockingDisabled=\(self.enforcement.isBlockingDisabled, privacy: .public)"
            )
        case .notReporting:
            applyingSince = nil
            applyingSessionID = nil
            if enforcement.isProviderStartupTransitionInProgress {
                notReportingSince = nil
                diagnosticsLogger.notice(
                    "filter_health_recovery state=not-reporting action=defer-to-startup-watchdog transition=true"
                )
                break
            }
            if notReportingSince == nil { notReportingSince = now }
            guard !enforcement.isBlockingDisabled,
                  let notReportingSince,
                  now.timeIntervalSince(notReportingSince)
                    >= MacFilterStartupWatchdog.readinessDeadline else { break }
            enforcement.reportRecoveryWarning(
                trigger: "provider-not-reporting",
                message: "Filter status is unavailable. Blocking has not been paused. If browsing is affected, disable all web blocks with the confirmation passage."
            )
        case .applying:
            // A fresh provider explicitly reports this while it is releasing
            // inherited rules and establishing complete retry guards. Restarting
            // it here would prolong the same handoff we are waiting to finish,
            // but a provider may also remain wedged in this state forever.
            notReportingSince = nil
            if enforcement.isProviderStartupTransitionInProgress {
                diagnosticsLogger.notice(
                    "filter_health_recovery state=applying action=defer-to-startup-watchdog transition=true"
                )
                break
            }
            let sessionID = filterStatus?.diagnostics?.sessionID ?? "unknown"
            if applyingSessionID != sessionID {
                applyingSessionID = sessionID
                applyingSince = now
            }
            guard !enforcement.isBlockingDisabled,
                  let applyingSince,
                  now.timeIntervalSince(applyingSince)
                    >= MacFilterStartupWatchdog.readinessDeadline else { break }
            enforcement.reportRecoveryWarning(
                trigger: "provider-applying-timeout",
                message: "The filter is still applying its rules. If browsing is affected, disable all web blocks with the confirmation passage."
            )
        case .catchingUp:
            // The filter restarts to read a new policy; give it the grace
            // before treating it as behind (no redelivery, no warning).
            notReportingSince = nil
            applyingSince = nil
            applyingSessionID = nil
        case .idle, .enforcing, .limited:
            notReportingSince = nil
            applyingSince = nil
            applyingSessionID = nil
            enforcement.noteDeliveryUpToDate()
            enforcement.clearRecoveryWarning(trigger: "provider-not-reporting")
            enforcement.clearRecoveryWarning(trigger: "provider-applying-timeout")
        }
        if filterStatus?.diagnostics?.dropPressureWarningActive == true {
            enforcement.reportRecoveryWarning(
                trigger: "unidentified-drop-pressure",
                message: "The filter detected unusually frequent unidentified connection blocks. Review diagnostics, or disable all web blocks with the confirmation passage if browsing is affected."
            )
        } else {
            enforcement.clearRecoveryWarning(trigger: "unidentified-drop-pressure")
        }
    }

    private func logStatusReadTransition(_ result: FilterStatusReadResult) {
        let category: String
        switch result {
        case .available: category = "available"
        case .missing: category = "missing"
        case .unreadable: category = "unreadable"
        case .corrupt: category = "corrupt"
        case .unsupportedDiagnosticsSchema: category = "unsupported-diagnostics-schema"
        }
        let signature: String
        switch result {
        case let .available(status):
            signature = [
                category,
                String(status.revision),
                status.diagnostics?.sessionID ?? "legacy",
                status.diagnostics?.providerBuild ?? "unknown",
                String(status.diagnostics?.failOpenActive ?? false)
            ].joined(separator: "|")
        case .missing, .corrupt:
            signature = category
        case let .unreadable(domain, code):
            signature = "\(category)|\(domain)|\(code)"
        case let .unsupportedDiagnosticsSchema(status, schema):
            signature = "\(category)|\(status.revision)|\(schema)"
        }
        guard signature != lastStatusReadSignature else { return }
        lastStatusReadSignature = signature

        switch result {
        case let .available(status):
            let session = status.diagnostics?.sessionID ?? "legacy"
            let build = status.diagnostics?.providerBuild ?? "unknown"
            let heartbeat = status.diagnostics?.heartbeatSequence ?? 0
            let settingsReady = status.macFilterSettings?.isReady ?? false
            let coveredRetryDomains = status.macFilterSettings?.coveredRetryGuardDomainCount ?? 0
            let requiredRetryDomains = status.macFilterSettings?.requiredRetryGuardDomainCount ?? 0
            let correlatedAddresses = status.macFilterSettings?.correlatedAddressCount ?? 0
            diagnosticsLogger.notice(
                "filter_status_read state=available revision=\(status.revision, privacy: .public) session=\(session, privacy: .public) build=\(build, privacy: .public) heartbeat=\(heartbeat, privacy: .public) settings_ready=\(settingsReady, privacy: .public) required_retry_domains=\(requiredRetryDomains, privacy: .public) covered_retry_domains=\(coveredRetryDomains, privacy: .public) correlated_addresses=\(correlatedAddresses, privacy: .public)"
            )
        case .missing:
            diagnosticsLogger.notice("filter_status_read state=missing")
        case let .unreadable(domain, code):
            diagnosticsLogger.error(
                "filter_status_read state=unreadable error_domain=\(domain, privacy: .public) error_code=\(code, privacy: .public)"
            )
        case .corrupt:
            diagnosticsLogger.error("filter_status_read state=corrupt")
        case let .unsupportedDiagnosticsSchema(status, schema):
            diagnosticsLogger.error(
                "filter_status_read state=unsupported_diagnostics_schema schema=\(schema, privacy: .public) revision=\(status.revision, privacy: .public)"
            )
        }
    }

    private func logHealthTransition(
        _ health: FilterEnforcementSummary.Health,
        published: UInt64?,
        status: FilterEnforcementStatus?
    ) {
        let category: String = switch health {
        case .notReporting: "not-reporting"
        case .stale: "stale"
        case .behind: "behind"
        case .catchingUp: "catching-up"
        case .noPolicy: "no-policy"
        case .applying: "applying"
        case .limited: "limited-retry-coverage"
        case .idle: "idle"
        case .enforcing: "enforcing"
        }
        let publishedRevision = published ?? 0
        let enforcedRevision = status?.revision ?? 0
        let session = status?.diagnostics?.sessionID ?? "missing"
        let build = status?.diagnostics?.providerBuild ?? "unknown"
        let heartbeat = status?.diagnostics?.heartbeatSequence ?? 0
        let isFailOpen = status?.diagnostics?.failOpenActive ?? false
        let signature = [
            category,
            String(publishedRevision),
            String(enforcedRevision),
            session,
            build,
            String(isFailOpen)
        ].joined(separator: "|")
        guard signature != lastHealthSignature else { return }
        lastHealthSignature = signature
        diagnosticsLogger.notice(
            "filter_health_changed state=\(category, privacy: .public) published_revision=\(publishedRevision, privacy: .public) enforced_revision=\(enforcedRevision, privacy: .public) session=\(session, privacy: .public) build=\(build, privacy: .public) heartbeat=\(heartbeat, privacy: .public) fail_open=\(isFailOpen, privacy: .public)"
        )
        DesktopDiagnosticTrace.record(
            component: "filter-health",
            event: "health_changed",
            fields: [
                "state": category,
                "published_revision": publishedRevision,
                "enforced_revision": enforcedRevision,
                "provider_session": session,
                "provider_build": build,
                "heartbeat": heartbeat,
                "fail_open": isFailOpen,
                "blocking_disabled": enforcement.isBlockingDisabled,
                "startup_transition": enforcement.isProviderStartupTransitionInProgress
            ]
        )
    }

    // MARK: - Lockdown sessions

    /// Holds the named block lists on for `duration`, ignoring their schedules.
    func startLockdownSession(
        ruleIDs: Set<UUID>,
        duration: TimeInterval,
        lockdown: DesktopLockdownPolicy
    ) {
        guard !ruleIDs.isEmpty, ruleIDs.isSubset(of: Set(rules.map(\.id))), duration.isFinite, duration > 0 else { return }
        var session = DesktopLockdownSessionGate.makeSession(
            ruleIDs: ruleIDs,
            duration: duration,
            lockdown: lockdown,
            at: ClockTamperGuard.shared.conservativeNow()
        )
        session.ruleSnapshots = DesktopBlockProfile(cloudRules: rules).rules.filter { ruleIDs.contains($0.id) }
        guard session.ruleSnapshots?.allSatisfy({ $0.enforcementMode == .fortressAllowList || !$0.domains.isEmpty || !$0.macApplicationIdentifiers.isEmpty }) == true else {
            errorMessage = "One of the selected groups has no websites or Mac applications this device can filter. Add its targets first."
            return
        }
        lockdownSessions.append(session)
        if !publishDesktopPolicy() {
            lockdownSessions.removeAll { $0.id == session.id }
            if let olderAppProblem { errorMessage = "\(olderAppProblem) The lockdown was not started." }
        }
        else { reconcileSharedLockdowns() }
    }

    /// Ends a running session before its time. The passage is checked here, and
    /// the filter independently refuses to shorten a session unless the policy
    /// carries a signed, session-specific authorization — so a policy published without
    /// this call does not end anything.
    func submitLockdownExit(id: UUID, passage: String) -> LockdownExitResult {
        guard let index = lockdownSessions.firstIndex(where: { $0.id == id }) else { return .failed }
        let session = lockdownSessions[index]
        guard DesktopLockdownSessionGate.passageMatches(passage, session: session) else { return .failed }
        guard ledgerAllowsUnlockProgress() else { return .failed }
        let exitKey = MacLockLedger.sessionExitsKey
        let defaults: any KeyValueLedger = MacLockLedger.shared
        var exits = defaults.data(forKey: exitKey).flatMap {
            try? JSONDecoder().decode([UUID: DesktopRuleEditUnlock].self, from: $0)
        } ?? [:]
        let now = ClockTamperGuard.shared.conservativeNow()
        let phase = exits[id]?.phase(for: session.lockdown, at: now) ?? .idle
        switch phase {
        case .idle, .cancelled:
            exits[id] = DesktopRuleEditUnlock(policy: session.lockdown, process: UnlockProcess(startedAt: now))
        case .confirmationDue:
            exits[id]?.process.confirmedAt.append(now)
        case .waiting, .unlocked:
            break
        }
        if session.lockdown.severity != "none",
           let exit = exits[id], case .unlocked = exit.phase(for: session.lockdown, at: now) {
            // All saved waiting/checkpoint requirements have been met.
        } else if session.lockdown.severity != "none" {
            defaults.set(try? JSONEncoder().encode(exits), forKey: exitKey)
            return .recorded
        }
        lockdownSessions.remove(at: index)
        // Authorize this session only, through its original deadline.
        if !publishDesktopPolicy(cancelledLockdownEnds: [id: session.endsAt]) {
            lockdownSessions.insert(session, at: index)
            return .failed
        }
        exits.removeValue(forKey: id)
        defaults.set(try? JSONEncoder().encode(exits), forKey: exitKey)
        do {
            try lockdownCloudStore.recordAuthorizedCancellation(id: id, endsAt: session.endsAt)
            reconcileSharedLockdowns()
        } catch {
            lockdownSyncStatus = "Cancellation sync failed: \(error.localizedDescription)"
            errorMessage = lockdownSyncStatus
        }
        return .ended
    }

    private func reconcileSharedLockdowns() {
        do {
            let now = ClockTamperGuard.shared.conservativeNow()
            let replica = try lockdownCloudStore.reconcile(localSessions: lockdownSessions.map { $0.cloudSession(currentRules: rules) }, at: now)
            let previous = lockdownSessions
            let cancelled = Set(replica.cancellations.keys)
            lockdownSessions.removeAll { cancelled.contains($0.id) }
            let known = Set(lockdownSessions.map(\.id))
            lockdownSessions += replica.active(at: now).filter { !known.contains($0.id) }.map(DesktopLockdownSession.fromCloud)
            let accepted = publishDesktopPolicy(cancelledLockdownEnds: replica.cancellations.mapValues(\.endsAt))
            if !accepted { lockdownSessions = previous }
            let currentTargets = DesktopBlockProfile(cloudRules: rules).rules
            let missingTargets = activeLockdownSessions.contains { session in
                session.ruleSnapshots?.contains { snapshot in
                    let current = currentTargets.first { $0.id == snapshot.id }
                    return snapshot.enforcementMode != .fortressAllowList && snapshot.domains.isEmpty && snapshot.macApplicationIdentifiers.isEmpty
                        && current?.enforcementMode != .fortressAllowList && (current?.domains.isEmpty ?? true) && (current?.macApplicationIdentifiers.isEmpty ?? true)
                } == true
            }
            lockdownSyncStatus = !accepted ? "Shared lockdown received; local policy could not be updated." :
                missingTargets ? "Shared with all devices. Some selected groups have no Mac targets; add them to enforce those groups here." :
                "All devices · iCloud delivery may be delayed. Web enforcement must be enabled on each Mac."
            if let pending = lockdownCloudStore.pendingMessage { lockdownSyncStatus = pending }
        } catch {
            lockdownSyncStatus = "Lockdown sync pending: \(error.localizedDescription)"
        }
    }

    var activeLockdownSessions: [DesktopLockdownSession] {
        let now = ClockTamperGuard.shared.conservativeNow()
        return lockdownSessions.filter { $0.isActive(at: now) }
    }

    var lockdownIntervals: [UUID: [DateInterval]] {
        var result: [UUID: [DateInterval]] = [:]
        for session in activeLockdownSessions {
            for id in session.ruleIDs { result[id, default: []].append(DateInterval(start: session.startedAt, end: session.endsAt)) }
        }
        return result
    }

    var lockdownExpirations: [UUID: Date] {
        lockdownIntervals.compactMapValues { $0.map(\.end).max() }
    }

    private var lockdownDisplayRules: [CloudRulePreference] {
        var known: Set<UUID> = []
        return activeLockdownSessions.flatMap { session in
            session.ruleIDs.compactMap { id -> CloudRulePreference? in
                guard known.insert(id).inserted else { return nil }
                if let current = rules.first(where: { $0.id == id }) { return current }
                guard let snapshot = session.ruleSnapshots?.first(where: { $0.id == id }) else { return nil }
                return CloudRulePreference(id: id, name: snapshot.name, isEnabled: false,
                    enforcementMode: snapshot.enforcementMode.rawValue, windows: [],
                    domains: snapshot.domains.sorted().map { CloudDomainPreference(domain: $0, category: "other", source: "lockdown") },
                    macApplicationIdentifiers: snapshot.macApplicationIdentifiers)
            }
        }
    }

    private func pruneExpiredSessions() {
        let survivors = DesktopLockdownSessionGate.unexpired(lockdownSessions)
        if survivors.count != lockdownSessions.count {
            lockdownSessions = survivors
            publishDesktopPolicy()
        }
    }

    /// Publishes only when the policy actually says something new.
    ///
    /// This used to bump the revision on every call, and `refresh()` is called
    /// on every iCloud key-value change as well as at launch. Because each
    /// publish saves the filter configuration and restarts the provider, an
    /// idle machine repeatedly paid a measured startup interruption — revision
    /// 226 to 239 with no rule edits. Unchanged content must not produce a new
    /// revision.
    @discardableResult
    private func publishDesktopPolicy(
        weakeningAuthorizationExpiresAt: Date? = nil,
        cancelledLockdownEnds: [UUID: Date] = [:],
        authorizedRuleIDs: Set<UUID> = [],
        isRetry: Bool = false
    ) -> Bool {
        // The filter refuses every policy from an app older than itself, so
        // publishing would only count up revisions nothing enforces.
        if let problem = currentOlderAppProblem() {
            if olderAppProblem != problem { olderAppProblem = problem }
            return false
        }
        let defaults = UserDefaults.standard
        // Never number a policy below what the filter already enforces. The
        // filter keeps its accepted policy across restarts and refuses an
        // older revision, so a counter that restarted (preferences reset)
        // would otherwise leave every later change refused.
        let previous = max(
            UInt64(max(0, defaults.integer(forKey: desktopRevisionKey))),
            FilterStatusStore.read()?.revision ?? 0
        )
        // The launch read of the published policy can fail at login for the
        // same reason a write can (no access before the keys are available).
        // Without it, `lastPublishedPolicy` is nil and the weakening hold
        // below is skipped, so wait for the file rather than publish unheld.
        if lastPublishedPolicy == nil, previous > 0 {
            do {
                let persisted = try desktopPolicyStore.loadVerified()
                lastPublishedPolicy = persisted
                if lockdownSessions.isEmpty { lockdownSessions = persisted.lockdownSessions ?? [] }
                enforcement.seedLatestPolicyForLaunch(persisted)
                DesktopDiagnosticTrace.record(
                    component: "policy",
                    event: "policy_baseline_loaded_late",
                    fields: ["revision": persisted.revision]
                )
            } catch where DesktopPolicyFileStore.isTransientReadFailure(error) {
                notePolicyPublishFailure(error, revision: previous &+ 1, stage: "read-baseline", isRetry: isRetry)
                return false
            } catch {
                // Missing or unauthenticated: not transient. Publish as before.
            }
        }
        // `rules` already contains the additive Baseline + active Retreat
        // projection. Normalize that complete profile once before either
        // policy object is created.
        // A pause is part of the published content, so granting or expiring one
        // produces a new revision and the filter picks it up like any other
        // policy change.
        // Groups left off this Mac are not enforced here. Retreat copies and
        // lockdowns carry their own ids and are always enforced.
        // One clock read for every input, so the same state composes to the
        // same policy (see `DesktopPolicyComposer`).
        let now = Date()
        let passes = runningLocalPasses
        var blockProfile = DesktopPolicyComposer.blockProfile(DesktopPolicyComposer.Inputs(
            cloudRules: deviceRules.enforced(rules, id: \.id),
            temporaryPauses: MacTemporaryPauseStore.activeExpirations(at: now, defaults: MacLockLedger.shared),
            temporaryPauseAuthorizationIDs: MacTemporaryPauseStore.activeAuthorizationIDs(at: now, defaults: MacLockLedger.shared),
            pendingTemporaryPauses: MacTemporaryPauseStore.pendingIntervals(at: now, defaults: MacLockLedger.shared),
            // This Mac's hall pass and peek: per-rule fields the filter bounds
            // and enforces by time on its own, never a temporary-access pause.
            localPasses: passes,
            // Give Retreat groups their planned interval, and include Retreats
            // that start soon, so the filter starts and ends them on time.
            scheduledRetreats: CloudPreferencesDocument(
                activityGroups: activityGroups,
                baseline: baseline,
                retreats: retreats
            ).scheduledRetreatRules(),
            baselineIDs: Set(baseline.blockingGroups.map(\.id)),
            browserPausesVoidBefore: MacTemporaryPauseStore.browserPausesVoidBefore(at: now, defaults: MacLockLedger.shared)
        ), now: now)
        publishedLocalPassIDs = Set(passes.map(\.id))
        // A weakening that did not pass this Mac's lock (synced from another
        // device, or an Activity Group edit) waits out the rule's own delay.
        // Only the groups this Mac just authorized are exempt; a local unlock
        // of one group must not release a held change to another.
        if let enforced = lastPublishedPolicy {
            let hold = RemoteWeakeningHold.apply(
                previous: enforced.rules,
                proposed: blockProfile.rules,
                exempt: weakeningHoldExemptions().union(authorizedRuleIDs),
                holds: loadWeakeningHolds(),
                now: ClockTamperGuard.shared.conservativeNow()
            )
            blockProfile.rules = hold.rules
            saveWeakeningHolds(hold.holds)
            if heldWeakenings != hold.held { heldWeakenings = hold.held }
        }
        let cancellation = DesktopPolicyComposer.cancellation(
            previous: lastPublishedPolicy?.lockdownCancellationAuthorization,
            cancelledLockdownEnds: cancelledLockdownEnds,
            now: ClockTamperGuard.shared.conservativeNow()
        )
        let candidate = DesktopPolicyComposer.policy(
            profile: blockProfile,
            revision: previous,
            issuedAt: now,
            weakeningAuthorizationExpiresAt: weakeningAuthorizationExpiresAt,
            lockdownSessions: lockdownSessions,
            cancellation: cancellation
        )
        if let lastPublishedPolicy, candidate.hasSameContent(as: lastPublishedPolicy) {
            // What is on disk already matches: nothing left to retry.
            notePolicyPublishSucceeded(revision: lastPublishedPolicy.revision)
            refreshEnforcementHealth()
            return true
        }

        let revision = previous &+ 1
        var policy = candidate
        policy.revision = revision
        do {
            policy.publisherBuild = DesktopPublisherBuildFloor.currentAppBuild
            try desktopPolicyStore.publish(policy)
            // Do not suppress a retry after a transient file/keychain failure.
            // A policy counts as published only after its durable write succeeds.
            lastPublishedPolicy = policy
            if firstUnconfirmedPublishAt == nil { firstUnconfirmedPublishAt = Date() }
            defaults.set(Int(min(revision, UInt64(Int.max))), forKey: desktopRevisionKey)
            notePolicyPublishSucceeded(revision: revision)
            DesktopDiagnosticTrace.record(
                component: "policy",
                event: "policy_published",
                fields: [
                    "revision": revision,
                    "rule_count": policy.rules.count,
                    "lockdown_session_count": policy.lockdownSessions?.count ?? 0,
                    "weakening_authorized": weakeningAuthorizationExpiresAt != nil
                ]
            )
            enforcement.updatePolicy(policy)
            refreshEnforcementHealth()
            scheduleCatchUpHealthChecks()
            return true
        } catch {
            notePolicyPublishFailure(error, revision: revision, stage: "write", isRetry: isRetry)
            return false
        }
    }

    /// The 5-second status poll alone could leave "Applying new rules…" up
    /// for most of the grace; look again shortly after a publish, and once
    /// just past the grace so a filter that never caught up reads as behind.
    private func scheduleCatchUpHealthChecks() {
        for delay in [0.3, 0.8, 1.5, 2.5, 4.0, FilterEnforcementSummary.catchUpGrace + 0.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.refreshEnforcementHealth()
            }
        }
    }

    private func notePolicyPublishFailure(_ error: Error, revision: UInt64, stage: String, isRetry: Bool) {
        let nsError = error as NSError
        let delay = publishRetrier.noteFailure(revision: revision) { [weak self] in
            guard let self else { return }
            self.publishDesktopPolicy(isRetry: true)
        }
        DesktopDiagnosticTrace.record(
            component: "policy",
            event: "policy_publish_failed",
            fields: [
                "revision": revision,
                "stage": stage,
                "error_domain": nsError.domain,
                "error_code": nsError.code,
                "consecutive_failures": publishRetrier.consecutiveFailures,
                "retry_in_s": Int(delay),
                "is_retry": isRetry
            ]
        )
        // A retry the user did not start must not raise an alert every minute;
        // a lasting failure is shown as an enforcement problem instead.
        if !isRetry {
            errorMessage = "Desktop enforcement policy was not published: \(error.localizedDescription)"
        }
        if publishRetrier.isPersistentFailure {
            let since = (publishRetrier.firstFailureAt ?? Date()).formatted(date: .omitted, time: .shortened)
            let problem = "Holdfast could not save its website blocking policy on this Mac (failing since \(since): \(nsError.localizedDescription)). Your latest changes have not reached the web filter. Holdfast keeps retrying every minute."
            if policyPublishProblem != problem {
                policyPublishProblem = problem
                DesktopDiagnosticTrace.record(
                    component: "policy",
                    event: "policy_publish_problem",
                    fields: ["revision": revision, "consecutive_failures": publishRetrier.consecutiveFailures]
                )
            }
        }
    }

    private func notePolicyPublishSucceeded(revision: UInt64) {
        let recovered = publishRetrier.noteSuccess()
        if recovered > 0 {
            DesktopDiagnosticTrace.record(
                component: "policy",
                event: "policy_publish_recovered",
                fields: ["revision": revision, "failed_attempts": recovered]
            )
        }
        policyPublishProblem = nil
    }
}

// MARK: - Hall passes and peeks

/// The Mac host of hall passes and peeks. Use and the running pass live in
/// `MacLockLedger` (the data-protection Keychain), so editing preferences
/// cannot reset them; nothing here is ever written to an iCloud store, the
/// shared temporary-access ledger, the session budget or backoff. The filter
/// enforces a pass from the published policy, so it ends with the app closed.
extension MacAppModel {
    func localPassLedger(_ kind: LocalPassKind) -> LocalPassLedger {
        LocalPassLedger(storage: MacLockLedger.shared, kind: kind)
    }

    /// The passes of `kind` in force now (the hall pass; one peek per peeked
    /// group), judged by wall and trusted time both.
    func runningLocalPasses(_ kind: LocalPassKind, at wall: Date = Date()) -> [LocalPass] {
        localPassLedger(kind).currentPasses(at: wall, trusted: ClockTamperGuard.shared.alternateDate(for: wall))
    }

    /// The hall pass in force now (for peeks, the first; use `runningLocalPasses`).
    func runningLocalPass(_ kind: LocalPassKind, at wall: Date = Date()) -> LocalPass? {
        runningLocalPasses(kind, at: wall).first
    }

    var runningLocalPasses: [LocalPass] { LocalPassKind.allCases.flatMap { runningLocalPasses($0) } }

    /// Both the synced group and the policy this Mac enforces must allow it:
    /// a loosening still held by `RemoteWeakeningHold` does not count yet.
    func allowsLocalPasses(for ruleID: UUID) -> Bool {
        let synced = desktopRule(for: ruleID)?.lockdown.effectiveAllowsHallPasses ?? false
        let enforced = lastPublishedPolicy?.rules.first { $0.id == ruleID }?.lockdown.effectiveAllowsHallPasses ?? true
        return synced && enforced
    }

    /// An unsigned build without the Keychain entitlement keeps lock state in
    /// editable preferences; it gets no hall passes or peeks.
    var localPassStorageProblem: String? {
        MacLockLedger.shared.isUsingFallback
            ? "Hall passes and peeks need Holdfast's protected storage, which this build of Holdfast cannot use."
            : nil
    }

    /// Records the use, publishes the pass to the filter and writes history.
    /// Undone if the policy cannot be published.
    @discardableResult
    func startLocalPass(_ pass: LocalPass, bonusCostMinutes: Int? = nil, penaltyID: UUID? = nil) -> Bool {
        if let problem = localPassStorageProblem ?? grantRefusal() {
            errorMessage = problem
            return false
        }
        givenBackNotice = nil
        let ledger = localPassLedger(pass.kind)
        let previous = ledger.snapshot()
        ledger.start(pass)
        guard publishDesktopPolicy() else {
            ledger.restore(previous)
            return false
        }
        // History waits until the filter confirms it opened, or it cannot be
        // given back any more. The record survives quitting the app.
        saveUnconfirmedPasses(unconfirmedPasses + [UnconfirmedLocalPass(
            pass: pass, revision: lastPublishedPolicy?.revision ?? 0, publishedAt: Date(),
            penaltyID: penaltyID, bonusCostMinutes: bonusCostMinutes)])
        loopbackSites = nil
        DesktopDiagnosticTrace.record(component: "policy", event: pass.kind == .peek ? "peek_started" : "hall_pass_started",
                                      fields: ["group_count": pass.ruleIDs.count,
                                               "minutes": Int(pass.boundedEnd.timeIntervalSince(pass.startedAt) / 60)])
        objectWillChange.send()
        return true
    }

    /// Ends the running pass of `kind` now (no refund) and republishes, so
    /// the filter blocks again at once.
    @discardableResult
    func endLocalPass(_ kind: LocalPassKind) -> Bool {
        guard localPassLedger(kind).end() != nil else { return false }
        publishDesktopPolicy()
        DesktopDiagnosticTrace.record(component: "policy", event: kind == .peek ? "peek_ended" : "hall_pass_ended")
        objectWillChange.send()
        return true
    }

    /// Republishes once a published pass has finished, so the policy stops
    /// carrying it. The filter already stopped honouring it by time.
    func republishFinishedLocalPasses() {
        guard !publishedLocalPassIDs.isEmpty else { return }
        let running = Set(runningLocalPasses.map(\.id))
        guard running != publishedLocalPassIDs else { return }
        publishDesktopPolicy()
        objectWillChange.send()
    }

    /// Every unexpired bonus peek cost, unioned with iCloud and the
    /// protected local copy, judged by trusted time.
    func peekPenalties() -> [PeekPenalty] {
        guard !MacLockLedger.shared.isUsingFallback else { return [] }
        let now = CloudTrustedTime.now()
        return peekPenaltyStore.reconcile(at: now).unexpired(at: now)
    }

    var peekPenaltyDeviceID: UUID { peekPenaltyStore.deviceID }

    /// Records the cost locally, publishes the bonus peek to the filter like
    /// any peek, then publishes the cost. A peek that cannot start takes its
    /// cost back.
    @discardableResult
    func startBonusPeek(_ pass: LocalPass, penalty: PeekPenalty) -> Bool {
        let now = CloudTrustedTime.now()
        peekPenaltyStore.unconfirmedIDs.insert(penalty.id)
        peekPenaltyStore.record(penalty, at: now, publish: false)
        guard startLocalPass(pass, bonusCostMinutes: penalty.minutes, penaltyID: penalty.id) else {
            peekPenaltyStore.unconfirmedIDs.remove(penalty.id)
            peekPenaltyStore.withdraw(penalty.id, at: now)
            return false
        }
        return true
    }

    // MARK: Confirmation by the filter

    private func currentOlderAppProblem() -> String? {
        DesktopGrantDeliveryGate.olderAppNotice(
            hold: enforcement.filterHandoffHold, status: FilterStatusStore.read(), ownBuild: ownBuild, now: Date())
    }

    private var ownBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    }

    private func noteOlderApp(_ status: FilterEnforcementStatus?, now: Date) {
        let problem = DesktopGrantDeliveryGate.olderAppNotice(
            hold: enforcement.filterHandoffHold, status: status, ownBuild: ownBuild, now: now)
        guard problem != olderAppProblem else { return }
        let ended = olderAppProblem != nil && problem == nil
        olderAppProblem = problem
        // What changed meanwhile was saved but not published.
        if ended { DispatchQueue.main.async { [weak self] in _ = self?.publishDesktopPolicy() } }
    }

    /// Why nothing can be opened right now, or nil. Checked before a peek,
    /// pass or allowance is used.
    private func grantRefusal() -> String? {
        guard !enforcement.isBlockingDisabled else { return nil }
        if let off = enforcement.blockingOffNotice { return "\(off) Nothing was used." }
        return DesktopGrantDeliveryGate.refusal(
            hold: enforcement.filterHandoffHold, status: FilterStatusStore.read(), health: enforcementHealth,
            isAwaitingApproval: enforcement.status == .awaitingApproval, ownBuild: ownBuild, now: Date())
    }

    /// Whether `id` was used but its sites are not known to load yet.
    func isOpening(_ id: UUID) -> Bool { unconfirmedPasses.contains { $0.pass.id == id } }

    private func saveUnconfirmedPasses(_ records: [UnconfirmedLocalPass]) {
        unconfirmedPasses = records
        LocalPassConfirmation.save(records, to: MacLockLedger.shared)
    }

    private func settleUnconfirmedPasses(_ status: FilterEnforcementStatus?, now: Date) {
        guard !isSettlingPasses, !unconfirmedPasses.isEmpty || !openingPauses.isEmpty else { return }
        isSettlingPasses = true
        defer { isSettlingPasses = false }
        let ids = unconfirmedPasses.reduce(into: Set(openingPauses.keys)) { $0.formUnion($1.pass.ruleIDs) }
        func sites(_ ids: Set<UUID>) -> Set<String> {
            LocalPassConfirmation.openedSites(ids, in: lastPublishedPolicy, stillBlocked: status?.blockedDomains ?? [])
        }
        let isCurrent = status.map { $0.revision >= (unconfirmedPasses.map(\.revision) + openingPauses.values).min() ?? 0 } ?? false
        if isCurrent { checkSites(sites(ids)) }
        func resolves(_ ids: Set<UUID>) -> Bool {
            let wanted = sites(ids)
            guard !wanted.isEmpty else { return true }
            guard let loopbackSites, wanted.isSubset(of: loopbackSites.asked) else { return false }
            return wanted.isDisjoint(with: loopbackSites.found)
        }
        let isRootOwned = FilterStatusStore.isRootOwned()
        var waiting: [UnconfirmedLocalPass] = []
        var opened: [UnconfirmedLocalPass] = []
        var givenBack: [UnconfirmedLocalPass] = []
        for record in unconfirmedPasses {
            switch LocalPassConfirmation.outcome(
                for: record, status: status, statusIsRootOwned: isRootOwned,
                deliveryInFlight: enforcement.isDeliveryInFlight,
                sitesResolve: resolves(Set(record.pass.ruleIDs)), now: now) {
            case .waiting, .applying: waiting.append(record)
            case .opened, .keepUse: opened.append(record)
            case .giveBack: givenBack.append(record)
            }
        }
        let trusted = CloudTrustedTime.now()
        let names = Dictionary(rules.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        if !opened.isEmpty || !givenBack.isEmpty {
            for record in opened {
                if let id = record.penaltyID { peekPenaltyStore.unconfirmedIDs.remove(id) }
                BypassHistoryStore.record(
                    BypassEvent.hallPass(record.pass, names: names, bonusCostMinutes: record.bonusCostMinutes),
                    defaults: .standard, at: now)
                DesktopDiagnosticTrace.record(component: "policy", event: "local_pass_settled", fields: [
                    "revision": record.revision, "waited_ms": Int(now.timeIntervalSince(record.publishedAt) * 1_000)])
            }
            for record in givenBack {
                localPassLedger(record.pass.kind).giveBack(record.pass)
                if let id = record.penaltyID {
                    peekPenaltyStore.withdraw(id, at: trusted)
                    peekPenaltyStore.unconfirmedIDs.remove(id)
                }
                DesktopDiagnosticTrace.record(component: "policy", event: "local_pass_given_back", fields: [
                    "revision": record.revision, "filter_revision": status?.revision ?? 0])
            }
            saveUnconfirmedPasses(waiting)
            if opened.contains(where: { $0.penaltyID != nil }) { peekPenaltyStore.reconcile(at: trusted) }
            if let record = givenBack.last {
                let what = record.pass.bonus ? "bonus peek and its cost" : record.pass.kind == .peek ? "peek" : "hall pass"
                let groups = HallPass.joinedNames(record.pass.ruleIDs.compactMap { names[$0] })
                givenBackNotice = "The web filter never opened \(groups.isEmpty ? "it" : groups), so your \(what) was given back."
                let shown = givenBackNotice
                DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in
                    if self?.givenBackNotice == shown { self?.givenBackNotice = nil }
                }
                publishDesktopPolicy()
            }
        }
        // Temporary access: shown as opening until the same checks pass.
        let applied = status?.macFilterSettings?.appliedPolicyRevision ?? status?.revision ?? 0
        let stillOpening = openingPauses.filter { id, revision in
            temporaryPause(for: id) != nil && !(applied >= revision && resolves([id]))
        }
        if stillOpening != openingPauses { openingPauses = stillOpening }
    }

    /// Looks the opened sites up like a browser does. A site that still leads
    /// to this Mac shows the block page, whatever the filter says.
    private func checkSites(_ sites: Set<String>) {
        guard !sites.isEmpty, !isCheckingSites else { return }
        isCheckingSites = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let found = SystemNameLookup.loopbackNames(in: sites, waitingUpTo: 2)
            await self?.noteSiteCheck(sites, found: found)
        }
    }

    private func noteSiteCheck(_ asked: Set<String>, found: Set<String>) {
        isCheckingSites = false
        let previous = loopbackSites
        loopbackSites = (asked, found)
        if found.isEmpty {
            if previous?.asked != asked || previous?.found.isEmpty == false { refreshEnforcementHealth() }
        } else {
            // Follow closely while the resolver catches up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refreshEnforcementHealth() }
        }
    }

    /// Sites that should be open but that macOS still sends to the block
    /// page, once that has lasted.
    var unreachableSitesNotice: String? {
        let started = unconfirmedPasses.map(\.publishedAt).min()
        guard let found = loopbackSites?.found, !found.isEmpty, let started, Date().timeIntervalSince(started) > 20 else { return nil }
        return "The web filter opened \(found.sorted().prefix(3).joined(separator: ", ")), but macOS still sends it to the block page. Restart this Mac if it doesn't load soon."
    }

    /// Changes the synced hall-pass or peek setting.
    @discardableResult
    func updateLocalPassSettings(_ change: (inout CloudPreferencesDocument) -> Void) -> Bool {
        do {
            var document = try store.load()
            change(&document)
            try store.save(document)
            apply(try store.load())
            syncStatus = "Settings saved"
            return true
        } catch {
            syncStatus = "Sync failed"
            errorMessage = error.localizedDescription
            return false
        }
    }
}
