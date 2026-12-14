import XCTest

final class MacFilterActivationAuthorizationTests: XCTestCase {
    private let attempt = MacFilterActivationAttempt(
        desiredStateGeneration: 17,
        expectedBundleIdentifier: "com.example.Holdfast.Filter",
        expectedProviderBuild: "44"
    )

    func testActivationRequiresSuccessfullyConfirmedDisabledPreference() {
        XCTAssertNil(disabledProof(operationSucceeded: false, isEnabled: false))
        XCTAssertNil(disabledProof(operationSucceeded: true, isEnabled: true))
        XCTAssertFalse(
            MacFilterActivationAuthorization.canRequestSystemExtensionActivation(
                for: attempt,
                disabledPreferenceProof: nil,
                runtime: runtime()
            )
        )
        XCTAssertTrue(
            MacFilterActivationAuthorization.canRequestSystemExtensionActivation(
                for: attempt,
                disabledPreferenceProof: disabledProof(),
                runtime: runtime()
            )
        )
    }

    func testDisabledPreferenceProofIsBoundToDesiredStateGeneration() {
        XCTAssertNil(disabledProof(runtimeGeneration: 18))
        XCTAssertFalse(
            MacFilterActivationAuthorization.canRequestSystemExtensionActivation(
                for: attempt,
                disabledPreferenceProof: disabledProof(),
                runtime: runtime(generation: 18)
            )
        )
    }

    func testPropertiesProofRequiresExactEnabledCurrentBuild() {
        XCTAssertNotNil(initialPropertiesProof(properties: [property()]))
        XCTAssertNil(initialPropertiesProof(properties: [property(bundleIdentifier: "com.example.Other")]))
        XCTAssertNil(initialPropertiesProof(properties: [property(bundleVersion: "43")]))
        XCTAssertNil(initialPropertiesProof(properties: [property(isEnabled: false)]))
        XCTAssertNil(initialPropertiesProof(properties: [property(isAwaitingApproval: true)]))
        XCTAssertNil(initialPropertiesProof(properties: [property(isUninstalling: true)]))
    }

    func testInstalledButDisabledExactBuildRemainsPendingInsteadOfFailingActivation() {
        XCTAssertEqual(
            MacFilterActivationAuthorization.propertiesState(
                for: attempt,
                properties: [property(isEnabled: false)]
            ),
            .installedDisabled
        )
        XCTAssertNil(initialPropertiesProof(properties: [property(isEnabled: false)]))
    }

    func testAwaitingApprovalExactBuildRemainsPending() {
        XCTAssertEqual(
            MacFilterActivationAuthorization.propertiesState(
                for: attempt,
                properties: [property(isEnabled: false, isAwaitingApproval: true)]
            ),
            .awaitingUserApproval
        )
    }

    func testOnlyExactEnabledCurrentBuildCanBecomeReady() {
        XCTAssertEqual(
            MacFilterActivationAuthorization.propertiesState(
                for: attempt,
                properties: [property()]
            ),
            .enabled
        )
        XCTAssertEqual(
            MacFilterActivationAuthorization.propertiesState(
                for: attempt,
                properties: [
                    property(bundleVersion: "43"),
                    property(isUninstalling: true)
                ]
            ),
            .unavailable
        )
    }

    func testPropertiesCallbackFromSupersededGenerationIsRejected() {
        XCTAssertNil(initialPropertiesProof(requestGeneration: 16))
        XCTAssertNil(initialPropertiesProof(runtimeGeneration: 18))
    }

    func testStaleAsyncPreparationIsRejected() {
        XCTAssertNil(
            completion(
                callbackPreparationGeneration: 4,
                currentPreparationGeneration: 5
            )
        )
        XCTAssertNil(
            completion(
                callbackPreparationGeneration: 5,
                currentPreparationGeneration: 5,
                runtimeGeneration: 18
            )
        )
    }

    func testInitialPropertiesProofCannotAuthorizeEnabledSave() {
        let completion = completion(
            callbackPreparationGeneration: 5,
            currentPreparationGeneration: 5
        )
        XCTAssertFalse(
            MacFilterActivationAuthorization.canSaveEnabledPreference(
                for: attempt,
                disabledPreferenceProof: disabledProof(),
                finalPropertiesProof: initialPropertiesProof(),
                preparationCompletion: completion,
                currentPreparationGeneration: 5,
                runtime: runtime()
            )
        )
    }

