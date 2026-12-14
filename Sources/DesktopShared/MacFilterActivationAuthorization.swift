import Foundation

/// Pure evidence used to authorize the dangerous transition from a disabled
/// Network Extension preference to an enabled one. The app owns the asynchronous
/// work; this type only answers whether all observations belong to the same
/// desired-state generation.
struct MacFilterActivationAttempt: Equatable, Sendable {
    var desiredStateGeneration: UInt64
    var expectedBundleIdentifier: String
    var expectedProviderBuild: String
}

struct MacFilterActivationRuntimeState: Equatable, Sendable {
    var desiredStateGeneration: UInt64
    var wantsBlockingEnabled: Bool
    var isRemoving: Bool
}

struct MacFilterExtensionProperty: Equatable, Sendable {
    var bundleIdentifier: String
    var bundleVersion: String
    var isEnabled: Bool
    var isAwaitingUserApproval: Bool
    var isUninstalling: Bool
}

/// A properties callback can arrive before macOS has finished enabling a newly
/// approved system extension. Only `enabled` is authorization to continue;
/// every other state keeps the Network Extension preference disabled while the
/// app waits for fresh evidence.
enum MacFilterActivationPropertiesState: String, Equatable, Sendable {
    case enabled
    case awaitingUserApproval = "awaiting-user-approval"
    case installedDisabled = "installed-disabled"
    case unavailable
}

enum MacFilterPropertiesProofPhase: Equatable, Sendable {
    /// Proves the exact provider before asynchronous preparation begins.
    case beforePreparation
    /// Proves the exact provider again after this preparation completed and
    /// immediately before an enabled preference may be committed.
    case preparedForEnable(preparationGeneration: UInt64)
}

struct MacFilterDisabledPreferenceProof: Equatable, Sendable {
    fileprivate var desiredStateGeneration: UInt64
}

struct MacFilterExactBuildPropertiesProof: Equatable, Sendable {
    fileprivate var desiredStateGeneration: UInt64
    fileprivate var phase: MacFilterPropertiesProofPhase
}

struct MacFilterPreparationCompletion: Equatable, Sendable {
    fileprivate var desiredStateGeneration: UInt64
    fileprivate var preparationGeneration: UInt64
}

enum MacFilterActivationAuthorization {
    static func propertiesState(
        for attempt: MacFilterActivationAttempt,
        properties: [MacFilterExtensionProperty]
    ) -> MacFilterActivationPropertiesState {
        let exactBuild = properties.filter {
            $0.bundleIdentifier == attempt.expectedBundleIdentifier
                && $0.bundleVersion == attempt.expectedProviderBuild
        }
        if exactBuild.contains(where: {
            $0.isEnabled
                && !$0.isAwaitingUserApproval
                && !$0.isUninstalling
        }) {
            return .enabled
        }
        if exactBuild.contains(where: {
            $0.isAwaitingUserApproval && !$0.isUninstalling
        }) {
            return .awaitingUserApproval
        }
        if exactBuild.contains(where: {
            !$0.isEnabled && !$0.isUninstalling
        }) {
            return .installedDisabled
        }
        return .unavailable
    }

    /// A local assignment of `isEnabled = false` is not evidence. The proof is
    /// issued only after a successful preference load/save callback confirms
    /// that the persisted preference is disabled.
    static func disabledPreferenceProof(
        for attempt: MacFilterActivationAttempt,
        runtime: MacFilterActivationRuntimeState,
        preferenceOperationSucceeded: Bool,
        persistedPreferenceIsEnabled: Bool
    ) -> MacFilterDisabledPreferenceProof? {
        guard isCurrent(attempt, runtime: runtime),
              preferenceOperationSucceeded,
              !persistedPreferenceIsEnabled else {
            return nil
        }
        return MacFilterDisabledPreferenceProof(
            desiredStateGeneration: attempt.desiredStateGeneration
        )
    }

    /// The system-extension activation request must not be submitted until the
    /// disabled Network Extension preference has been confirmed.
    static func canRequestSystemExtensionActivation(
        for attempt: MacFilterActivationAttempt,
        disabledPreferenceProof: MacFilterDisabledPreferenceProof?,
        runtime: MacFilterActivationRuntimeState
    ) -> Bool {
        isCurrent(attempt, runtime: runtime)
            && disabledPreferenceProof?.desiredStateGeneration == attempt.desiredStateGeneration
    }

