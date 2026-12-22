import Combine
@preconcurrency import FamilyControls
import Foundation
import ManagedSettings

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var rules: [BlockingRule]
    @Published private(set) var activityGroups: [CloudActivityGroup] = []
    @Published private(set) var baseline = CloudBaseline()
    @Published private(set) var retreats: [CloudRetreat] = []
    @Published private(set) var timeWindowTemplates: [CloudTimeWindowTemplate] = []
    @Published private(set) var authorizationStatus: AuthorizationStatus
    @Published private(set) var antiUninstallEnabled: Bool
    @Published private(set) var lockdownConfiguration: LockdownConfiguration
    @Published private(set) var unlockPhase: UnlockPhase = .idle
    @Published private(set) var ruleUnlockPhases: [UUID: UnlockPhase] = [:]
    @Published private(set) var retreatUnlockPhases: [UUID: UnlockPhase] = [:]
    @Published private(set) var cloudSyncStatus = "Not synced"
    @Published private(set) var pendingCloudRuleIDs: Set<UUID> = []
    /// Which Baseline groups this iPhone enforces. Device-local; never synced.
    @Published private(set) var deviceRules = DeviceRuleSelection()
    @Published private(set) var ruleTimeAllowances: [UUID: RuleTimeAllowance]
    @Published private(set) var pendingTemporaryAccessRequest: PendingTemporaryAccessRequest?
    @Published var errorMessage: String?
    @Published var isRequestingAuthorization = false
    @Published private(set) var timedLockdowns = SharedConfiguration.loadTimedLockdowns()
    @Published private(set) var lockdownMonitoringFailures: Set<UUID> = []
    /// Groups with a time block Screen Time gave no monitor (over the budget
    /// or refused). Never shielded, so never shown as blocking.
    @Published private(set) var monitorBudgetUnmonitored: Set<UUID> = []
    @Published private(set) var lockdownSyncStatus = "Lockdowns use all devices"
    private let lockdownCloudStore = ICloudLockdownStore()
    /// Spend replicates between devices even though a pause itself does not, so
    /// a session maximum is a budget for the person rather than one per machine.
    private let temporaryAccessCloudStore = ICloudTemporaryAccessStore(
        ledger: UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard
    )
    /// Bonus peek costs: synced through iCloud, with the app group (out of
    /// the person's reach) holding the protected local copy.
    let peekPenaltyStore = ICloudPeekPenaltyStore(
        ledger: UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard
    )

    var activeTimedLockdowns: [TimedLockdownSession] {
        let now = CloudTrustedTime.now()
        return timedLockdowns.filter { $0.isActive(at: now) }
    }
    var lockdownExpirations: [UUID: Date] { TimedLockdownSession.expirations(timedLockdowns, at: CloudTrustedTime.now()) }

    @discardableResult
    func startTimedLockdown(ruleIDs: Set<UUID>, hours: Int) -> Bool {
        guard isAuthorized, !ruleIDs.isEmpty, (1...168).contains(hours) else {
            errorMessage = isAuthorized
                ? "Select groups, and choose a duration between one hour and seven days."
                : "Allow Screen Time access before starting a lockdown."
            return false
        }
        let selected = rules.filter { ruleIDs.contains($0.id) }
        guard selected.count == ruleIDs.count else {
            errorMessage = "The selected groups changed. Reopen lockdown and choose them again."
            return false
        }
        guard selected.allSatisfy({ $0.enforcementMode == .fortressAllowList || $0.selectedItemCount > 0 || !$0.enforcedDomains.isEmpty }) else {
            errorMessage = "One of the selected groups has no apps or websites that this iOS device can block. Add its targets first."
            return false
        }
        let now = CloudTrustedTime.now()
        let session = TimedLockdownSession(rules: selected, startedAt: now,
            endsAt: now.addingTimeInterval(Double(hours) * 3_600),
            earlyExitPassage: CommitmentPassage.generate(wordCount: 80))
        do {
            try scheduler.startLockdown(session)
            timedLockdowns = SharedConfiguration.loadTimedLockdowns()
            lockdownMonitoringFailures.remove(session.id)
            reconcileSharedLockdowns()
            return true
        } catch {
            errorMessage = "Lockdown was not started. Screen Time could not register its expiry: \(error.localizedDescription)"
            return false
        }
    }

    func submitTimedLockdownExit(_ session: TimedLockdownSession, passage: String) -> LockdownExitResult {
        guard let saved = SharedConfiguration.loadTimedLockdowns().first(where: { $0.id == session.id }),
              CommitmentPassage.matches(passage, passage: saved.earlyExitPassage) else { return .failed }
        // A lockdown created on a Mac can require days/checkpoints. Receiving
        // it on iOS must not downgrade that policy to a single passage.
        let exitKey = "lockdown.ios-session-exits.v1"
        var exits = UserDefaults.standard.data(forKey: exitKey).flatMap {
            try? JSONDecoder().decode([UUID: UnlockProcess].self, from: $0)
        } ?? [:]
        let now = CloudTrustedTime.now()
        let configuration = saved.exitConfiguration
        switch Lockdown.phase(of: exits[saved.id], configuration: configuration, at: now) {
        case .idle, .cancelled: exits[saved.id] = UnlockProcess(startedAt: now)
        case .confirmationDue: exits[saved.id]?.confirmedAt.append(now)
        case .waiting, .unlocked: break
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(exits), forKey: exitKey)
        if configuration.isEnabled {
            guard case .unlocked = Lockdown.phase(of: exits[saved.id], configuration: configuration, at: now) else {
                return .recorded
            }
        }
        do {
            try scheduler.endLockdown(saved)
            try lockdownCloudStore.recordAuthorizedCancellation(id: saved.id, endsAt: saved.endsAt)
            timedLockdowns = SharedConfiguration.loadTimedLockdowns()
            exits.removeValue(forKey: saved.id)
            UserDefaults.standard.set(try? JSONEncoder().encode(exits), forKey: exitKey)
            reconcileSharedLockdowns()
            return .ended
        } catch {
            errorMessage = "Lockdown could not be ended: \(error.localizedDescription)"
            return .failed
        }
    }

    private let authorizationCenter = AuthorizationCenter.shared
    private let scheduler = RuleScheduler()
    private let cloudStore = ICloudPreferencesStore()
    /// Readable across the module so diagnostics can report the exact graph the
    /// model is working from, rather than a re-derived approximation of it.
    private(set) var cloudDocument = CloudPreferencesDocument()
    private var unlockProcess: UnlockProcess?
    private var ruleUnlockProcesses: [UUID: UnlockProcess]
    private var retreatUnlockProcesses: [UUID: UnlockProcess]

    init() {
        rules = SharedConfiguration.loadRules()
        authorizationStatus = AuthorizationCenter.shared.authorizationStatus
        antiUninstallEnabled = SharedConfiguration.antiUninstallEnabled
        lockdownConfiguration = SharedConfiguration.loadLockdownConfiguration()
        unlockProcess = SharedConfiguration.loadUnlockProcess()
        ruleUnlockProcesses = SharedConfiguration.loadRuleUnlockProcesses()
        retreatUnlockProcesses = SharedConfiguration.loadRetreatUnlockProcesses()
        ruleTimeAllowances = SharedConfiguration.loadRuleTimeAllowances()
        pendingTemporaryAccessRequest = ShieldTemporaryAccessCoordinator.loadPendingRequest()
        // The same trusted time the Mac uses: within a boot, moving the wall
        // clock forward cannot end a Retreat early.
        TamperJournal.shared.install(storage: UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard, origin: "ios-app")
        ClockTamperGuard.shared.install(defaults: UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard)
        CloudTrustedTime.provider = { ClockTamperGuard.shared.conservativeNow() }
        // After a restart with the clock ahead of the lower bound, ask network
        // time in the background; until it answers, commitments run long.
        ClockTamperGuard.shared.confirmWithNetworkTimeIfNeeded()
        // Publish this iPhone's app-wide protection in the synced document so
        // the Mac resolves "App default" groups to it (never looser than the
        // value it last saw). This iPhone itself keeps resolving them live
        // against its own setting; see `localRuleProjection`.
        cloudStore.appDefaultResolver = CloudAppDefaultRetention.resolver(
            defaults: UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard,
            local: { AppModel.cloudPolicy(for: SharedConfiguration.loadLockdownConfiguration()) }
        )
        // Hall-pass and peek settings: an older build that drops them cannot
        // reset them, and a loosening that skipped its week waits here.
        cloudStore.hallPassResolver = LocalPassSettingsRetention.resolver(
            key: LocalPassSettingsRetention.hallPassKey,
            defaults: UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard,
            now: { CloudTrustedTime.now() })
        cloudStore.peekResolver = PeekIntervalCorrection.resolver(
            defaults: UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard,
            now: { CloudTrustedTime.now() })
        // An iPhone that already holds compiled rules was enforcing every group
        // before per-device selection existed; it keeps them and skips setup.
        deviceRules = DeviceRuleSelectionStore.loadOrCreate(
            from: Self.deviceRuleLedger,
            existingInstall: !rules.isEmpty,
            currentGroups: []
        )
        bootstrapPortableArchitecture()
        refreshLockdown()
        refreshRuleLockdowns()
        refreshRetreatLockdowns()
        refreshTimeAllowances()
        observeTimeZoneChanges()
        retreatBoundaryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                ClockTamperGuard.shared.confirmWithNetworkTimeIfNeeded()
                self?.reconcileRetreatBoundaries()
            }
        }
    }
    private var retreatBoundaryTimer: Timer?
    private var timeZoneObserver: NSObjectProtocol?
    private static let lastTimeZoneKey = "holdfast.last-time-zone.v1"

    /// A time-zone change moves every recurring time block (they follow local
    /// time by design) and, before allowance and lockdown intervals carried
    /// their zone, stretched pauses. It is journaled, including one that
    /// happened while Holdfast was closed, and monitoring is rebuilt.
    private func observeTimeZoneChanges() {
        let defaults = UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard
        let current = TimeZone.current.identifier
        if let last = defaults.string(forKey: Self.lastTimeZoneKey), last != current {
            TamperJournal.shared.record(.timeZoneChanged, detail: "from=\(last) to=\(current) noticed_at_launch")
        }
        defaults.set(current, forKey: Self.lastTimeZoneKey)
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                NSTimeZone.resetSystemTimeZone()
                let defaults = UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard
                let previous = defaults.string(forKey: Self.lastTimeZoneKey) ?? "unknown"
                let now = TimeZone.current.identifier
                guard previous != now else { return }
                defaults.set(now, forKey: Self.lastTimeZoneKey)
                TamperJournal.shared.record(.timeZoneChanged, detail: "from=\(previous) to=\(now)")
                TamperJournalCloudMirror.publish(TamperJournal.shared.events())
                self?.synchronize()
            }
        }
    }

    var isAuthorized: Bool {
        if authorizationStatus == .approved { return true }
        if #available(iOS 26.4, *), authorizationStatus == .approvedWithDataAccess { return true }
        return false
    }

    var authorizationDescription: String {
        if #available(iOS 26.4, *), authorizationStatus == .approvedWithDataAccess {
            return "Approved with app and website data access"
        }
        if authorizationStatus == .approved { return "Approved" }
        if authorizationStatus == .denied { return "Denied" }
        if authorizationStatus == .notDetermined { return "Not requested" }
        return "Unknown"
    }

    var dashboardBlockingRules: [CloudRulePreference] {
        let normal = cloudDocument.dashboardBlockingRules()
        var known = Set(normal.map(\.id))
        return normal + activeTimedLockdowns.flatMap(\.rules).filter { known.insert($0.id).inserted }.map(CloudRuleBridge.cloudPreference)
    }

    var dashboardCalendarRules: [BlockStatusCalendarRule] {
        var intervals: [UUID: [DateInterval]] = [:]
        for session in activeTimedLockdowns {
            for rule in session.rules { intervals[rule.id, default: []].append(DateInterval(start: session.startedAt, end: session.endsAt)) }
        }
        return BlockStatusCalendarRule.applyingLockdowns(to: cloudDocument.dashboardCalendarRules(), rules: dashboardBlockingRules, intervals: intervals)
    }

    var activeRetreats: [CloudRetreat] {
        retreats.filter { $0.isActive(at: CloudTrustedTime.now()) }
    }

    var completedRetreats: [CloudRetreat] {
        retreats.filter { $0.state == .completed || $0.state == .endedEarly }
    }

    func requestAuthorization() async {
        isRequestingAuthorization = true
        defer { isRequestingAuthorization = false }
        do {
            try await AuthorizationCenter.shared.requestAuthorization(for: .individual)
            refreshAuthorizationAndEnforcement()
        } catch {
            errorMessage = "Screen Time authorization failed: \(error.localizedDescription)"
        }
    }

    func setAntiUninstall(_ enabled: Bool) {
        guard isAuthorized || !enabled else {
            errorMessage = "Grant Screen Time access before enabling anti-uninstall protection."
            return
        }
        guard enabled || activeTimedLockdowns.isEmpty else {
            errorMessage = "End all active lockdowns before turning off anti-uninstall protection."
            return
        }
        let protectedRuleIsLocked = rules.contains { isRuleEditingLocked($0.id) }
        guard enabled || (!isEditingLocked && !protectedRuleIsLocked) else {
            errorMessage = "Anti-uninstall protects every rule. Unlock the app-wide settings and every protected rule before turning it off."
            return
        }
        EnforcementEngine.setAntiUninstall(enabled)
        antiUninstallEnabled = enabled
    }

    // MARK: - Settings lockdown

    var isEditingLocked: Bool {
        guard lockdownConfiguration.isEnabled else { return false }
        let livePhase = Lockdown.phase(
            of: unlockProcess,
            configuration: lockdownConfiguration,
            at: CloudTrustedTime.now()
        )
        if case .unlocked = livePhase { return false }
        return true
    }

    /// The settings-lockdown phase right now, without the bookkeeping
    /// `refreshLockdown` does, so reading it never changes anything.
    func currentUnlockPhase(now: Date = CloudTrustedTime.now()) -> UnlockPhase {
        Lockdown.phase(of: unlockProcess, configuration: lockdownConfiguration, at: now)
    }

    func refreshLockdown(now: Date = CloudTrustedTime.now()) {
        let phase = Lockdown.phase(of: unlockProcess, configuration: lockdownConfiguration, at: now)
        switch phase {
        case .cancelled:
            storeUnlockProcess(nil)
            unlockPhase = .idle
            errorMessage = "The unlock process was cancelled because a daily confirmation was missed. Start again to edit settings."
        case .idle:
            if unlockProcess != nil { storeUnlockProcess(nil) }
            unlockPhase = .idle
        default:
            unlockPhase = phase
        }
    }

    func updateLockdownConfiguration(_ configuration: LockdownConfiguration) {
        if configuration.loosens(comparedTo: lockdownConfiguration), isEditingLocked {
            errorMessage = "Lockdown is active. Weakening lockdown settings requires completing the unlock process first."
            return
        }
        lockdownConfiguration = configuration
        SharedConfiguration.saveLockdownConfiguration(configuration)
        // The Mac resolves "App default" groups with the published value.
        try? cloudStore.publishAppDefaultPolicyIfNeeded()
        if !configuration.isEnabled { storeUnlockProcess(nil) }
        refreshLockdown()
        refreshRuleLockdowns()
        updateSystemHardening()
    }

    /// Called after the user has typed the commitment passage.
    func startUnlock(now: Date = CloudTrustedTime.now()) {
        guard lockdownConfiguration.isEnabled,
              Lockdown.liveProcess(unlockProcess, configuration: lockdownConfiguration, at: now) == nil
        else { return }
        storeUnlockProcess(UnlockProcess(startedAt: now))
        refreshLockdown(now: now)
    }

    /// Called after the user has typed a daily confirmation passage.
    func confirmUnlock(now: Date = CloudTrustedTime.now()) {
        guard var process = unlockProcess else { return }
        guard case .confirmationDue = Lockdown.phase(
            of: process,
            configuration: lockdownConfiguration,
            at: now
        ) else {
            errorMessage = "This confirmation is not due yet, or its deadline has passed."
            refreshLockdown(now: now)
            return
        }
        process.confirmedAt.append(now)
        storeUnlockProcess(process)
        refreshLockdown(now: now)
    }

    /// Abandon an unlock in progress, or close an open edit window early.
    func cancelUnlock() {
        storeUnlockProcess(nil)
        refreshLockdown()
    }

    private func storeUnlockProcess(_ process: UnlockProcess?) {
        unlockProcess = process
        SharedConfiguration.saveUnlockProcess(process)
    }

    // MARK: - Per-rule lockdown

    func ruleLockdownConfiguration(for rule: BlockingRule) -> LockdownConfiguration {
        rule.lockdownPolicy.configuration(appDefault: lockdownConfiguration)
    }

    func ruleUnlockPhase(for id: UUID, now: Date = CloudTrustedTime.now()) -> UnlockPhase {
        guard let rule = rules.first(where: { $0.id == id }) else { return .idle }
        return Lockdown.phase(
            of: ruleUnlockProcesses[id],
            configuration: ruleLockdownConfiguration(for: rule),
            at: now
        )
    }

    func isRuleEditingLocked(_ id: UUID, now: Date = CloudTrustedTime.now()) -> Bool {
        guard let rule = rules.first(where: { $0.id == id }) else { return false }
        let configuration = ruleLockdownConfiguration(for: rule)
        guard configuration.isEnabled else { return false }
        if case .unlocked = Lockdown.phase(
            of: ruleUnlockProcesses[id],
            configuration: configuration,
            at: now
        ) { return false }
        return true
    }

    func refreshRuleLockdowns(now: Date = CloudTrustedTime.now()) {
        let knownIDs = Set(rules.map(\.id))
        ruleUnlockProcesses = ruleUnlockProcesses.filter { knownIDs.contains($0.key) }
        var phases: [UUID: UnlockPhase] = [:]
        var cancelledNames: [String] = []

        for rule in rules {
            let phase = Lockdown.phase(
                of: ruleUnlockProcesses[rule.id],
                configuration: ruleLockdownConfiguration(for: rule),
                at: now
            )
            switch phase {
            case .cancelled:
                ruleUnlockProcesses[rule.id] = nil
                phases[rule.id] = .idle
                cancelledNames.append(rule.name)
            case .idle:
                ruleUnlockProcesses[rule.id] = nil
                phases[rule.id] = .idle
            default:
                phases[rule.id] = phase
            }
        }

        ruleUnlockPhases = phases
        saveRuleUnlockProcesses()
        if !cancelledNames.isEmpty {
            errorMessage = "Unlock cancelled after a missed confirmation: \(cancelledNames.joined(separator: ", "))."
        }
    }

    func startRuleUnlock(_ id: UUID, now: Date = CloudTrustedTime.now()) {
        guard let rule = rules.first(where: { $0.id == id }),
              ruleLockdownConfiguration(for: rule).isEnabled,
              Lockdown.liveProcess(ruleUnlockProcesses[id], configuration: ruleLockdownConfiguration(for: rule), at: now) == nil
        else { return }
        ruleUnlockProcesses[id] = UnlockProcess(startedAt: now)
        saveRuleUnlockProcesses()
        refreshRuleLockdowns(now: now)
    }

    func confirmRuleUnlock(_ id: UUID, now: Date = CloudTrustedTime.now()) {
        guard let rule = rules.first(where: { $0.id == id }),
              var process = ruleUnlockProcesses[id]
        else { return }
        guard case .confirmationDue = Lockdown.phase(
            of: process,
            configuration: ruleLockdownConfiguration(for: rule),
            at: now
        ) else {
            errorMessage = "This rule's confirmation is not due yet, or its deadline has passed."
            refreshRuleLockdowns(now: now)
            return
        }
        process.confirmedAt.append(now)
        ruleUnlockProcesses[id] = process
        saveRuleUnlockProcesses()
        refreshRuleLockdowns(now: now)
    }

    func cancelRuleUnlock(_ id: UUID) {
        ruleUnlockProcesses[id] = nil
        saveRuleUnlockProcesses()
        refreshRuleLockdowns()
    }

    private func saveRuleUnlockProcesses() {
        SharedConfiguration.saveRuleUnlockProcesses(ruleUnlockProcesses)
    }

    // MARK: - Retreat change policy

    func retreatChangePolicy(for id: UUID) -> CloudRetreatChangePolicy? {
        guard let retreat = retreats.first(where: { $0.id == id }) else { return nil }
        return CloudRetreatEarlyEndGate.policy(
            for: retreat,
            appDefault: retreatAppDefaultPolicy
        )
    }

    func retreatUnlockPhase(for id: UUID, now: Date = CloudTrustedTime.now()) -> UnlockPhase {
        guard let policy = retreatChangePolicy(for: id) else { return .idle }
        let ceiling = retreats.first(where: { $0.id == id })?.plannedEnd
        return Lockdown.phase(of: retreatUnlockProcesses[id],
            configuration: policy.lockdownConfiguration(endingNoLaterThan: ceiling), at: now)
    }

    func refreshRetreatLockdowns(now: Date = CloudTrustedTime.now()) {
        let knownIDs = Set(retreats.filter { $0.state == .active }.map(\.id))
        retreatUnlockProcesses = retreatUnlockProcesses.filter { knownIDs.contains($0.key) }
        var phases: [UUID: UnlockPhase] = [:]
        var cancelledNames: [String] = []
        for retreat in retreats where retreat.state == .active {
            let phase = retreatUnlockPhase(for: retreat.id, now: now)
            switch phase {
            case .cancelled:
                retreatUnlockProcesses[retreat.id] = nil
                phases[retreat.id] = .idle
                cancelledNames.append(retreat.name)
            case .idle:
                retreatUnlockProcesses[retreat.id] = nil
                phases[retreat.id] = .idle
            default:
                phases[retreat.id] = phase
            }
        }
        retreatUnlockPhases = phases
        SharedConfiguration.saveRetreatUnlockProcesses(retreatUnlockProcesses)
        if !cancelledNames.isEmpty {
            errorMessage = "Retreat change cancelled after a missed confirmation: \(cancelledNames.joined(separator: ", "))."
        }
    }

    func startRetreatUnlock(_ id: UUID, now: Date = CloudTrustedTime.now()) {
        guard let policy = retreatChangePolicy(for: id),
              policy.requiresAuthorization,
              retreatUnlockPhase(for: id, now: now).isIdleOrCancelled
        else { return }
        retreatUnlockProcesses[id] = UnlockProcess(startedAt: now)
        SharedConfiguration.saveRetreatUnlockProcesses(retreatUnlockProcesses)
        refreshRetreatLockdowns(now: now)
    }

    func confirmRetreatUnlock(_ id: UUID, now: Date = CloudTrustedTime.now()) {
        guard var process = retreatUnlockProcesses[id],
              case .confirmationDue = retreatUnlockPhase(for: id, now: now) else {
            errorMessage = "This Retreat confirmation is not due yet, or its deadline has passed."
            refreshRetreatLockdowns(now: now)
            return
        }
        process.confirmedAt.append(now)
        retreatUnlockProcesses[id] = process
        SharedConfiguration.saveRetreatUnlockProcesses(retreatUnlockProcesses)
        refreshRetreatLockdowns(now: now)
    }

    func cancelRetreatUnlock(_ id: UUID) {
        retreatUnlockProcesses[id] = nil
        SharedConfiguration.saveRetreatUnlockProcesses(retreatUnlockProcesses)
        refreshRetreatLockdowns()
    }

    private var retreatAppDefaultPolicy: CloudRuleLockdownPreference {
        Self.cloudPolicy(for: lockdownConfiguration)
    }

    /// The app-wide change protection as a portable edit-lock policy.
    nonisolated static func cloudPolicy(for configuration: LockdownConfiguration) -> CloudRuleLockdownPreference {
        CloudRuleLockdownPreference(
            severity: configuration.isEnabled
                ? (configuration.repeatConfirmations ? "repeatedConfirmations" :
                    (configuration.unlockDelayDays > 0 ? "delayed" : "passageOnly"))
                : "none",
            unlockDelayDays: configuration.unlockDelayDays,
            passageWordCount: configuration.passageWordCount,
            confirmationWindowHours: configuration.confirmationWindowHours,
            editWindowHours: configuration.editWindowHours
        )
    }

    func temporaryAccessPolicyWarning(_ policy: CloudRuleLockdownPreference, inheritsBaseline: Bool) -> String? {
        let effective = CloudRuleLockdownPreference.restrictiveMaximum(
            inheritsBaseline ? [baseline.modificationPolicy, policy] : [policy],
            appDefault: retreatAppDefaultPolicy
        )
        return TemporaryAccessPolicyComparison.warning(changePolicy: effective, temporaryPolicy: effective)
    }

    private func updateSystemHardening() {
        let hasRuleLockdown = rules.contains {
            ruleLockdownConfiguration(for: $0).isEnabled
        }
        EnforcementEngine.setLockdownSystemHardening(
            lockdownConfiguration.isEnabled || hasRuleLockdown
        )
    }

    // MARK: - Passage-gated additional time

    /// The allowance whose access is open now. Anything that shows a group as
    /// unblocked asks this, so a grant inside its wait never reads as open.
    func activeTimeAllowance(for ruleID: UUID, now: Date = Date()) -> RuleTimeAllowance? {
        guard let allowance = liveTimeAllowance(for: ruleID, now: now), allowance.isOpen(at: now) else { return nil }
        return allowance
    }

    /// The allowance that exists now, pending or open: session spend, passage
    /// growth, extensions and cancellation all count it.
    func liveTimeAllowance(for ruleID: UUID, now: Date = Date()) -> RuleTimeAllowance? {
        guard TimedLockdownSession.expirations(timedLockdowns, at: now)[ruleID] == nil else { return nil }
        if let stored = SharedConfiguration.liveTimeAllowance(for: ruleID, at: now) {
            return stored
        }
        guard let allowance = ruleTimeAllowances[ruleID], allowance.isActive(at: now) else { return nil }
        return allowance
    }

    /// The group's saved wait before temporary access opens.
    func temporaryAccessWaitMinutes(for ruleID: UUID) -> Int {
        rules.first { $0.id == ruleID }?.lockdownPolicy.effectiveTemporaryAccessWaitMinutes ?? 0
    }

    /// A granted allowance still inside its wait.
    func pendingTimeAllowance(for ruleID: UUID, now: Date = Date()) -> RuleTimeAllowance? {
        guard let allowance = liveTimeAllowance(for: ruleID, now: now), allowance.isPending(at: now) else { return nil }
        return allowance
    }

    /// The passage a request of `duration` needs now. A request longer than
    /// an hour costs more (`TimeAllowancePolicy.passageWordCount(oneHour:for:)`).
    func timeAllowancePassageWordCount(
        for ruleID: UUID,
        duration: TemporaryAccessDuration,
        now: Date = Date()
    ) -> Int {
        TimeAllowancePolicy.passageWordCount(
            oneHour: timeAllowancePassageWordCount(for: ruleID, now: now), for: duration)
    }

    /// The passage a request of an hour or less needs now.
    func timeAllowancePassageWordCount(for ruleID: UUID, now: Date = Date()) -> Int {
        guard let rule = rules.first(where: { $0.id == ruleID }) else { return 40 }
        let base = rule.lockdownPolicy.temporaryAccessPassageWordCount
            ?? ruleLockdownConfiguration(for: rule).passageWordCount
        let granted = liveTimeAllowance(for: ruleID, now: now)?.grantCount ?? 0
        let sessionWords = TimeAllowancePolicy.passageWordCount(base: base, incrementsAlreadyGranted: granted)
        if let days = rule.lockdownPolicy.temporaryAllowanceResetDays {
            // A grant taken on another device still cost a passage, so it has
            // to lengthen the next one here rather than handing out a fresh
            // cheap first attempt.
            let shared = otherDeviceAllowanceGrants(for: ruleID, resetDays: days, now: now)
            let local = SharedConfiguration.allowanceBackoffHistory(for: ruleID)
            let combined = TemporaryAllowanceBackoff.combined(
                local: local, otherDeviceGrants: shared, resetDays: days, at: now)
            return TemporaryAllowanceBackoff.wordCount(base: base,
                history: combined, resetDays: days, at: now,
                sessionWordCount: sessionWords)
        }
        return sessionWords
    }

    /// Minutes this person's other devices currently hold against the rule.
    /// This device's own spend is tracked locally and is added separately.
    func otherDeviceAllowanceMinutes(for ruleID: UUID, now: Date = Date()) -> Int {
        temporaryAccessCloudStore.load().additionalCommittedMinutes(
            forRule: ruleID,
            localMinutes: liveTimeAllowance(for: ruleID, now: now)?.totalMinutesGranted ?? 0,
            at: now
        )
    }

    func otherDeviceAllowanceGrants(for ruleID: UUID, resetDays: Int, now: Date = Date()) -> Int {
        temporaryAccessCloudStore.load().backoffGrants(
            forRule: ruleID,
            excluding: temporaryAccessCloudStore.deviceID,
            resetDays: resetDays,
            at: now
        )
    }

    /// Pulls the other devices' spend. Cheap enough to call on refresh; an
    /// unreachable iCloud simply leaves the last known replica in place.
    func refreshSharedTemporaryAccess(now: Date = Date()) {
        let replica = temporaryAccessCloudStore.reconcile(at: now)
        let stored = SharedConfiguration.loadRuleTimeAllowances()
        let locked = TimedLockdownSession.expirations(SharedConfiguration.loadTimedLockdowns(), at: now)
        let limits = Dictionary(rules.compactMap { rule -> (UUID, Int)? in
            guard rule.isEnabled, rule.lockdownPolicy.allowsTimeExtensions,
                  locked[rule.id] == nil else { return nil }
            return (rule.id, rule.lockdownPolicy.effectiveMaximumTemporaryAccessMinutes)
        }, uniquingKeysWith: { first, _ in first })
        let waits = Dictionary(rules.map { ($0.id, $0.lockdownPolicy.effectiveTemporaryAccessWaitMinutes) },
                               uniquingKeysWith: { first, _ in first })
        var merged = replica.applyingSharedPauses(to: stored, device: temporaryAccessCloudStore.deviceID,
            maximumMinutes: limits, waitMinutes: waits, at: now)
        for id in merged.keys where EnforcementEngine.usageShieldIsConfigured(ruleID: id) {
            merged[id]?.restoreUsageShield = true
        }
        if merged != stored {
            for (id, previous) in stored where merged[id] == nil && previous.restoreUsageShield {
                if let rule = deviceEnforcedRules.first(where: { $0.id == id && $0.isEnabled && $0.usageLimitEnabled }) {
                    EnforcementEngine.apply(rule,
                        to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: id).storeName))
                }
            }
            SharedConfiguration.saveRuleTimeAllowances(merged)
            ruleTimeAllowances = merged
            synchronize()
        }
        publishOpenedPendingSpend(now: now)
    }

    private func publishTemporaryAccessSpend(for ruleID: UUID, now: Date) {
        let allowance = SharedConfiguration.liveTimeAllowance(for: ruleID, at: now)
        let history = SharedConfiguration.allowanceBackoffHistory(for: ruleID)
        temporaryAccessCloudStore.record(
            rule: ruleID,
            allowance: allowance,
            backoffGrants: history?.grants ?? 0,
            backoffStartedAt: history?.startedAt ?? now,
            at: now
        )
    }

    /// A pending grant is shared in a form older builds read as "no pause"
    /// (see `ICloudTemporaryAccessStore.record(rule:allowance:)`). Once it
    /// has opened, republish it as an ordinary pause so they open too, late
    /// rather than early. Runs whenever the app refreshes.
    private func publishOpenedPendingSpend(now: Date) {
        let replica = temporaryAccessCloudStore.load()
        for allowance in SharedConfiguration.loadRuleTimeAllowances().values where allowance.isOpen(at: now) {
            guard replica.ownEntryIsLatestPending(rule: allowance.ruleID, device: temporaryAccessCloudStore.deviceID)
            else { continue }
            publishTemporaryAccessSpend(for: allowance.ruleID, now: now)
        }
    }

    @discardableResult
    func grantTimeAllowance(
        for ruleID: UUID,
        duration: TemporaryAccessDuration,
        verifiedWordCount: Int? = nil,
        intent: BypassEvent.Intent? = nil,
        reflection: String? = nil,
        // A batch request: the longest wait among its groups. It can only
        // lengthen this group's own wait.
        minimumWaitMinutes: Int = 0,
        now: Date = Date()
    ) -> Bool {
        guard TimedLockdownSession.expirations(SharedConfiguration.loadTimedLockdowns(), at: CloudTrustedTime.now())[ruleID] == nil else {
            errorMessage = "This group is held by a lockdown. End the lockdown before requesting temporary access."
            return false
        }
        guard let rule = rules.first(where: { $0.id == ruleID }),
              rule.isEnabled,
              rule.lockdownPolicy.allowsTimeExtensions
        else {
            errorMessage = "Additional time is not enabled for this rule."
            return false
        }

        // A request longer than an hour always proves its longer passage, so
        // no caller can grant one for the price of a short one.
        if rule.lockdownPolicy.temporaryAllowanceResetDays != nil || rule.lockdownPolicy.temporaryAccessPassageWordCount != nil
            || duration.isLong,
           (verifiedWordCount ?? 0) < timeAllowancePassageWordCount(for: ruleID, duration: duration, now: now) {
            errorMessage = "The required passage changed. Reopen temporary access and type the new passage."
            return false
        }
        let existing = SharedConfiguration.liveTimeAllowance(for: ruleID, at: now)
            ?? liveTimeAllowance(for: ruleID, now: now)
        let sharedMinutes = otherDeviceAllowanceMinutes(for: ruleID, now: now)
        let minutesGranted = (existing?.totalMinutesGranted ?? 0) + sharedMinutes
        guard TimeAllowancePolicy.canGrant(
            duration,
            afterMinutes: minutesGranted,
            maximumMinutes: rule.lockdownPolicy.effectiveMaximumTemporaryAccessMinutes
        ) else {
            let maximum = TimeAllowancePolicy.describeMaximum(
                minutes: rule.lockdownPolicy.effectiveMaximumTemporaryAccessMinutes)
            errorMessage = sharedMinutes > 0
                ? "This pause would exceed the rule's maximum of \(maximum). \(sharedMinutes) minute(s) of that is already in use on another device."
                : "This pause would exceed the rule's maximum of \(maximum) for the current allowance session."
            return false
        }
        let timing = TimeAllowancePolicy.timing(
            existing: existing, duration: duration,
            waitMinutes: max(rule.lockdownPolicy.effectiveTemporaryAccessWaitMinutes, minimumWaitMinutes), now: now)
        guard case let .scheduled(opensAt, expiresAt) = timing else {
            if case let .refused(endsAt) = timing {
                errorMessage = "Access is already scheduled. Request more after it ends at \(endsAt.formatted(date: .omitted, time: .shortened))."
            }
            return false
        }
        if existing == nil,
           RuleScheduler.requiredActivityCount(for: deviceEnforcedRules) + 1 > RuleScheduler.maximumConcurrentActivities {
            errorMessage = "No Screen Time monitor slot is available for a temporary pause. Remove or combine a time block first."
            return false
        }

        let allowance = RuleTimeAllowance(
            ruleID: ruleID,
            expiresAt: expiresAt,
            totalMinutesGranted: minutesGranted + duration.minutes,
            grantCount: (existing?.grantCount ?? 0) + 1,
            restoreUsageShield: (existing?.restoreUsageShield ?? false)
                || usageShieldIsUpOrHeldOff(ruleID, at: now),
            opensAt: opensAt > now ? opensAt : existing?.opensAt
        )
        var storedAllowances = SharedConfiguration.loadRuleTimeAllowances()
        storedAllowances[ruleID] = allowance
        ruleTimeAllowances = storedAllowances
        SharedConfiguration.saveRuleTimeAllowances(storedAllowances)
        synchronize()
        // Rebuilding may reject the expiry monitor and revoke this grant.
        guard SharedConfiguration.liveTimeAllowance(for: ruleID, at: now) != nil else { return false }
        if let days = rule.lockdownPolicy.temporaryAllowanceResetDays {
            SharedConfiguration.recordAllowanceBackoff(for: ruleID, resetDays: days, at: now)
        }
        publishTemporaryAccessSpend(for: ruleID, now: now)
        BypassHistoryStore.record([BypassEvent(id: UUID(), groupID: ruleID, groupName: rule.name,
            grantedAt: now, expiresAt: allowance.expiresAt, grantedMinutes: duration.minutes, source: .app, intent: intent,
            reflection: reflection, opensAt: opensAt > now ? opensAt : nil)],
            defaults: SharedConfiguration.bypassHistoryDefaults, at: now)
        return true
    }

    /// Whether the daily limit was reached: its shield is up, or a running
    /// hall pass or peek is holding it off.
    private func usageShieldIsUpOrHeldOff(_ ruleID: UUID, at now: Date) -> Bool {
        EnforcementEngine.usageShieldIsConfigured(ruleID: ruleID)
            || SharedConfiguration.runningLocalPasses(at: now).contains { $0.restoreUsageRuleIDs.contains(ruleID) }
    }

    func availableTemporaryAccessDurations(
        for ruleID: UUID,
        now: Date = Date()
    ) -> [TemporaryAccessDuration] {
        guard let rule = rules.first(where: { $0.id == ruleID }),
              rule.isEnabled,
              rule.lockdownPolicy.allowsTimeExtensions else { return [] }
        let minutesGranted = (liveTimeAllowance(for: ruleID, now: now)?.totalMinutesGranted ?? 0)
            + otherDeviceAllowanceMinutes(for: ruleID, now: now)
        return TimeAllowancePolicy.offeredDurations(
            afterMinutes: minutesGranted,
            maximumMinutes: rule.lockdownPolicy.effectiveMaximumTemporaryAccessMinutes)
    }

    // MARK: Batch temporary access

    /// Where the batch anchors are kept: the app group, device-local.
    var temporaryAccessBatchLedger: any KeyValueLedger { SharedConfiguration.bypassHistoryDefaults }

    /// The passage a request of `minutes` on this group needs now.
    func temporaryAccessWords(for ruleID: UUID, minutes: Int, at now: Date = Date()) -> Int? {
        guard rules.contains(where: { $0.id == ruleID }) else { return nil }
        return TimeAllowancePolicy.passageWordCount(
            oneHour: timeAllowancePassageWordCount(for: ruleID, now: now), forMinutes: minutes)
    }

    /// The enforced temporary-access policy as one comparable string, or nil
    /// when this iPhone has no such rule.
    func temporaryAccessPolicyFingerprint(for ruleID: UUID) -> String? {
        guard let rule = rules.first(where: { $0.id == ruleID }) else { return nil }
        let policy = rule.lockdownPolicy
        let base = policy.temporaryAccessPassageWordCount ?? ruleLockdownConfiguration(for: rule).passageWordCount
        return [policy.allowsTimeExtensions ? "1" : "0", "\(base)",
                "\(policy.effectiveTemporaryAccessWaitMinutes)", "\(policy.effectiveMaximumTemporaryAccessMinutes)",
                policy.temporaryAllowanceResetDays.map(String.init) ?? "-"].joined(separator: "|")
    }

    /// Minutes left in the group's session maximum, every device counted.
    func temporaryAccessRemainingMinutes(for ruleID: UUID, at now: Date = Date()) -> Int {
        guard let rule = rules.first(where: { $0.id == ruleID }), rule.isEnabled,
              rule.lockdownPolicy.allowsTimeExtensions else { return 0 }
        let spent = (liveTimeAllowance(for: ruleID, now: now)?.totalMinutesGranted ?? 0)
            + otherDeviceAllowanceMinutes(for: ruleID, now: now)
        return max(0, rule.lockdownPolicy.effectiveMaximumTemporaryAccessMinutes - spent)
    }

    /// Each newly opened group needs a Screen Time monitor to close it
    /// again. Why `count` more cannot be opened now, or nil when they can.
    func temporaryAccessMonitorRefusal(adding count: Int) -> String? {
        TemporaryAccessBatch.monitorRefusal(required: RuleScheduler.requiredActivityCount(for: deviceEnforcedRules),
                                            adding: count, maximum: RuleScheduler.maximumConcurrentActivities)
    }

    /// Adds a group to an access already open on another group, until
    /// `until` (that access's end) or the group's own session limit,
    /// whichever is first. No passage: the host has checked the group is
    /// strictly weaker than the anchor. Every gate a single request has
    /// still applies here, and the grant is recorded like any other (session
    /// spend, one grant, backoff, shared ledger, bypass history).
    func grantBatchAddOn(for ruleID: UUID, until: Date, anchorName: String, at now: Date = Date()) -> RuleTimeAllowance? {
        guard TimedLockdownSession.expirations(SharedConfiguration.loadTimedLockdowns(), at: CloudTrustedTime.now())[ruleID] == nil else {
            errorMessage = "This group is held by a lockdown."
            return nil
        }
        guard let rule = rules.first(where: { $0.id == ruleID }), rule.isEnabled,
              rule.lockdownPolicy.allowsTimeExtensions else {
            errorMessage = "Additional time is not enabled for this rule."
            return nil
        }
        guard SharedConfiguration.liveTimeAllowance(for: ruleID, at: now) == nil,
              liveTimeAllowance(for: ruleID, now: now) == nil else {
            errorMessage = "\(rule.name) already has temporary access."
            return nil
        }
        let sharedMinutes = otherDeviceAllowanceMinutes(for: ruleID, now: now)
        let budget = max(0, rule.lockdownPolicy.effectiveMaximumTemporaryAccessMinutes - sharedMinutes)
        let minutes = min(TemporaryAccessBatch.remainingMinutes(until: until, now: now), budget)
        guard minutes >= 1 else {
            errorMessage = "\(rule.name) can no longer be added: the access it would join has ended, or no time is left in its own session."
            return nil
        }
        if let refusal = temporaryAccessMonitorRefusal(adding: 1) {
            errorMessage = refusal
            return nil
        }
        let allowance = RuleTimeAllowance(
            ruleID: ruleID,
            expiresAt: min(until, now.addingTimeInterval(TimeInterval(minutes) * 60)),
            totalMinutesGranted: sharedMinutes + minutes,
            grantCount: 1,
            restoreUsageShield: usageShieldIsUpOrHeldOff(ruleID, at: now)
        )
        var storedAllowances = SharedConfiguration.loadRuleTimeAllowances()
        storedAllowances[ruleID] = allowance
        ruleTimeAllowances = storedAllowances
        SharedConfiguration.saveRuleTimeAllowances(storedAllowances)
        synchronize()
        // Rebuilding may reject the expiry monitor and revoke this grant.
        guard let granted = SharedConfiguration.liveTimeAllowance(for: ruleID, at: now) else {
            if errorMessage == nil { errorMessage = "\(rule.name) could not be added because Screen Time would not schedule its end." }
            return nil
        }
        if let days = rule.lockdownPolicy.temporaryAllowanceResetDays {
            SharedConfiguration.recordAllowanceBackoff(for: ruleID, resetDays: days, at: now)
        }
        publishTemporaryAccessSpend(for: ruleID, now: now)
        BypassHistoryStore.record([BypassEvent(id: UUID(), groupID: ruleID, groupName: rule.name,
            grantedAt: now, expiresAt: granted.expiresAt, grantedMinutes: minutes, source: .app, intent: nil,
            reflection: "Added to \(anchorName)'s temporary access.")],
            defaults: SharedConfiguration.bypassHistoryDefaults, at: now)
        return granted
    }

    func refreshPendingTemporaryAccessRequest(now: Date = Date()) {
        pendingTemporaryAccessRequest = ShieldTemporaryAccessCoordinator.loadPendingRequest(now: now)
    }

    func clearPendingTemporaryAccessRequest(id: UUID) {
        ShieldTemporaryAccessCoordinator.clearPendingRequest(id: id)
        if pendingTemporaryAccessRequest?.id == id {
            pendingTemporaryAccessRequest = nil
        }
    }

    /// Revalidates the shield's device-local request before granting access. A
    /// stale sheet cannot target a different rule or consume a newer request.
    @discardableResult
    func grantPendingTemporaryAccess(
        requestID: UUID,
        for ruleID: UUID,
        duration selectedDuration: TemporaryAccessDuration? = nil,
        verifiedWordCount: Int? = nil,
        intent: BypassEvent.Intent? = nil,
        reflection: String? = nil,
        now: Date = Date()
    ) -> Bool {
        guard let request = ShieldTemporaryAccessCoordinator.loadPendingRequest(now: now),
              request.id == requestID,
              request.eligibleRuleIDs.contains(ruleID),
              let duration = request.duration ?? selectedDuration
        else {
            errorMessage = "This temporary access request expired or no longer matches that rule."
            refreshPendingTemporaryAccessRequest(now: now)
            return false
        }
        guard rules.contains(where: { $0.id == ruleID }),
              ShieldTemporaryAccessCoordinator.currentlyEnforcedRuleIDs(in: rules).contains(ruleID),
              liveTimeAllowance(for: ruleID, now: now) == nil
        else {
            errorMessage = "That rule is no longer the active blocker for this request."
            clearPendingTemporaryAccessRequest(id: request.id)
            return false
        }
        guard grantTimeAllowance(for: ruleID, duration: duration, verifiedWordCount: verifiedWordCount,
                                 intent: intent, reflection: reflection, now: now) else { return false }
        clearPendingTemporaryAccessRequest(id: request.id)
        return true
    }

    func refreshTimeAllowances(now: Date = Date()) {
        ruleTimeAllowances = SharedConfiguration.loadRuleTimeAllowances()
        let expired = ruleTimeAllowances.values.filter { !$0.isActive(at: now) }
        guard !expired.isEmpty else { return }
        for allowance in expired {
            ruleTimeAllowances[allowance.ruleID] = nil
            if allowance.restoreUsageShield,
               let rule = deviceEnforcedRules.first(where: { $0.id == allowance.ruleID && $0.isEnabled && $0.usageLimitEnabled }) {
                EnforcementEngine.apply(
                    rule,
                    to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: rule.id).storeName)
                )
            }
        }
        SharedConfiguration.saveRuleTimeAllowances(ruleTimeAllowances)
    }

    @discardableResult
    func cancelTemporaryPause(for ruleID: UUID) -> Bool {
        // A pending grant is cancelled the same way; it only strengthens.
        guard liveTimeAllowance(for: ruleID) != nil else { return false }
        removeTimeAllowance(ruleID)
        synchronize()
        return true
    }

    private func removeTimeAllowance(_ ruleID: UUID) {
        var storedAllowances = SharedConfiguration.loadRuleTimeAllowances()
        guard let removed = storedAllowances.removeValue(forKey: ruleID) else { return }
        ruleTimeAllowances = storedAllowances
        SharedConfiguration.saveRuleTimeAllowances(storedAllowances)
        // The minutes stop counting against the other devices, but the grant
        // that bought them still cost a passage and keeps counting.
        let history = SharedConfiguration.allowanceBackoffHistory(for: ruleID)
        temporaryAccessCloudStore.releasePause(
            rule: ruleID,
            backoffGrants: history?.grants ?? 0,
            backoffStartedAt: history?.startedAt ?? Date()
        )
        if removed.restoreUsageShield,
           let rule = deviceEnforcedRules.first(where: { $0.id == ruleID && $0.isEnabled && $0.usageLimitEnabled }) {
            EnforcementEngine.apply(
                rule,
                to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: ruleID).storeName)
            )
        }
    }

    func refreshAuthorizationAndEnforcement() {
        authorizationStatus = authorizationCenter.authorizationStatus
        refreshSharedTemporaryAccess()
        refreshLockdown()
        refreshRuleLockdowns()
        refreshTimeAllowances()
        syncICloudPreferences()
        guard isAuthorized else {
            antiUninstallEnabled = false
            return
        }

        if SharedConfiguration.antiUninstallEnabled {
            EnforcementEngine.setAntiUninstall(true)
            antiUninstallEnabled = true
        }
        updateSystemHardening()
        synchronize()
    }

    func synchronize() {
        guard isAuthorized else { return }
        clearFinishedLocalPasses()
        let now = CloudTrustedTime.now()
        let report = scheduler.rebuildMonitoringReport(for: deviceEnforcedRules, appDefault: lockdownConfiguration, lockdownNow: now)
        let failures = report.errors
        monitorBudgetUnmonitored = report.unmonitoredRuleIDs
        clearShieldsOfGroupsOffThisDevice()
        timedLockdowns = SharedConfiguration.loadTimedLockdowns()
        lockdownMonitoringFailures = scheduler.unmonitoredLockdowns(at: now)
        // Groups that were switched off, and every group belonging to a Retreat
        // that has ended, keep shield stores the compiled rules no longer name.
        // Nothing else will ever lift those.
        scheduler.sweepUnenforcedShieldStores(document: cloudDocument)
        refreshTimeAllowances()
        if !failures.isEmpty {
            errorMessage = failures.joined(separator: "\n")
        }
    }

    // MARK: - Screen Time monitor budget

    private func monitorJobs(_ rules: [BlockingRule]) -> [MonitorBudget.Job] {
        rules.filter(\.isEnabled).flatMap { rule in
            rule.windows.map { MonitorBudget.Job(ruleID: rule.id, windowID: $0.id,
                priority: MonitorPriority(rule.lockdownPolicy.configuration(appDefault: lockdownConfiguration))) }
        }
    }

    /// The slots left for time blocks after lockdown sessions, open
    /// allowances and the shared usage monitor, as `rebuildMonitoring` plans.
    private func estimatedWindowMonitorCapacity(for rules: [BlockingRule], at now: Date) -> Int {
        let enabled = rules.filter(\.isEnabled)
        let ids = Set(enabled.map(\.id))
        let lockdowns = SharedConfiguration.loadTimedLockdowns().filter { $0.isActive(at: now) }.count
        let allowances = SharedConfiguration.loadRuleTimeAllowances().values.filter { $0.isActive(at: now) && ids.contains($0.ruleID) }.count
        let plan = ActivityMonitorCapacityPlan(maximumActivities: RuleScheduler.maximumConcurrentActivities,
            occupiedActivities: lockdowns, allowanceCount: allowances,
            needsUsageActivity: enabled.contains(where: \.usageLimitEnabled),
            windowCount: enabled.reduce(0) { $0 + $1.windows.count })
        return plan.availableActivities - plan.scheduledAllowanceCount - (plan.schedulesUsage ? 1 : 0)
    }

    // MARK: - Groups on this iPhone

    private static var deviceRuleLedger: UserDefaults {
        UserDefaults(suiteName: SharedConfiguration.appGroupIdentifier) ?? .standard
    }

    /// `rules` stays complete so every lock comparison still sees groups that
    /// are off this device; only what Screen Time is asked to enforce shrinks.
    var deviceEnforcedRules: [BlockingRule] { deviceRules.enforced(rules, id: \.id) }

    /// Rebuilding monitoring stops the monitors of a group left off this
    /// device, but a shield already applied by its window or usage limit
    /// stays until something clears its store.
    private func clearShieldsOfGroupsOffThisDevice() {
        for rule in rules where !deviceRules.enforces(rule.id) {
            var stores = rule.windows.map { MonitorDescriptor.window(ruleID: rule.id, windowID: $0.id).storeName }
            stores.append(MonitorDescriptor.usage(ruleID: rule.id).storeName)
            for store in stores where EnforcementEngine.shieldIsConfigured(storeNamed: store) {
                EnforcementEngine.clear(storeNamed: store)
            }
        }
    }

    private func markLocallyCreated(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        ids.forEach { deviceRules.observeLocalCreation($0) }
        DeviceRuleSelectionStore.save(deviceRules, to: Self.deviceRuleLedger)
    }

    /// Only this group's own change unlock. A group without change
    /// protection is already unlocked; the app-wide lock being off or unlocked
    /// does not unlock a group that has its own lock. A group not yet compiled
    /// here counts as locked.
    func canRemoveGroupFromDevice(_ id: UUID) -> Bool {
        DeviceRuleRemovalGate.canRemove(
            groupUnlocked: rules.contains(where: { $0.id == id }) && !isRuleEditingLocked(id)
        )
    }

    /// Set by the setup answer when it could not leave every chosen group off.
    private(set) var deviceSetupNotice: String?

    @discardableResult
    func addGroupToDevice(_ id: UUID) -> Bool {
        guard baseline.blockingGroups.contains(where: { $0.id == id }) else { return false }
        deviceRules.add(id)
        DeviceRuleSelectionStore.save(deviceRules, to: Self.deviceRuleLedger)
        synchronize()
        return true
    }

    @discardableResult
    func removeGroupFromDevice(_ id: UUID) -> Bool {
        guard baseline.blockingGroups.contains(where: { $0.id == id }) else { return false }
        guard deviceRules.enforces(id) else { return true }
        guard canRemoveGroupFromDevice(id) else {
            errorMessage = DeviceRuleRemovalGate.refusal
            return false
        }
        deviceRules.remove(id)
        DeviceRuleSelectionStore.save(deviceRules, to: Self.deviceRuleLedger)
        TamperJournal.shared.record(.groupRemovedFromDevice, detail: "group=\(id.uuidString)")
        synchronize()
        return true
    }

    /// Only decides what happens to groups this iPhone has not seen yet.
    func setAddsNewGroupsToDevice(_ enabled: Bool) {
        deviceRules.addsNewGroups = enabled
        DeviceRuleSelectionStore.save(deviceRules, to: Self.deviceRuleLedger)
    }

    /// The one-time setup answer. Only groups that are not locked can be
    /// left off by it; a locked group stays on until its own unlock is done.
    @discardableResult
    func completeDeviceRuleSetup(included: Set<UUID>, addsNewGroups: Bool) -> Bool {
        let available = baseline.blockingGroups.map(\.id)
        guard let leftOff = deviceRules.completeSetup(available: available, included: included,
                                                      addsNewGroups: addsNewGroups, removable: canRemoveGroupFromDevice) else {
            errorMessage = "This iPhone's groups were already chosen. Change them in Settings."
            return false
        }
        DeviceRuleSelectionStore.save(deviceRules, to: Self.deviceRuleLedger)
        let kept = Set(available).subtracting(included).subtracting(leftOff)
        deviceSetupNotice = DeviceRuleRemovalGate.keptLockedMessage(
            names: baseline.blockingGroups.filter { kept.contains($0.id) }.map(\.name), device: "iPhone")
        TamperJournal.shared.record(.deviceSetupAnswered,
            detail: "left_off=\(leftOff.count) kept_locked=\(kept.count) adds_new=\(addsNewGroups)")
        synchronize()
        return true
    }

    // MARK: - Portable activity architecture

    func localSelection(for activityGroupID: UUID) -> FamilyActivitySelection {
        ActivityGroupSelectionPersistence.selection(for: activityGroupID)
    }

    @discardableResult
    func deleteActivityGroup(_ value: CloudActivityGroup) -> Bool {
        var document = cloudDocument
        document.deleteActivityGroup(id: value.id)
        guard commitArchitectureDocument(document, status: "Activity Group deleted") else {
            return false
        }
        ActivityGroupSelectionPersistence.remove(value.id)
        return true
    }

    /// Adds a ready-made Blocking Group (and any Activity Groups it needs).
    /// On iPhone the preset's websites apply immediately; apps and categories
    /// can be added to its Activity Groups with the Screen Time picker.
    @discardableResult
    func installPreset(_ preset: HoldfastPresets.BlockingPreset) -> Bool {
        var document = cloudDocument
        let before = Set(document.baseline.blockingGroups.map(\.id))
        HoldfastPresets.install(preset, into: &document)
        let created = Set(document.baseline.blockingGroups.map(\.id)).subtracting(before)
        return commitArchitectureDocument(document, status: "\(preset.name) added", locallyCreated: created)
    }

    @discardableResult
    func saveBlockingGroup(_ value: CloudBlockingGroup) -> Bool {
        var document = cloudDocument
        var group = value
        group.name = normalizedName(group.name, fallback: "Blocking group")
        group.modifiedAt = Date()
        group.activityGroupIDs = Array(Set(group.activityGroupIDs))
        guard group.targets != nil || !group.activityGroupIDs.isEmpty else {
            errorMessage = "Add this Blocking Group's apps or websites before saving."
            return false
        }
        let isNew = !document.baseline.blockingGroups.contains { $0.id == group.id }
        if let index = document.baseline.blockingGroups.firstIndex(where: { $0.id == group.id }) {
            document.baseline.blockingGroups[index] = group
        } else {
            document.baseline.blockingGroups.append(group)
        }
        document.baseline.modifiedAt = group.modifiedAt
        return commitArchitectureDocument(
            document,
            status: "Blocking Group saved",
            locallyCreated: isNew ? [group.id] : [],
            allowingDisabledAdditionID: isNew && !group.isEnabled ? group.id : nil
        )
    }

    func selectionForBlockingGroup(_ group: CloudBlockingGroup) -> FamilyActivitySelection {
        if let direct = BlockingGroupSelectionPersistence.selection(for: group.id) { return direct }
        if let source = group.sourceBlockingGroupID,
           let direct = BlockingGroupSelectionPersistence.selection(for: source) { return direct }
        var combined = FamilyActivitySelection()
        for id in group.activityGroupIDs {
            let selection = ActivityGroupSelectionPersistence.selection(for: id)
            combined.applicationTokens.formUnion(selection.applicationTokens)
            combined.categoryTokens.formUnion(selection.categoryTokens)
            combined.webDomainTokens.formUnion(selection.webDomainTokens)
        }
        return combined
    }

    func saveBlockingGroup(_ value: CloudBlockingGroup, selection: FamilyActivitySelection) -> Bool {
        let previous = BlockingGroupSelectionPersistence.data(for: value.id)
        var group = value
        if group.targets == nil { group = group.owningTargets(from: activityGroups, containerPolicy: baseline.modificationPolicy) }
        group.targets?.deviceLocalSelectionCount = selection.applicationTokens.count + selection.categoryTokens.count + selection.webDomainTokens.count
        BlockingGroupSelectionPersistence.save(selection, for: group.id)
        guard saveBlockingGroup(group) else {
            BlockingGroupSelectionPersistence.restore(previous, for: group.id)
            return false
        }
        return true
    }

    @discardableResult
    func deleteBlockingGroup(_ value: CloudBlockingGroup) -> Bool {
        var document = cloudDocument
        document.baseline.blockingGroups.removeAll { $0.id == value.id }
        document.baseline.modifiedAt = Date()
        return commitArchitectureDocument(document, status: "Blocking Group deleted")
    }

    @discardableResult
    func saveRetreat(
        id: UUID? = nil,
        name: String,
        goal: String,
        plannedStart: Date,
        plannedEnd: Date,
        sourceBlockingGroups: [CloudBlockingGroup],
        modificationPolicy: CloudRuleLockdownPreference,
        startImmediately: Bool
    ) -> Bool {
        var document = cloudDocument
        guard !sourceBlockingGroups.isEmpty else {
            errorMessage = "A Retreat must contain at least one Blocking Group."
            return false
        }
        let now = CloudTrustedTime.now()
        var retreat: CloudRetreat
        var authorizedEditID: UUID?
        if let id, let index = document.retreats.firstIndex(where: { $0.id == id }) {
            retreat = document.retreats[index]
            let original = retreat
            let clampedEnd = max(plannedStart.addingTimeInterval(60), plannedEnd)
            let retreatGroups = CloudRetreatGroupVersioning.versionedGroups(
                from: sourceBlockingGroups,
                replacing: retreat.currentVersion?.blockingGroups ?? [],
                at: now
            )
            retreat.name = normalizedName(name, fallback: "Retreat")
            retreat.goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
            retreat.plannedStart = plannedStart
            retreat.plannedEnd = clampedEnd
            retreat.appendVersion(
                blockingGroups: retreatGroups,
                modificationPolicy: modificationPolicy,
                at: now
            )
            if startImmediately { retreat.start(at: now) }
            // Shortening a running Retreat, dropping or loosening one of its
            // groups, or lowering its change policy all release enforcement
            // exactly as ending it early does, so they pass the same gate
            // rather than slipping past it as an ordinary edit.
            if CloudRetreatEarlyEndGate.weakensActiveRetreat(
                original, proposed: retreat,
                activityGroups: document.activityGroups,
                appDefault: retreatAppDefaultPolicy
            ) {
                let authorized: Bool
                if case .unlocked = retreatUnlockPhase(for: original.id, now: now) {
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
                    return false
                }
                if CloudRetreatEarlyEndGate.policy(for: original, appDefault: retreatAppDefaultPolicy).requiresAuthorization {
                    authorizedEditID = original.id
                }
            }
            document.retreats[index] = retreat
        } else {
            let retreatGroups = CloudRetreatGroupVersioning.versionedGroups(
                from: sourceBlockingGroups,
                replacing: [],
                at: now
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
                at: now
            )
            if startImmediately { retreat.start(at: now) }
            document.retreats.append(retreat)
        }
        return commitArchitectureDocument(
            document,
            status: startImmediately
                ? (retreat.state == .scheduled ? "Retreat scheduled" : "Retreat active")
                : (retreat.state == .draft ? "Retreat draft saved" : "Retreat changes saved"),
            authorizedRetreatEditID: authorizedEditID
        )
    }

    @discardableResult
    func finishRetreat(_ id: UUID, early: Bool = true, now: Date = CloudTrustedTime.now()) -> Bool {
        var document = cloudDocument
        guard let index = document.retreats.firstIndex(where: { $0.id == id }) else { return false }
        let retreat = document.retreats[index]
        let policy = CloudRetreatEarlyEndGate.policy(for: retreat, appDefault: retreatAppDefaultPolicy)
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
        let committed = commitArchitectureDocument(
            document,
            status: "Retreat ended",
            authorizedEarlyEndRetreatID: early && policy.requiresAuthorization ? id : nil
        )
        if committed {
            retreatUnlockProcesses[id] = nil
            SharedConfiguration.saveRetreatUnlockProcesses(retreatUnlockProcesses)
            refreshRetreatLockdowns(now: now)
        }
        return committed
    }

    @discardableResult
    func recreateRetreat(_ source: CloudRetreat) -> Bool {
        var document = cloudDocument
        document.retreats.append(source.recreatedDraft())
        return commitArchitectureDocument(document, status: "Retreat recreated as draft")
    }

    private func bootstrapPortableArchitecture() {
        try? cloudStore.publishAppDefaultPolicyIfNeeded()
        var document = (try? cloudStore.load()) ?? CloudPreferencesDocument()
        if document.activityGroups.isEmpty,
           document.baseline.blockingGroups.isEmpty,
           !rules.isEmpty {
            rules.map(CloudRuleBridge.cloudPreference(from:)).forEach { document.merge(rule: $0) }
        }
        document.migrateLegacyRulesIfNeeded()
        for rule in rules {
            ActivityGroupSelectionPersistence.seedLegacySelection(rule.selectionData, for: rule.id)
        }
        applyArchitectureDocument(document)
    }

    @discardableResult
    private func commitArchitectureDocument(
        _ source: CloudPreferencesDocument,
        status: String,
        locallyCreated: Set<UUID> = [],
        allowingDisabledAdditionID: UUID? = nil,
        authorizedEarlyEndRetreatID: UUID? = nil,
        authorizedRetreatEditID: UUID? = nil
    ) -> Bool {
        let isSafeDisabledAddition = allowingDisabledAdditionID.map {
            isOnlyDisabledBlockingGroupAddition(source, id: $0)
        } ?? false
        let comparisonDate = CloudTrustedTime.now()
        var document = source
        document.reconcileRetreatLifecycles(at: comparisonDate)
        document.rebuildLegacyRuleProjection(at: comparisonDate)
        let proposedRules = localRuleProjection(from: document, at: comparisonDate)
        let acceptedRules: [BlockingRule]
        if let authorizedEarlyEndRetreatID,
           isOnlyAuthorizedEarlyRetreatEnd(source, id: authorizedEarlyEndRetreatID) {
            acceptedRules = proposedRules
        } else if let authorizedRetreatEditID,
                  isOnlyRetreatChange(source, id: authorizedRetreatEditID) {
            // The Retreat's own change policy was satisfied for this edit;
            // its copies are not separately locked on top of it.
            acceptedRules = proposedRules
        } else if architectureChangeIsAllowed(
            proposedRules,
            proposedDocument: document,
            at: comparisonDate
        ) {
            acceptedRules = preservingUnchangedLockedProjections(
                proposedRules,
                proposedDocument: document,
                at: comparisonDate
            )
        } else if isSafeDisabledAddition,
                  let additionID = allowingDisabledAdditionID,
                  let addedRule = proposedRules.first(where: { $0.id == additionID && !$0.isEnabled }) {
            // A disabled group cannot alter current enforcement. Preserve every
            // existing local projection byte-for-byte if rebuilding legacy
            // projections would otherwise make this additive draft look like a
            // weakening of an unrelated locked group.
            acceptedRules = rules.filter { $0.id != additionID } + [addedRule]
        } else {
            errorMessage = architectureChangeRejectionMessage(proposedRules, proposedDocument: document, at: comparisonDate)
            return false
        }
        // A save may not take a monitor away from a locked group that has one.
        let pushedOut = MonitorBudget.lockedGroupsPushedOut(
            before: monitorJobs(deviceRules.enforced(rules, id: \.id)),
            after: monitorJobs(deviceRules.enforced(acceptedRules, id: \.id)),
            capacity: estimatedWindowMonitorCapacity(for: deviceRules.enforced(acceptedRules, id: \.id), at: comparisonDate)
        )
        guard pushedOut.isEmpty else {
            errorMessage = MonitorBudget.refusal(
                names: acceptedRules.filter { pushedOut.contains($0.id) }.map(\.name),
                maximum: RuleScheduler.maximumConcurrentActivities)
            return false
        }
        do {
            try cloudStore.save(document)
            try SharedConfiguration.saveRules(acceptedRules)
            markLocallyCreated(locallyCreated)
            applyArchitectureDocument(document, projectedRules: acceptedRules)
            refreshRuleLockdowns()
            updateSystemHardening()
            synchronize()
            cloudSyncStatus = status
            return true
        } catch {
            cloudSyncStatus = "Sync failed"
            errorMessage = "Could not save the Blocking Groups: \(error.localizedDescription)"
            return false
        }
    }

    private func isOnlyAuthorizedEarlyRetreatEnd(
        _ proposed: CloudPreferencesDocument,
        id: UUID
    ) -> Bool {
        guard let proposedRetreat = proposed.retreats.first(where: { $0.id == id }),
              proposedRetreat.state == .endedEarly,
              let existingIndex = cloudDocument.retreats.firstIndex(where: { $0.id == id }),
              cloudDocument.retreats[existingIndex].state == .active
        else { return false }
        var expected = cloudDocument
        expected.retreats[existingIndex].finish(early: true, at: proposedRetreat.modifiedAt)
        return proposed == expected
    }

    /// True when `proposed` differs from the saved document only in this one
    /// running Retreat, so an authorization for it cannot release anything else.
    private func isOnlyRetreatChange(_ proposed: CloudPreferencesDocument, id: UUID) -> Bool {
        guard let proposedRetreat = proposed.retreats.first(where: { $0.id == id }),
              let index = cloudDocument.retreats.firstIndex(where: { $0.id == id }),
              cloudDocument.retreats[index].state == .active
        else { return false }
        var expected = cloudDocument
        expected.retreats[index] = proposedRetreat
        return proposed == expected
    }

    private func isOnlyDisabledBlockingGroupAddition(
        _ proposed: CloudPreferencesDocument,
        id: UUID
    ) -> Bool {
        guard !cloudDocument.baseline.blockingGroups.contains(where: { $0.id == id }),
              let addition = proposed.baseline.blockingGroups.first(where: { $0.id == id }),
              !addition.isEnabled,
              proposed.activityGroups == cloudDocument.activityGroups,
              proposed.retreats == cloudDocument.retreats,
              proposed.timeWindowTemplates == cloudDocument.timeWindowTemplates,
              proposed.activityGroupTombstones == cloudDocument.activityGroupTombstones,
              proposed.tombstones == cloudDocument.tombstones,
              proposed.baseline.id == cloudDocument.baseline.id,
              proposed.baseline.modificationPolicy == cloudDocument.baseline.modificationPolicy
        else { return false }

        return proposed.baseline.blockingGroups.filter { $0.id != id }
            == cloudDocument.baseline.blockingGroups
    }

    private func applyArchitectureDocument(
        _ source: CloudPreferencesDocument,
        projectedRules: [BlockingRule]? = nil
    ) {
        var document = source
        document.migrateLegacyRulesIfNeeded()
        document.migrateBlockingGroupOwnership()
        captureOwnedSelections(in: document)
        document.reconcileRetreatLifecycles()
        document.rebuildLegacyRuleProjection()
        cloudDocument = document
        activityGroups = document.activityGroups.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        baseline = document.baseline
        retreats = document.retreats.sorted { $0.modifiedAt > $1.modifiedAt }
        timeWindowTemplates = document.timeWindowTemplates.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        rules = projectedRules ?? localRuleProjection(from: document)
        // After `rules`, so a new group's own lock is known when deciding
        // whether "don't add new groups" may leave it off.
        if deviceRules.observe(baseline.blockingGroups.map(\.id), removable: canRemoveGroupFromDevice) {
            DeviceRuleSelectionStore.save(deviceRules, to: Self.deviceRuleLedger)
        }
    }

    private func captureOwnedSelections(in document: CloudPreferencesDocument) {
        let groups = document.baseline.blockingGroups + document.retreats.flatMap { retreat in
            retreat.versions.flatMap(\.blockingGroups)
        }
        for group in groups where group.targets != nil && BlockingGroupSelectionPersistence.data(for: group.id) == nil {
            let sourceAvailable = group.sourceBlockingGroupID.flatMap { BlockingGroupSelectionPersistence.data(for: $0) } != nil
            guard sourceAvailable || group.activityGroupIDs.contains(where: { ActivityGroupSelectionPersistence.hasSelection(for: $0) }) else { continue }
            BlockingGroupSelectionPersistence.save(selectionForBlockingGroup(group), for: group.id)
        }
    }

    private func localRuleProjection(
        from document: CloudPreferencesDocument,
        at date: Date = CloudTrustedTime.now()
    ) -> [BlockingRule] {
        let existingByID = Dictionary(
            rules.map { ($0.id, $0) },
            uniquingKeysWith: { current, candidate in
                current.preferenceModifiedAt >= candidate.preferenceModifiedAt ? current : candidate
            }
        )
        var blockingByID = Dictionary(
            document.baseline.blockingGroups.map { ($0.id, $0) },
            uniquingKeysWith: { current, candidate in
                current.modifiedAt >= candidate.modifiedAt ? current : candidate
            }
        )
        for retreat in document.retreats where retreat.isActive(at: date) {
            for group in retreat.currentVersion?.blockingGroups ?? [] {
                blockingByID[group.id] = group
            }
        }

        // "App default" groups resolve against this iPhone's own app-wide
        // protection, live, as native rules always have; they no longer
        // collapse to "none" on the way through the synced document.
        return document.compiledRulesResolvingAppDefaultLive(at: date, localAppDefault: retreatAppDefaultPolicy).map { cloud in
            var rule = CloudRuleBridge.applying(cloud, to: existingByID[cloud.id])
            if let group = blockingByID[cloud.id] {
                rule.selection = selectionForBlockingGroup(group)
            }
            return rule
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Copies held only by Retreats whose planned end has passed by trusted
    /// time. Their leaving is the Retreat ending as planned; without this a
    /// locked copy would refuse every later edit and sync, and keep blocking.
    private func releasedByFinishedRetreats(_ proposedDocument: CloudPreferencesDocument) -> Set<UUID> {
        CloudPreferencesDocument.ruleIDsReleasedByFinishedRetreats(
            current: cloudDocument, proposed: proposedDocument, trustedNow: CloudTrustedTime.now())
    }

    /// A Retreat that starts or ends while the app is open is applied at once
    /// rather than at the next foreground or iCloud change.
    func reconcileRetreatBoundaries(now: Date = CloudTrustedTime.now()) {
        guard cloudDocument.retreats.contains(where: {
            ($0.state == .active && $0.plannedEnd <= now) || ($0.state == .scheduled && $0.plannedStart <= now)
        }) else { return }
        syncICloudPreferences()
    }

    private func architectureChangeIsAllowed(
        _ proposedRules: [BlockingRule],
        proposedDocument: CloudPreferencesDocument,
        at date: Date
    ) -> Bool {
        guard Set(proposedRules.map(\.id)).count == proposedRules.count else {
            return false
        }
        let proposedByID = Dictionary(uniqueKeysWithValues: proposedRules.map { ($0.id, $0) })
        let released = releasedByFinishedRetreats(proposedDocument)
        for existing in rules where isRuleEditingLocked(existing.id) && !released.contains(existing.id) {
            guard let proposed = proposedByID[existing.id] else { return false }
            if !RuleRestrictionEvaluator.requiresArchitectureUnlock(
                existing: existing,
                proposed: proposed,
                portableDefinitionUnchanged: portableRuleDefinitionIsUnchanged(existing.id, proposedDocument: proposedDocument, at: date),
                portableTargetsSameOrStricter: portableTargetsAreSameOrStricter(existing.id, proposedDocument: proposedDocument, at: date),
                appDefaultLockdown: lockdownConfiguration
            ) { continue }
            return false
        }
        return true
    }

    /// Recompiling an unrelated architectural object can normalize legacy
    /// metadata even when the locked portable definition is unchanged. Keep
    /// the exact accepted rule bytes in that case instead of silently rewriting
    /// a locked group while admitting an additive Retreat.
    private func preservingUnchangedLockedProjections(
        _ proposedRules: [BlockingRule],
        proposedDocument: CloudPreferencesDocument,
        at date: Date
    ) -> [BlockingRule] {
        let existingByID = Dictionary(
            rules.map { ($0.id, $0) },
            uniquingKeysWith: { current, candidate in
                current.preferenceModifiedAt >= candidate.preferenceModifiedAt ? current : candidate
            }
        )
        return proposedRules.map { proposed in
            guard let existing = existingByID[proposed.id],
                  isRuleEditingLocked(existing.id),
                  proposed != existing,
                  RuleRestrictionEvaluator.compare(
                    existing: existing,
                    proposed: proposed,
                    appDefaultLockdown: lockdownConfiguration
                  ) == .equivalent,
                  portableRuleDefinitionIsUnchanged(
                    existing.id,
                    proposedDocument: proposedDocument,
                    at: date
                  )
            else { return proposed }
            return existing
        }
    }

    private func portableRuleDefinitionIsUnchanged(
        _ id: UUID,
        proposedDocument: CloudPreferencesDocument,
        at date: Date
    ) -> Bool {
        let existing = cloudDocument.compiledRules(at: date, appDefault: CloudAppDefaultPolicy.unprotected).first { $0.id == id }
        let proposed = proposedDocument.compiledRules(at: date, appDefault: CloudAppDefaultPolicy.unprotected).first { $0.id == id }
        return existing != nil && existing == proposed
    }

    private func portableTargetsAreSameOrStricter(_ id: UUID, proposedDocument: CloudPreferencesDocument, at date: Date) -> Bool {
        CloudPortableTargetRestriction.canReplace(
            cloudDocument.compiledRules(at: date, appDefault: CloudAppDefaultPolicy.unprotected).first { $0.id == id },
            with: proposedDocument.compiledRules(at: date, appDefault: CloudAppDefaultPolicy.unprotected).first { $0.id == id }
        )
    }

    private func architectureChangeRejectionMessage(_ proposedRules: [BlockingRule], proposedDocument: CloudPreferencesDocument, at date: Date) -> String {
        guard Set(proposedRules.map(\.id)).count == proposedRules.count else {
            return "The proposed configuration contains duplicate Blocking Group identifiers and was rejected without changing enforcement. Sync again or recreate the duplicated group."
        }
        let proposedByID = Dictionary(uniqueKeysWithValues: proposedRules.map { ($0.id, $0) })
        var affected: [String] = []

        let released = releasedByFinishedRetreats(proposedDocument)
        for existing in rules where isRuleEditingLocked(existing.id) && !released.contains(existing.id) {
            guard let proposed = proposedByID[existing.id] else {
                affected.append("“\(existing.name)”\n• The entire Blocking Group would be removed.")
                continue
            }
            guard RuleRestrictionEvaluator.requiresArchitectureUnlock(
                existing: existing,
                proposed: proposed,
                portableDefinitionUnchanged: portableRuleDefinitionIsUnchanged(existing.id, proposedDocument: proposedDocument, at: date),
                portableTargetsSameOrStricter: portableTargetsAreSameOrStricter(existing.id, proposedDocument: proposedDocument, at: date),
                appDefaultLockdown: lockdownConfiguration
            ) else { continue }
            let reasons = RuleRestrictionEvaluator.unlockRequirementReasons(
                existing: existing,
                proposed: proposed,
                appDefaultLockdown: lockdownConfiguration
            )
            var displayedReasons = reasons.prefix(6).map { "• \($0)" }
            if reasons.count > displayedReasons.count {
                displayedReasons.append("• \(reasons.count - displayedReasons.count) additional protected dimensions would change.")
            }
            let detail = displayedReasons.joined(separator: "\n")
            affected.append("“\(existing.name)”\n\(detail)")
        }

        guard !affected.isEmpty else {
            return "This change would modify a locked Blocking Group without making every affected protection stricter. Complete its unlock process first."
        }
        let heading = affected.count == 1
            ? "The following locked Blocking Group change requires an unlock:"
            : "The following locked Blocking Group changes require an unlock:"
        let instruction = affected.count == 1
            ? "Complete the affected group’s unlock process, then retry during its editing window."
            : "Complete each affected group’s unlock process, then retry during its editing window."
        return heading + "\n\n"
            + affected.joined(separator: "\n\n")
            + "\n\n" + instruction
    }

    private func normalizedName(_ value: String, fallback: String) -> String {
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? fallback : result
    }

    // MARK: - iCloud preferences

    /// Reconciles the portable object graph. Family Controls tokens are restored
    /// from device-local Activity Group storage after the cloud document is
    /// accepted; they are never written into iCloud.
    func syncICloudPreferences() {
        // Independent of whether an unrelated, weakening rule edit is pending.
        defer { reconcileSharedLockdowns() }
        do {
            cloudStore.synchronize()
            var document = try cloudStore.load()
            document.migrateLegacyRulesIfNeeded()
            document.reconcileRetreatLifecycles()
            document.rebuildLegacyRuleProjection()
            let comparisonDate = CloudTrustedTime.now()
            let proposedRules = localRuleProjection(from: document, at: comparisonDate)
            guard architectureChangeIsAllowed(
                proposedRules,
                proposedDocument: document,
                at: comparisonDate
            ) else {
                let proposedByID = Dictionary(
                    proposedRules.map { ($0.id, $0) },
                    uniquingKeysWith: { current, candidate in
                        current.preferenceModifiedAt >= candidate.preferenceModifiedAt ? current : candidate
                    }
                )
                let released = releasedByFinishedRetreats(document)
                pendingCloudRuleIDs = Set(rules.filter {
                    guard isRuleEditingLocked($0.id), !released.contains($0.id) else { return false }
                    guard let proposed = proposedByID[$0.id] else { return true }
                    return RuleRestrictionEvaluator.requiresArchitectureUnlock(
                        existing: $0, proposed: proposed,
                        portableDefinitionUnchanged: portableRuleDefinitionIsUnchanged($0.id, proposedDocument: document, at: comparisonDate),
                        portableTargetsSameOrStricter: portableTargetsAreSameOrStricter($0.id, proposedDocument: document, at: comparisonDate),
                        appDefaultLockdown: lockdownConfiguration
                    )
                }.map(\.id))
                cloudSyncStatus = "Locked architecture change pending"
                return
            }
            let acceptedRules = preservingUnchangedLockedProjections(
                proposedRules,
                proposedDocument: document,
                at: comparisonDate
            )
            applyArchitectureDocument(document, projectedRules: acceptedRules)
            try SharedConfiguration.saveRules(rules)
            saveRuleUnlockProcesses()
            refreshRuleLockdowns()
            updateSystemHardening()
            pendingCloudRuleIDs = []
            cloudSyncStatus = "Synced"
        } catch {
            cloudSyncStatus = "Sync failed"
            errorMessage = "iCloud preference sync failed: \(error.localizedDescription)"
        }
    }

    private func reconcileSharedLockdowns() {
        do {
            var local = SharedConfiguration.loadTimedLockdowns()
            let portable = local.map { session in
                CloudLockdownSession(id: session.id, rules: session.rules.map { rule in
                    var portable = CloudRuleBridge.cloudPreference(from: rule)
                    // Mac app targets are portable but absent from BlockingRule.
                    portable.macApplicationIdentifiers = cloudDocument.compiledRules().first { $0.id == rule.id }?.macApplicationIdentifiers ?? []
                    return portable
                }, startedAt: session.startedAt, endsAt: session.endsAt,
                   exitPolicy: session.sharedExitPolicy ?? CloudLockdownExitPolicy(),
                   earlyExitPassage: session.earlyExitPassage)
            }
            let now = CloudTrustedTime.now()
            let replica = try lockdownCloudStore.reconcile(localSessions: portable, at: now)
            for session in local where replica.cancellations[session.id] != nil {
                try scheduler.endLockdown(session)
            }
            local.removeAll { replica.cancellations[$0.id] != nil }
            let known = Set(local.map(\.id))
            for shared in replica.active(at: now) where !known.contains(shared.id) {
                let snapshots = shared.rules.map { portable in
                    var localRule = CloudRuleBridge.applying(portable, to: rules.first { $0.id == portable.id })
                    if !rules.contains(where: { $0.id == portable.id }) {
                        localRule.selection = BlockingGroupSelectionPersistence.selection(for: portable.id) ?? FamilyActivitySelection()
                    }
                    return localRule
                }
                local.append(TimedLockdownSession(id: shared.id, rules: snapshots, startedAt: shared.startedAt,
                    endsAt: shared.endsAt, earlyExitPassage: shared.earlyExitPassage, sharedExitPolicy: shared.exitPolicy))
            }
            try SharedConfiguration.saveTimedLockdowns(local)
            timedLockdowns = local
            synchronize()
            let missingTargets = activeTimedLockdowns.contains { session in session.rules.contains { snapshot in
                let current = rules.first { $0.id == snapshot.id }
                return snapshot.enforcementMode != .fortressAllowList && snapshot.selectedItemCount == 0 && snapshot.enforcedDomains.isEmpty
                    && current?.enforcementMode != .fortressAllowList && (current?.selectedItemCount ?? 0) == 0 && (current?.enforcedDomains.isEmpty ?? true)
            } }
            lockdownSyncStatus = !isAuthorized ? "Shared lockdowns received. Connect Screen Time to enforce them on this device." :
                !lockdownMonitoringFailures.isEmpty ? "Shared lockdowns received; some could not register with Screen Time. Reopen Holdfast to retry." :
                missingTargets ? "Shared with all devices. Some groups have no iOS targets; select their apps or websites here." :
                "All devices · iCloud delivery may be delayed. Open Holdfast on each iPhone or iPad to reconcile precisely."
            if let pending = lockdownCloudStore.pendingMessage { lockdownSyncStatus = pending }
        } catch {
            lockdownSyncStatus = "Lockdown sync pending: \(error.localizedDescription)"
            // A damaged cloud record must not stop accepted local rules and
            // existing lockdowns from reconciling with Screen Time.
            synchronize()
        }
    }
}

// MARK: - Hall passes and peeks

/// The iPhone host of hall passes and peeks. Use and the running pass live in
/// the app group beside the unlock processes and backoff (out of the person's
/// reach), never in iCloud, the shared temporary-access ledger, the session
/// budget or backoff. One DeviceActivity monitor per running pass restores
/// the shields at its end with the app closed.
extension AppModel {
    var hallPassSettings: CloudHallPassSettings { cloudDocument.effectiveHallPasses }
    var peekSettings: CloudPeekSettings { cloudDocument.effectivePeeks }

    func localPassLedger(_ kind: LocalPassKind) -> LocalPassLedger {
        SharedConfiguration.localPassLedger(kind)
    }

    /// The passes of `kind` in force now (the hall pass; one peek per peeked
    /// group), judged by wall and trusted time both.
    func runningLocalPasses(_ kind: LocalPassKind, at wall: Date = Date()) -> [LocalPass] {
        // Reading never clears a finished pass: the monitor extension needs
        // the record to put the shields back (see `settleFinishedLocalPasses`).
        let trusted = ClockTamperGuard.shared.alternateDate(for: wall)
        return localPassLedger(kind).activePasses().filter { $0.isActive(at: wall, trusted: trusted) }
    }

    /// Clears passes that have ended and puts back the usage shields they
    /// held off; the caller rebuilds, which restores the time blocks. The
    /// monitor extension does the same with the app closed; whichever comes
    /// first removes the record, and the other then finds nothing to do.
    @discardableResult
    private func clearFinishedLocalPasses(at wall: Date = Date()) -> Bool {
        let trusted = ClockTamperGuard.shared.alternateDate(for: wall)
        let finished = LocalPassKind.allCases.flatMap { localPassLedger($0).removeFinished(at: wall, trusted: trusted) }
        for pass in finished {
            for rule in deviceEnforcedRules where rule.isEnabled && rule.usageLimitEnabled && pass.restoreUsageRuleIDs.contains(rule.id) {
                if SharedConfiguration.isLocallyPaused(rule, at: wall) {
                    SharedConfiguration.markLocalPassUsageRestore(ruleID: rule.id, at: wall)
                } else {
                    EnforcementEngine.apply(rule, to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: rule.id).storeName))
                }
            }
        }
        return !finished.isEmpty
    }

    /// Called on every screen refresh: a pass that ended while Holdfast is
    /// open gets its shields back now.
    func settleFinishedLocalPasses() {
        guard clearFinishedLocalPasses() else { return }
        synchronize()
        objectWillChange.send()
    }

    /// The hall pass in force now (for peeks, the first; use `runningLocalPasses`).
    func runningLocalPass(_ kind: LocalPassKind, at wall: Date = Date()) -> LocalPass? {
        runningLocalPasses(kind, at: wall).first
    }

    var runningLocalPasses: [LocalPass] { LocalPassKind.allCases.flatMap { runningLocalPasses($0) } }

    /// The rule this iPhone enforces (a synced loosening still waiting for
    /// this device's unlock does not count yet).
    func allowsLocalPasses(for ruleID: UUID) -> Bool {
        rules.first { $0.id == ruleID }?.lockdownPolicy.effectiveAllowsHallPasses ?? false
    }

    var localPassStorageProblem: String? {
        isAuthorized ? nil : "Allow Screen Time access first."
    }

    /// Records the use, lifts the shields and schedules the end monitor.
    /// Undone (use refunded) if Screen Time will not schedule its end.
    @discardableResult
    func startLocalPass(_ source: LocalPass, bonusCostMinutes: Int? = nil) -> Bool {
        if let problem = localPassStorageProblem {
            errorMessage = problem
            return false
        }
        let title = source.kind.title.lowercased()
        // Each running pass, every peek included, holds a monitor for its end.
        if let refusal = RuleScheduler.localPassSlotRefusal(
            required: RuleScheduler.requiredActivityCount(for: deviceEnforcedRules), kind: source.kind,
            runningPeeks: runningLocalPasses(.peek).count) {
            errorMessage = refusal
            return false
        }
        var pass = source
        // A usage limit already reached stays reached: its shield comes back
        // at the end.
        pass.restoreUsageRuleIDs = pass.ruleIDs.filter { EnforcementEngine.usageShieldIsConfigured(ruleID: $0) }
        let ledger = localPassLedger(pass.kind)
        let previous = ledger.snapshot()
        ledger.start(pass)
        synchronize()
        guard ledger.active(id: pass.id) != nil else {
            // The rebuild already ended it (no monitor): give the use back.
            ledger.restoreUses(previous)
            if errorMessage == nil { errorMessage = "The \(title) could not start because Screen Time would not schedule its end." }
            return false
        }
        let names = Dictionary(rules.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        BypassHistoryStore.record(BypassEvent.hallPass(pass, names: names, bonusCostMinutes: bonusCostMinutes),
                                  defaults: SharedConfiguration.bypassHistoryDefaults, at: Date())
        objectWillChange.send()
        return true
    }

    /// Ends the running pass of `kind` now (no refund): shields come back at once.
    @discardableResult
    func endLocalPass(_ kind: LocalPassKind) -> Bool {
        guard let pass = localPassLedger(kind).end() else { return false }
        for rule in deviceEnforcedRules where rule.isEnabled && rule.usageLimitEnabled && pass.restoreUsageRuleIDs.contains(rule.id) {
            EnforcementEngine.apply(rule, to: ManagedSettingsStore(named: MonitorDescriptor.usage(ruleID: rule.id).storeName))
        }
        synchronize()
        objectWillChange.send()
        return true
    }

    /// Every unexpired bonus peek cost, unioned with iCloud and the local
    /// copy, judged by trusted time.
    func peekPenalties() -> [PeekPenalty] {
        let now = CloudTrustedTime.now()
        return peekPenaltyStore.reconcile(at: now).unexpired(at: now)
    }

    var peekPenaltyDeviceID: UUID { peekPenaltyStore.deviceID }

    /// Records the cost locally, starts the bonus peek like any peek, then
    /// publishes the cost. A peek that cannot start takes its cost back.
    @discardableResult
    func startBonusPeek(_ pass: LocalPass, penalty: PeekPenalty) -> Bool {
        let now = CloudTrustedTime.now()
        peekPenaltyStore.record(penalty, at: now, publish: false)
        guard startLocalPass(pass, bonusCostMinutes: penalty.minutes) else {
            peekPenaltyStore.withdraw(penalty.id, at: now)
            return false
        }
        peekPenaltyStore.reconcile(at: now)
        return true
    }

    /// Changes the synced hall-pass or peek setting.
    @discardableResult
    func updateLocalPassSettings(_ change: (inout CloudPreferencesDocument) -> Void) -> Bool {
        var document = cloudDocument
        change(&document)
        return commitArchitectureDocument(document, status: "Settings saved")
    }
}