    func testFinalSaveRequiresReverifiedExactBuildBoundToPreparation() {
        let completion = completion(
            callbackPreparationGeneration: 5,
            currentPreparationGeneration: 5
        )
        XCTAssertTrue(
            MacFilterActivationAuthorization.canSaveEnabledPreference(
                for: attempt,
                disabledPreferenceProof: disabledProof(),
                finalPropertiesProof: finalPropertiesProof(preparationGeneration: 5),
                preparationCompletion: completion,
                currentPreparationGeneration: 5,
                runtime: runtime()
            )
        )
        XCTAssertFalse(
            MacFilterActivationAuthorization.canSaveEnabledPreference(
                for: attempt,
                disabledPreferenceProof: disabledProof(),
                finalPropertiesProof: finalPropertiesProof(preparationGeneration: 4),
                preparationCompletion: completion,
                currentPreparationGeneration: 5,
                runtime: runtime()
            )
        )
    }

    func testDisableOrRemovalInvalidatesEveryAuthorization() {
        XCTAssertFalse(
            MacFilterActivationAuthorization.canRequestSystemExtensionActivation(
                for: attempt,
                disabledPreferenceProof: disabledProof(),
                runtime: runtime(wantsEnabled: false)
            )
        )
        XCTAssertNil(initialPropertiesProof(isRemoving: true))
    }

    private func runtime(
        generation: UInt64 = 17,
        wantsEnabled: Bool = true,
        isRemoving: Bool = false
    ) -> MacFilterActivationRuntimeState {
        MacFilterActivationRuntimeState(
            desiredStateGeneration: generation,
            wantsBlockingEnabled: wantsEnabled,
            isRemoving: isRemoving
        )
    }

    private func disabledProof(
        operationSucceeded: Bool = true,
        isEnabled: Bool = false,
        runtimeGeneration: UInt64 = 17
    ) -> MacFilterDisabledPreferenceProof? {
        MacFilterActivationAuthorization.disabledPreferenceProof(
            for: attempt,
            runtime: runtime(generation: runtimeGeneration),
            preferenceOperationSucceeded: operationSucceeded,
            persistedPreferenceIsEnabled: isEnabled
        )
    }

    private func property(
        bundleIdentifier: String? = nil,
        bundleVersion: String = "44",
        isEnabled: Bool = true,
        isAwaitingApproval: Bool = false,
        isUninstalling: Bool = false
    ) -> MacFilterExtensionProperty {
        MacFilterExtensionProperty(
            bundleIdentifier: bundleIdentifier ?? attempt.expectedBundleIdentifier,
            bundleVersion: bundleVersion,
            isEnabled: isEnabled,
            isAwaitingUserApproval: isAwaitingApproval,
            isUninstalling: isUninstalling
        )
    }

    private func initialPropertiesProof(
        properties: [MacFilterExtensionProperty]? = nil,
        requestGeneration: UInt64 = 17,
        runtimeGeneration: UInt64 = 17,
        isRemoving: Bool = false
    ) -> MacFilterExactBuildPropertiesProof? {
        MacFilterActivationAuthorization.exactBuildPropertiesProof(
            for: attempt,
            disabledPreferenceProof: disabledProof(),
            requestStateGeneration: requestGeneration,
            phase: .beforePreparation,
            properties: properties ?? [property()],
            runtime: runtime(generation: runtimeGeneration, isRemoving: isRemoving)
        )
    }

    private func completion(
        callbackPreparationGeneration: UInt64,
        currentPreparationGeneration: UInt64,
        runtimeGeneration: UInt64 = 17
    ) -> MacFilterPreparationCompletion? {
        MacFilterActivationAuthorization.preparationCompletion(
            for: attempt,
            disabledPreferenceProof: disabledProof(),
            initialPropertiesProof: initialPropertiesProof(),
            callbackPreparationGeneration: callbackPreparationGeneration,
            currentPreparationGeneration: currentPreparationGeneration,
            runtime: runtime(generation: runtimeGeneration)
        )
    }