    /// Converts a properties callback into exact-build proof. A callback from a
    /// superseded desired-state generation is never reusable by the new attempt.
    static func exactBuildPropertiesProof(
        for attempt: MacFilterActivationAttempt,
        disabledPreferenceProof: MacFilterDisabledPreferenceProof?,
        requestStateGeneration: UInt64,
        phase: MacFilterPropertiesProofPhase,
        properties: [MacFilterExtensionProperty],
        runtime: MacFilterActivationRuntimeState
    ) -> MacFilterExactBuildPropertiesProof? {
        guard canRequestSystemExtensionActivation(
            for: attempt,
            disabledPreferenceProof: disabledPreferenceProof,
            runtime: runtime
        ), requestStateGeneration == attempt.desiredStateGeneration else {
            return nil
        }

        guard propertiesState(for: attempt, properties: properties) == .enabled else {
            return nil
        }
        return MacFilterExactBuildPropertiesProof(
            desiredStateGeneration: attempt.desiredStateGeneration,
            phase: phase
        )
    }

    static func canBeginPreparation(
        for attempt: MacFilterActivationAttempt,
        disabledPreferenceProof: MacFilterDisabledPreferenceProof?,
        propertiesProof: MacFilterExactBuildPropertiesProof?,
        runtime: MacFilterActivationRuntimeState
    ) -> Bool {
        guard isCurrent(attempt, runtime: runtime),
              disabledPreferenceProof?.desiredStateGeneration == attempt.desiredStateGeneration,
              propertiesProof?.desiredStateGeneration == attempt.desiredStateGeneration,
              propertiesProof?.phase == .beforePreparation else {
            return false
        }
        return true
    }

    /// Called by the asynchronous preparation callback. Comparing both the
    /// desired-state and preparation generations prevents an old resolver from
    /// authorizing a newer attempt.
    static func preparationCompletion(
        for attempt: MacFilterActivationAttempt,
        disabledPreferenceProof: MacFilterDisabledPreferenceProof?,
        initialPropertiesProof: MacFilterExactBuildPropertiesProof?,
        callbackPreparationGeneration: UInt64,
        currentPreparationGeneration: UInt64,
        runtime: MacFilterActivationRuntimeState
    ) -> MacFilterPreparationCompletion? {
        guard canBeginPreparation(
            for: attempt,
            disabledPreferenceProof: disabledPreferenceProof,
            propertiesProof: initialPropertiesProof,
            runtime: runtime
        ), callbackPreparationGeneration == currentPreparationGeneration else {
            return nil
        }
        return MacFilterPreparationCompletion(
            desiredStateGeneration: attempt.desiredStateGeneration,
            preparationGeneration: callbackPreparationGeneration
        )
    }

    /// Final enabled preference writes require a second exact-build properties
    /// proof obtained after preparation. The initial proof is intentionally
    /// insufficient because the extension may be disabled while DNS or host
    /// mapping preparation is in flight.
    static func canSaveEnabledPreference(
        for attempt: MacFilterActivationAttempt,
        disabledPreferenceProof: MacFilterDisabledPreferenceProof?,
        finalPropertiesProof: MacFilterExactBuildPropertiesProof?,
        preparationCompletion: MacFilterPreparationCompletion?,
        currentPreparationGeneration: UInt64,
        runtime: MacFilterActivationRuntimeState
    ) -> Bool {
        guard isCurrent(attempt, runtime: runtime),
              disabledPreferenceProof?.desiredStateGeneration == attempt.desiredStateGeneration,
              finalPropertiesProof?.desiredStateGeneration == attempt.desiredStateGeneration,
              preparationCompletion?.desiredStateGeneration == attempt.desiredStateGeneration,
              preparationCompletion?.preparationGeneration == currentPreparationGeneration,
              finalPropertiesProof?.phase == .preparedForEnable(
                preparationGeneration: currentPreparationGeneration
              ) else {
            return false
        }
        return true
    }

    private static func isCurrent(
        _ attempt: MacFilterActivationAttempt,
        runtime: MacFilterActivationRuntimeState
    ) -> Bool {
        runtime.wantsBlockingEnabled
            && !runtime.isRemoving
            && runtime.desiredStateGeneration == attempt.desiredStateGeneration
    }
}

// MARK: - Replacing an installed filter (updates and downgrades)