    private func finalPropertiesProof(
        preparationGeneration: UInt64
    ) -> MacFilterExactBuildPropertiesProof? {
        MacFilterActivationAuthorization.exactBuildPropertiesProof(
            for: attempt,
            disabledPreferenceProof: disabledProof(),
            requestStateGeneration: attempt.desiredStateGeneration,
            phase: .preparedForEnable(preparationGeneration: preparationGeneration),
            properties: [property()],
            runtime: runtime()
        )
    }
}

/// Updates and downgrades of the installed web filter: the replacement
/// decision macOS asks for, and what the app does around it so a failed or
/// pending replacement never turns web blocking off.
final class MacFilterReplacementTests: XCTestCase {
    private let filterID = "com.example.Holdfast.Filter"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Build comparison

    func testBuildOrderComparesNumericComponents() {
        XCTAssertEqual(MacFilterBuildVersion.order(of: "122", relativeTo: "123"), .older)
        XCTAssertEqual(MacFilterBuildVersion.order(of: "123", relativeTo: "122"), .newer)
        XCTAssertEqual(MacFilterBuildVersion.order(of: "122", relativeTo: "122"), .same)
        XCTAssertEqual(MacFilterBuildVersion.order(of: "99", relativeTo: "100"), .older, "numeric, not lexical")
        XCTAssertEqual(MacFilterBuildVersion.order(of: "1.10", relativeTo: "1.9"), .newer)
        XCTAssertEqual(MacFilterBuildVersion.order(of: "122.0", relativeTo: "122"), .same)
        XCTAssertEqual(MacFilterBuildVersion.order(of: "122.0.1", relativeTo: "122"), .newer)
    }

    func testUnparseableBuildsHaveNoOrder() {
        for raw in ["", "unknown", "12a", "1..2", ".1", "1.", " 122", "122 ", "-1", "+1", "１２２", "99999999999999999999999"] {
            XCTAssertNil(MacFilterBuildVersion.components(raw), raw)
            XCTAssertNil(MacFilterBuildVersion.order(of: raw, relativeTo: "122"), raw)
            XCTAssertNil(MacFilterBuildVersion.order(of: "122", relativeTo: raw), raw)
        }
    }

    // MARK: actionForReplacingExtension