/// Where one bundle build sits relative to another.
enum MacFilterBuildOrder: Equatable, Sendable {
    case older
    case same
    case newer
}

/// `CFBundleVersion` comparison. A build is one or more dot-separated runs of
/// ASCII digits ("122", "1.4.2"); missing trailing components count as zero.
/// Anything else is unparseable, and callers must treat that as "do not
/// replace what is installed".
enum MacFilterBuildVersion {
    static func components(_ raw: String) -> [Int]? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var result: [Int] = []
        for part in parts {
            guard !part.isEmpty,
                  part.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let value = Int(part) else {
                return nil
            }
            result.append(value)
        }
        return result
    }

    /// The order of `candidate` relative to `reference`, or nil when either
    /// cannot be parsed.
    static func order(of candidate: String, relativeTo reference: String) -> MacFilterBuildOrder? {
        guard let lhs = components(candidate), let rhs = components(reference) else { return nil }
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left < right { return .older }
            if left > right { return .newer }
        }
        return .same
    }
}

enum MacFilterReplacementAction: Equatable, Sendable {
    case replace
    case cancel
}

/// What `OSSystemExtensionRequestDelegate.actionForReplacingExtension` answers.
///
/// A newer or identical build replaces the installed one (the same build is
/// needed for re-signed and development copies). An older build is refused so
/// an old app copy cannot swap a newer filter for its own older one, and so is
/// any build that cannot be compared: keeping what is installed is the safe
/// side, because the installed filter stays enabled and keeps enforcing.
enum MacFilterReplacementPolicy {
    static func action(existingBuild: String, proposedBuild: String) -> MacFilterReplacementAction {
        guard let order = MacFilterBuildVersion.order(of: proposedBuild, relativeTo: existingBuild) else {
            return .cancel
        }
        return order == .older ? .cancel : .replace
    }
}

/// How an activation treats a filter that is already installed and running.
///
/// The ordinary activation path first saves the Network Extension preference
/// disabled, so a provider-less enabled preference can never outlive a failed
/// install. Applied to an update, that turned web blocking off whenever macOS
/// failed to swap in the new build. This type decides, from properties and
/// the loaded preference, when the running filter must be left exactly as it
/// is instead, and what to do after macOS answers a replacement.
enum MacFilterReplacementHandoff {
    /// Why an installed filter cannot be replaced or enabled by this app.
    enum InstalledFilterReason: String, Equatable, Sendable {
        /// The installed build is newer than this app's.
        case newerThanApp = "newer-than-app"
        /// One of the two builds is unparseable.
        case incomparableBuild = "incomparable-build"
    }

    enum Plan: Equatable, Sendable {
        /// Nothing running needs preserving (or it is already this build):
        /// the proven disable, activate, verify, enable path.
        case standardActivation
        /// An older build is enabled and its preference is on. Ask macOS to
        /// replace it without touching the preference, so the old filter keeps
        /// enforcing until the new one has demonstrably taken over.
        case replaceKeepingRunningFilter(runningBuild: String)
        /// The running filter is newer than (or not comparable with) this app
        /// and its preference is on. Leave the filter and its configuration
        /// alone: it keeps its own rules.
        case keepInstalledFilter(runningBuild: String, reason: InstalledFilterReason)
        /// A newer or incomparable build is installed but not running. This
        /// app cannot prove or enable it. The preference is kept disabled so
        /// it never points at a provider that is not running.
        case cannotEnableInstalledFilter(installedBuild: String, reason: InstalledFilterReason)
    }

    /// True when the plan writes nothing to the Network Extension preference
    /// before macOS answers: the running filter keeps enforcing.
    static func leavesPreferenceEnabled(_ plan: Plan) -> Bool {
        switch plan {
        case .replaceKeepingRunningFilter, .keepInstalledFilter: true
        case .standardActivation, .cannotEnableInstalledFilter: false
        }
    }

    /// True when the decision keeps the previous filter's enabled preference.
    static func leavesPreferenceEnabled(_ next: Next) -> Bool {
        if case .keepRunningFilter = next { return true }
        return false
    }