    func testOlderProposedBuildIsCancelled() {
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "123", proposedBuild: "122"), .cancel)
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "1.10", proposedBuild: "1.9"), .cancel)
    }

    func testSameBuildIsReplacedForResigningAndDevelopment() {
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "122", proposedBuild: "122"), .replace)
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "122", proposedBuild: "122.0"), .replace)
    }

    func testNewerProposedBuildIsReplaced() {
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "122", proposedBuild: "123"), .replace)
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "99", proposedBuild: "100"), .replace)
    }

    func testUnparseableBuildsKeepTheInstalledFilter() {
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "unknown", proposedBuild: "123"), .cancel)
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "122", proposedBuild: "unknown"), .cancel)
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "", proposedBuild: ""), .cancel)
        XCTAssertEqual(MacFilterReplacementPolicy.action(existingBuild: "unknown", proposedBuild: "unknown"), .cancel)
    }

    // MARK: Plan before touching the preference

    func testUpdateOverRunningOlderFilterKeepsItsPreferenceEnabled() {
        let plan = plan(own: "123", properties: [property("122")], preferenceEnabled: true)
        XCTAssertEqual(plan, .replaceKeepingRunningFilter(runningBuild: "122"))
        XCTAssertTrue(MacFilterReplacementHandoff.leavesPreferenceEnabled(plan))
    }

    func testOlderFilterWithDisabledPreferenceUsesStandardPath() {
        // Nothing is filtering, so there is nothing to keep running.
        XCTAssertEqual(plan(own: "123", properties: [property("122")], preferenceEnabled: false), .standardActivation)
    }

    func testSameBuildUsesStandardPath() {
        XCTAssertEqual(plan(own: "122", properties: [property("122")], preferenceEnabled: true), .standardActivation)
        XCTAssertEqual(plan(own: "122", properties: [property("122.0")], preferenceEnabled: true), .standardActivation)
    }

    func testOlderAppLeavesNewerRunningFilterAlone() {
        let plan = plan(own: "122", properties: [property("123")], preferenceEnabled: true)
        XCTAssertEqual(plan, .keepInstalledFilter(runningBuild: "123", reason: .newerThanApp))
        XCTAssertTrue(MacFilterReplacementHandoff.leavesPreferenceEnabled(plan))
    }

    func testOlderAppCannotEnableNewerFilterThatIsNotRunning() {
        let plan = plan(own: "122", properties: [property("123")], preferenceEnabled: false)
        XCTAssertEqual(plan, .cannotEnableInstalledFilter(installedBuild: "123", reason: .newerThanApp))
        XCTAssertFalse(MacFilterReplacementHandoff.leavesPreferenceEnabled(plan))
        // Installed but switched off or awaiting approval: still not this
        // app's to enable, and its preference must not stay enabled.
        XCTAssertEqual(
            self.plan(own: "122", properties: [property("123", isEnabled: false)], preferenceEnabled: true),
            .cannotEnableInstalledFilter(installedBuild: "123", reason: .newerThanApp)
        )
        XCTAssertEqual(
            self.plan(own: "122", properties: [property("123", isEnabled: false, isAwaitingApproval: true)], preferenceEnabled: false),
            .cannotEnableInstalledFilter(installedBuild: "123", reason: .newerThanApp)
        )
    }

    func testIncomparableRunningBuildIsKeptNotReplaced() {
        XCTAssertEqual(
            plan(own: "123", properties: [property("dev-build")], preferenceEnabled: true),
            .keepInstalledFilter(runningBuild: "dev-build", reason: .incomparableBuild)
        )
        XCTAssertEqual(
            plan(own: "unknown", properties: [property("122")], preferenceEnabled: true),
            .keepInstalledFilter(runningBuild: "122", reason: .incomparableBuild)
        )
        XCTAssertEqual(
            plan(own: "123", properties: [property("dev-build")], preferenceEnabled: false),
            .cannotEnableInstalledFilter(installedBuild: "dev-build", reason: .incomparableBuild)
        )
    }

    func testUnknownPropertiesAndFreshInstallsUseStandardPath() {
        XCTAssertEqual(plan(own: "123", properties: nil, preferenceEnabled: true), .standardActivation)
        XCTAssertEqual(plan(own: "123", properties: [], preferenceEnabled: false), .standardActivation)
        XCTAssertEqual(plan(own: "123", properties: [property("122", isEnabled: false)], preferenceEnabled: true), .standardActivation)
        XCTAssertEqual(plan(own: "123", properties: [property("123", isEnabled: false, isAwaitingApproval: true)], preferenceEnabled: false), .standardActivation)
    }

    func testOtherBundlesAndUninstallingBuildsAreIgnored() {
        XCTAssertEqual(
            plan(own: "123", properties: [property("122", bundleIdentifier: "com.example.Other")], preferenceEnabled: true),
            .standardActivation
        )
        XCTAssertEqual(
            plan(own: "122", properties: [property("123", isUninstalling: true)], preferenceEnabled: true),
            .standardActivation
        )
    }

    func testHighestRunningBuildIsUsed() {
        XCTAssertEqual(
            plan(own: "124", properties: [property("121"), property("123")], preferenceEnabled: true),
            .replaceKeepingRunningFilter(runningBuild: "123")
        )
    }

    // MARK: After a replacement

    func testFailedReplacementKeepsRunningFilterAndSchedulesRetry() {
        let next = next(.failed, properties: [property("122")], failures: 1)
        XCTAssertEqual(next, .keepRunningFilter(runningBuild: "122", retryAfter: 30))
        XCTAssertTrue(MacFilterReplacementHandoff.leavesPreferenceEnabled(next))
    }

    func testCancelledAndTimedOutReplacementsKeepRunningFilter() {
        XCTAssertEqual(next(.timedOut, properties: [property("122")], failures: 2), .keepRunningFilter(runningBuild: "122", retryAfter: 60))
        // The new build installed beside the old one but not yet enabled.
        XCTAssertEqual(
            next(.failed, properties: [property("122"), property("123", isEnabled: false, isAwaitingApproval: true)], failures: 1),
            .keepRunningFilter(runningBuild: "122", retryAfter: 30)
        )
    }

    func testPendingRestartKeepsRunningFilter() {
        XCTAssertEqual(
            next(.willCompleteAfterReboot, properties: [property("122"), property("123", isEnabled: false)], failures: 1),
            .keepRunningFilter(runningBuild: "122", retryAfter: 30)
        )
    }

    func testCompletedIsNotEvidenceUntilPropertiesShowTheNewBuild() {
        XCTAssertEqual(next(.completed, properties: [property("122")], failures: 1), .keepRunningFilter(runningBuild: "122", retryAfter: 30))
        XCTAssertEqual(next(.completed, properties: [property("123")], failures: 1), .continueWithStandardActivation)
        XCTAssertEqual(next(.failed, properties: [property("123")], failures: 3), .continueWithStandardActivation)
    }

    func testUnreadablePropertiesKeepThePreviouslyRunningFilter() {
        XCTAssertEqual(next(.failed, properties: nil, failures: 1), .keepRunningFilter(runningBuild: "122", retryAfter: 30))
    }

    func testGoneFilterIsNeverKeptBehindAnEnabledPreference() {
        let gone = next(.failed, properties: [], failures: 1)
        XCTAssertEqual(gone, .runningFilterGone)
        XCTAssertFalse(MacFilterReplacementHandoff.leavesPreferenceEnabled(gone))
        XCTAssertEqual(next(.completed, properties: [property("123", isEnabled: false, isAwaitingApproval: true)], failures: 1), .runningFilterGone)
        XCTAssertEqual(next(.failed, properties: [property("122", isUninstalling: true)], failures: 1), .runningFilterGone)
    }

    func testRetryBackoffDoublesAndCaps() {
        XCTAssertEqual(MacFilterReplacementHandoff.retryDelay(afterFailures: 0), 30)
        XCTAssertEqual(MacFilterReplacementHandoff.retryDelay(afterFailures: 1), 30)
        XCTAssertEqual(MacFilterReplacementHandoff.retryDelay(afterFailures: 2), 60)
        XCTAssertEqual(MacFilterReplacementHandoff.retryDelay(afterFailures: 3), 120)
        XCTAssertEqual(MacFilterReplacementHandoff.retryDelay(afterFailures: 6), 960)
        XCTAssertEqual(MacFilterReplacementHandoff.retryDelay(afterFailures: 7), 1_800)
        XCTAssertEqual(MacFilterReplacementHandoff.retryDelay(afterFailures: 500), 1_800)
        XCTAssertEqual(next(.failed, properties: [property("122")], failures: 40), .keepRunningFilter(runningBuild: "122", retryAfter: 1_800))
    }

    // MARK: Notice and health

    func testUnfinishedUpdateSaysPreviousFilterIsBlockingOnlyWithFreshHeartbeat() {
        let hold = MacFilterReplacementHandoff.Hold.replacementUnfinished(runningBuild: "122", failures: 1, finishesAfterRestart: false)
        let fresh = MacFilterReplacementHandoff.notice(for: hold, heartbeat: heartbeat(ageSeconds: 3), now: now)
        XCTAssertTrue(fresh.filterConfirmedRunning)
        XCTAssertTrue(fresh.message.hasPrefix("The web filter update didn't finish; the previous filter is still blocking."))

        for heartbeat in [nil, heartbeat(ageSeconds: 300)] {
            let notice = MacFilterReplacementHandoff.notice(for: hold, heartbeat: heartbeat, now: now)
            XCTAssertFalse(notice.filterConfirmedRunning)
            XCTAssertFalse(notice.message.contains("still blocking"))
            XCTAssertTrue(notice.message.contains("can't confirm"))
        }
    }

    func testPendingRestartNoticeAsksForRestart() {
        let hold = MacFilterReplacementHandoff.Hold.replacementUnfinished(runningBuild: "122", failures: 1, finishesAfterRestart: true)
        XCTAssertTrue(MacFilterReplacementHandoff.notice(for: hold, heartbeat: heartbeat(ageSeconds: 1), now: now).message.contains("Restart this Mac"))
    }

    func testOlderAppNotice() {
        let hold = MacFilterReplacementHandoff.Hold.installedFilterKept(runningBuild: "123", reason: .newerThanApp)
        let running = MacFilterReplacementHandoff.notice(for: hold, heartbeat: heartbeat(ageSeconds: 1), now: now)
        XCTAssertTrue(running.filterConfirmedRunning)
        XCTAssertTrue(running.message.hasPrefix("This copy of Holdfast is older than the installed web filter. The filter keeps its newer rules."))
        let silent = MacFilterReplacementHandoff.notice(for: hold, heartbeat: nil, now: now)
        XCTAssertFalse(silent.filterConfirmedRunning)
        XCTAssertFalse(silent.message.contains("keeps its newer rules"))
    }

    func testFilterThisAppCannotEnableIsNeverReportedRunning() {
        for reason in [MacFilterReplacementHandoff.InstalledFilterReason.newerThanApp, .incomparableBuild] {
            let hold = MacFilterReplacementHandoff.Hold.installedFilterCannotBeEnabled(installedBuild: "123", reason: reason)
            let notice = MacFilterReplacementHandoff.notice(for: hold, heartbeat: heartbeat(ageSeconds: 1), now: now)
            XCTAssertFalse(notice.filterConfirmedRunning)
            XCTAssertTrue(notice.message.contains("web blocking is off"))
        }
    }

    func testNoHoldIsConfirmedRunningWithoutAHeartbeat() {
        let holds: [MacFilterReplacementHandoff.Hold] = [
            .replacementUnfinished(runningBuild: "122", failures: 3, finishesAfterRestart: false),
            .replacementUnfinished(runningBuild: "122", failures: 1, finishesAfterRestart: true),
            .installedFilterKept(runningBuild: "123", reason: .newerThanApp),
            .installedFilterKept(runningBuild: "x", reason: .incomparableBuild),
            .installedFilterCannotBeEnabled(installedBuild: "123", reason: .newerThanApp)
        ]
        for hold in holds {
            XCTAssertFalse(MacFilterReplacementHandoff.notice(for: hold, heartbeat: nil, now: now).filterConfirmedRunning)
            XCTAssertFalse(MacFilterReplacementHandoff.notice(for: hold, heartbeat: heartbeat(ageSeconds: 21), now: now).filterConfirmedRunning)
        }
    }

    // MARK: Helpers

    private func plan(
        own: String,
        properties: [MacFilterExtensionProperty]?,
        preferenceEnabled: Bool
    ) -> MacFilterReplacementHandoff.Plan {
        MacFilterReplacementHandoff.plan(
            ownBuild: own,
            bundleIdentifier: filterID,
            properties: properties,
            preferenceEnabled: preferenceEnabled
        )
    }

    private func next(
        _ outcome: MacFilterReplacementHandoff.Outcome,
        properties: [MacFilterExtensionProperty]?,
        failures: Int
    ) -> MacFilterReplacementHandoff.Next {
        MacFilterReplacementHandoff.next(
            after: outcome,
            ownBuild: "123",
            bundleIdentifier: filterID,
            previousRunningBuild: "122",
            properties: properties,
            failures: failures
        )
    }

    private func property(
        _ build: String,
        bundleIdentifier: String? = nil,
        isEnabled: Bool = true,
        isAwaitingApproval: Bool = false,
        isUninstalling: Bool = false
    ) -> MacFilterExtensionProperty {
        MacFilterExtensionProperty(
            bundleIdentifier: bundleIdentifier ?? filterID,
            bundleVersion: build,
            isEnabled: isEnabled,
            isAwaitingUserApproval: isAwaitingApproval,
            isUninstalling: isUninstalling
        )
    }

    private func heartbeat(ageSeconds: TimeInterval) -> FilterEnforcementStatus {
        var status = FilterEnforcementStatus(policy: .empty, at: now.addingTimeInterval(-ageSeconds))
        status.revision = 7
        return status
    }
}