    /// A build of the filter that macOS reports as running: enabled, approved
    /// and not being uninstalled. With several, the highest comparable build.
    static func runningBuild(
        bundleIdentifier: String,
        properties: [MacFilterExtensionProperty]
    ) -> String? {
        let running = properties.filter {
            $0.bundleIdentifier == bundleIdentifier
                && $0.isEnabled
                && !$0.isAwaitingUserApproval
                && !$0.isUninstalling
        }
        return highest(running.map(\.bundleVersion))
    }

    /// `properties` is nil when macOS could not be asked. `preferenceEnabled`
    /// is true only for a loaded preference that is enabled and names this
    /// filter as its data provider.
    static func plan(
        ownBuild: String,
        bundleIdentifier: String,
        properties: [MacFilterExtensionProperty]?,
        preferenceEnabled: Bool
    ) -> Plan {
        guard let properties else { return .standardActivation }
        if let running = runningBuild(bundleIdentifier: bundleIdentifier, properties: properties) {
            if running == ownBuild { return .standardActivation }
            switch MacFilterBuildVersion.order(of: ownBuild, relativeTo: running) {
            case .same:
                return .standardActivation
            case .newer:
                return preferenceEnabled
                    ? .replaceKeepingRunningFilter(runningBuild: running)
                    : .standardActivation
            case .older:
                return preferenceEnabled
                    ? .keepInstalledFilter(runningBuild: running, reason: .newerThanApp)
                    : .cannotEnableInstalledFilter(installedBuild: running, reason: .newerThanApp)
            case nil:
                return preferenceEnabled
                    ? .keepInstalledFilter(runningBuild: running, reason: .incomparableBuild)
                    : .cannotEnableInstalledFilter(installedBuild: running, reason: .incomparableBuild)
            }
        }
        // Nothing is running. A newer installed build (awaiting approval or
        // switched off) would make activation of this build be refused, so
        // say so instead of failing an activation.
        let installed = properties.filter {
            $0.bundleIdentifier == bundleIdentifier && !$0.isUninstalling
        }.map(\.bundleVersion)
        if installed.contains(ownBuild) { return .standardActivation }
        for build in installed {
            switch MacFilterBuildVersion.order(of: ownBuild, relativeTo: build) {
            case .older:
                return .cannotEnableInstalledFilter(installedBuild: build, reason: .newerThanApp)
            case nil:
                return .cannotEnableInstalledFilter(installedBuild: build, reason: .incomparableBuild)
            case .same, .newer:
                continue
            }
        }
        return .standardActivation
    }

    /// How macOS answered a replacement request, or that it never did.
    enum Outcome: String, Equatable, Sendable {
        case completed
        case willCompleteAfterReboot = "will-complete-after-reboot"
        case failed
        case timedOut = "timed-out"
    }

    enum Next: Equatable, Sendable {
        /// This build is now the running filter. Continue with the standard
        /// activation path, which delivers policy and proves readiness.
        case continueWithStandardActivation
        /// The previous filter is still running. Keep it and its enabled
        /// configuration, and try the replacement again after `retryAfter`.
        case keepRunningFilter(runningBuild: String, retryAfter: TimeInterval)
        /// macOS reports no running build at all. An enabled preference would
        /// point at nothing, so fall back to the standard path, which saves it
        /// disabled first and tells the user blocking is off.
        case runningFilterGone
    }

    /// Decides from fresh properties after a replacement outcome.
    /// `previousRunningBuild` is the build seen before the request; it is
    /// assumed still running only when properties could not be read at all.
    /// `failures` counts consecutive unfinished replacements including this
    /// one.
    static func next(
        after outcome: Outcome,
        ownBuild: String,
        bundleIdentifier: String,
        previousRunningBuild: String,
        properties: [MacFilterExtensionProperty]?,
        failures: Int
    ) -> Next {
        let delay = retryDelay(afterFailures: failures)
        guard let properties else {
            // Nothing was changed by this app, and the old filter was proven
            // running moments ago. Keep it; the notice reflects heartbeats.
            return .keepRunningFilter(runningBuild: previousRunningBuild, retryAfter: delay)
        }
        let running = properties.filter {
            $0.bundleIdentifier == bundleIdentifier
                && $0.isEnabled
                && !$0.isAwaitingUserApproval
                && !$0.isUninstalling
        }.map(\.bundleVersion)
        if running.contains(ownBuild) {
            return .continueWithStandardActivation
        }
        if let build = highest(running) {
            return .keepRunningFilter(runningBuild: build, retryAfter: delay)
        }
        return .runningFilterGone
    }

    static let firstRetryDelay: TimeInterval = 30
    static let maximumRetryDelay: TimeInterval = 30 * 60

    /// 30 s, doubling per consecutive failure, capped at 30 minutes.
    static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        let exponent = min(max(failures, 1) - 1, 16)
        return min(firstRetryDelay * pow(2, Double(exponent)), maximumRetryDelay)
    }

    /// A state in which the app deliberately leaves the installed filter as it
    /// is, shown to the user until it resolves.
    enum Hold: Equatable, Sendable {
        case replacementUnfinished(runningBuild: String, failures: Int, finishesAfterRestart: Bool)
        case installedFilterKept(runningBuild: String, reason: InstalledFilterReason)
        case installedFilterCannotBeEnabled(installedBuild: String, reason: InstalledFilterReason)
    }

    struct Notice: Equatable, Sendable {
        var message: String
        /// True only when a fresh heartbeat shows a filter running. Callers
        /// must never present blocking as working when this is false.
        var filterConfirmedRunning: Bool
    }

    static let replacementUnfinishedMessage =
        "The web filter update didn't finish; the previous filter is still blocking."
    static let olderAppMessage =
        "This copy of Holdfast is older than the installed web filter. The filter keeps its newer rules."

    static func notice(
        for hold: Hold,
        heartbeat: FilterEnforcementStatus?,
        now: Date = Date()
    ) -> Notice {
        let reporting: Bool
        switch FilterEnforcementSummary.health(published: nil, status: heartbeat, now: now) {
        case .notReporting, .stale: reporting = false
        default: reporting = true
        }
        switch hold {
        case let .replacementUnfinished(_, _, finishesAfterRestart):
            let next = finishesAfterRestart
                ? "Restart this Mac to finish the update."
                : "Holdfast will try the update again automatically."
            if reporting {
                return Notice(message: "\(replacementUnfinishedMessage) \(next)", filterConfirmedRunning: true)
            }
            return Notice(
                message: "The web filter update didn't finish, and the previous filter isn't reporting, so Holdfast can't confirm that anything is being blocked. \(next)",
                filterConfirmedRunning: false
            )
        case let .installedFilterKept(_, reason):
            switch (reason, reporting) {
            case (.newerThanApp, true):
                return Notice(
                    message: "\(olderAppMessage) Rule changes made in this copy don't reach it.",
                    filterConfirmedRunning: true
                )
            case (.newerThanApp, false):
                return Notice(
                    message: "This copy of Holdfast is older than the installed web filter, and the filter isn't reporting, so Holdfast can't confirm that anything is being blocked. Install the current Holdfast.",
                    filterConfirmedRunning: false
                )
            case (.incomparableBuild, true):
                return Notice(
                    message: "Holdfast can't tell whether the installed web filter is older or newer than this copy, so it left that filter running with its current rules. Rule changes made in this copy don't reach it.",
                    filterConfirmedRunning: true
                )
            case (.incomparableBuild, false):
                return Notice(
                    message: "Holdfast can't tell whether the installed web filter is older or newer than this copy, and the filter isn't reporting, so Holdfast can't confirm that anything is being blocked. Reinstall the current Holdfast.",
                    filterConfirmedRunning: false
                )
            }
        case let .installedFilterCannotBeEnabled(_, reason):
            // The preference is disabled on this path, so even a heartbeat that
            // is still fresh describes a filter that is stopping.
            switch reason {
            case .newerThanApp:
                return Notice(
                    message: "This copy of Holdfast is older than the installed web filter and can't turn it on, so web blocking is off. Install the current Holdfast to turn blocking back on.",
                    filterConfirmedRunning: false
                )
            case .incomparableBuild:
                return Notice(
                    message: "Holdfast can't tell whether the installed web filter is older or newer than this copy, so it won't turn it on and web blocking is off. Reinstall the current Holdfast.",
                    filterConfirmedRunning: false
                )
            }
        }
    }

    /// The highest parseable build, else the first one listed.
    private static func highest(_ builds: [String]) -> String? {
        let comparable = builds.filter { MacFilterBuildVersion.components($0) != nil }
        guard var best = comparable.first else { return builds.first }
        for build in comparable.dropFirst()
        where MacFilterBuildVersion.order(of: build, relativeTo: best) == .newer {
            best = build
        }
        return best
    }
}
