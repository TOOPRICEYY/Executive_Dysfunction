import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class CloudPreferencesTests: XCTestCase {
    func testTargetPresentationDoesNotMisreportAppOnlyGroupsAsEmpty() {
        XCTAssertEqual(HoldfastPresentation.targets(nil), "Waiting for synced targets")
        XCTAssertEqual(HoldfastPresentation.targets(.init()), "No apps or websites selected")
        XCTAssertEqual(HoldfastPresentation.targets(.init(macApplicationIdentifiers: ["com.example.app"])), "1 Mac app")
        XCTAssertEqual(HoldfastPresentation.targets(.init(deviceLocalSelectionCount: 2)), "2 Screen Time selections")
        var rule = CloudRulePreference()
        rule.macApplicationIdentifiers = ["com.example.app"]
        XCTAssertEqual(HoldfastPresentation.targets(rule: rule), "1 Mac app")
    }

    func testPolicyAndRetreatPresentationUsesReadableStates() {
        XCTAssertEqual(HoldfastPresentation.state(.endedEarly), "Ended early")
        XCTAssertEqual(HoldfastPresentation.policy("none"), "No confirmation required")
        XCTAssertEqual(HoldfastPresentation.policy("appDefault"), "Use the app-wide change policy")
        XCTAssertEqual(HoldfastPresentation.count(1, "group"), "1 group")
        XCTAssertEqual(HoldfastPresentation.count(2, "group"), "2 groups")
    }

    func testWebsiteInputNormalizesURLsAndRejectsMalformedTargets() {
        XCTAssertEqual(BlockingTargetInput.domain(from: "https://EXAMPLE.com/watch?v=1"), "example.com")
        XCTAssertEqual(BlockingTargetInput.domain(from: "example.org/path"), "example.org")
        XCTAssertEqual(BlockingTargetInput.domain(from: "https://example.com.:443/"), "example.com")
        for invalid in ["not-a-domain", "-bad.com", "bad..com", "https://user:password@example.com", "ftp://example.com", "*.example.com", "https://", "example_.com"] {
            XCTAssertNil(BlockingTargetInput.domain(from: invalid), invalid)
        }
    }

    func testWebsiteInputPreservesExistingMetadataAndCategoryExclusions() {
        let existing = CloudDomainPreference(domain: "example.com", category: "social", source: "user")
        var targets = CloudBlockingTargets(domains: [existing], websiteCategories: [])
        let result = BlockingTargetInput.add("https://EXAMPLE.com/path, example.org\nexample.org; invalid", to: &targets)
        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(result.duplicates, 2)
        XCTAssertEqual(result.invalid, ["invalid"])
        XCTAssertEqual(targets.domains.first, existing)
        XCTAssertEqual(targets.domains.map(\.domain), ["example.com", "example.org"])
        XCTAssertEqual(targets.websiteCategories, ["other"], "New sites enforce, but existing exclusions must not be changed")
    }

    func testWebsiteInputEmptyOrInvalidDoesNotMutateTargets() {
        var targets = CloudBlockingTargets(macApplicationIdentifiers: ["com.example.app"])
        let original = targets
        XCTAssertEqual(BlockingTargetInput.add(" \n,; ", to: &targets).added, 0)
        XCTAssertEqual(BlockingTargetInput.add("invalid", to: &targets).invalid, ["invalid"])
        XCTAssertEqual(targets, original)
    }

    func testOwnedBlockingGroupMigrationPreservesEnforcementAndBecomesIndependent() throws {
        var activity = CloudActivityGroup(name: "Imported")
        activity.domains = [.init(domain: "twitter.com", category: "social", source: "user")]
        activity.websiteCategories = ["social"]
        activity.macApplicationIdentifiers = ["com.example.app"]
        activity.modificationPolicy = .init(severity: "delayed", unlockDelayDays: 5, allowsTimeExtensions: false)
        let first = CloudBlockingGroup(name: "One", activityGroupIDs: [activity.id], isEnabled: true,
                                       modificationPolicy: .init(severity: "passageOnly", allowsTimeExtensions: true))
        let second = CloudBlockingGroup(name: "Two", activityGroupIDs: [activity.id], isEnabled: true)
        var baseline = CloudBaseline()
        baseline.blockingGroups = [first, second]
        var document = CloudPreferencesDocument(activityGroups: [activity], baseline: baseline)
        let before = document.compiledRules()
        document.migrateBlockingGroupOwnership()
        XCTAssertEqual(before, document.compiledRules())
        XCTAssertEqual(document.baseline.blockingGroups[0].modificationPolicy.unlockDelayDays, 5)
        XCTAssertFalse(document.baseline.blockingGroups[0].modificationPolicy.allowsTimeExtensions)
        let migrated = document
        document.migrateBlockingGroupOwnership()
        XCTAssertEqual(document, migrated)
        document.baseline.blockingGroups[0].targets?.domains.removeAll()
        XCTAssertEqual(document.baseline.blockingGroups[1].targets?.domains.count, 1)
        document.activityGroups[0].domains.removeAll()
        XCTAssertEqual(document.compiledRules()[1].domains.count, 1, "Old Activity Group edits must not change owned targets")
        let decoded = try JSONDecoder().decode(CloudPreferencesDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded, document)
    }

    func testUnusedTargetsAreRetainedAsDisabledBlockingGroups() {
        let activity = CloudActivityGroup(name: "Unused")
        var document = CloudPreferencesDocument(activityGroups: [activity])
        document.migrateBlockingGroupOwnership()
        XCTAssertEqual(document.baseline.blockingGroups.count, 1)
        XCTAssertEqual(document.baseline.blockingGroups[0].name, "Unused")
        XCTAssertFalse(document.baseline.blockingGroups[0].isEnabled)
        XCTAssertNotNil(document.baseline.blockingGroups[0].targets)
        document.baseline.blockingGroups.removeAll()
        document.migrateBlockingGroupOwnership()
        XCTAssertTrue(document.baseline.blockingGroups.isEmpty, "Deleted imported groups must not resurrect from compatibility records")
    }

    func testIncompleteLegacyTargetSyncIsNotSilentlyFlattened() {
        let group = CloudBlockingGroup(activityGroupIDs: [UUID()])
        XCTAssertNil(group.owningTargets(from: []).targets)
    }

    func testTemporaryAccessExplainsUnsavedPermissionInsteadOfContradictingToggle() {
        var saved = CloudBlockingGroup()
        saved.modificationPolicy.severity = "passageOnly"
        var draft = saved
        draft.modificationPolicy.allowsTimeExtensions = true
        let message = TemporaryAccessExplanation.denied(draft: draft, saved: saved, activities: [], containerPolicy: .init(severity: "none"))
        XCTAssertTrue(message.contains("Unsaved changes"))
        XCTAssertTrue(message.contains("saved policy has Allow Temporary Access turned off"))
    }

    func testTemporaryAccessNamesInheritedVetoAndIgnoresUnlinkedGroups() {
        var linked = CloudActivityGroup()
        linked.name = "Twitter"
        linked.modificationPolicy.severity = "passageOnly"
        var unlinked = linked
        unlinked.id = UUID()
        unlinked.name = "Unrelated"
        var saved = CloudBlockingGroup()
        saved.activityGroupIDs = [linked.id]
        saved.modificationPolicy = .init(severity: "passageOnly", allowsTimeExtensions: true)
        let message = TemporaryAccessExplanation.denied(draft: saved, saved: saved, activities: [linked, unlinked], containerPolicy: .init(severity: "none"))
        XCTAssertTrue(message.contains("Twitter"))
        XCTAssertTrue(message.contains("alone cannot override"))
        XCTAssertFalse(message.contains("Unrelated"))
        XCTAssertFalse(message.contains("Unsaved changes"))
    }

    func testMalformedRetreatDateRangeDoesNotCrashDashboard() {
        var subject = CloudPreferencesDocument()
        var retreat = CloudRetreat()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        retreat.state = .scheduled
        retreat.plannedStart = now.addingTimeInterval(7_200)
        retreat.plannedEnd = now.addingTimeInterval(3_600)
        retreat.appendVersion(blockingGroups: [CloudBlockingGroup()], modificationPolicy: CloudRuleLockdownPreference())
        subject.retreats = [retreat]
        XCTAssertTrue(subject.dashboardCalendarRules(at: now).isEmpty)
    }
    func testNewBlockingGroupDefaultsDisabled() {
        XCTAssertFalse(CloudBlockingGroup().isEnabled)
    }

    func testNewerRuleWinsMerge() {
        let id = UUID()
        let oldDate = Date(timeIntervalSince1970: 100)
        let newDate = Date(timeIntervalSince1970: 200)
        let old = CloudRulePreference(id: id, modifiedAt: oldDate, name: "Old")
        var new = old
        new.modifiedAt = newDate
        new.name = "New"

        var document = CloudPreferencesDocument(rules: [new])
        document.merge(rule: old)
        XCTAssertEqual(document.rules.first?.name, "New")
    }

    func testNewerTombstoneRemovesRuleAndRejectsOlderRule() {
        let id = UUID()
        let rule = CloudRulePreference(
            id: id,
            modifiedAt: Date(timeIntervalSince1970: 100),
            name: "Deleted"
        )
        let deletion = CloudRuleTombstone(id: id, modifiedAt: Date(timeIntervalSince1970: 200))
        var document = CloudPreferencesDocument(rules: [rule])

        document.merge(tombstone: deletion)
        document.merge(rule: rule)

        XCTAssertTrue(document.rules.isEmpty)
        XCTAssertEqual(document.tombstones, [deletion])
    }

    #if !DESKTOP_HOSTLESS_TESTS
    func testBridgePreservesOpaqueIPhoneSelectionData() {
        var existing = BlockingRule()
        existing.selectionData = Data([1, 2, 3, 4])
        var cloud = CloudRuleBridge.cloudPreference(from: existing)
        cloud.name = "Changed on Mac"
        cloud.modifiedAt = Date().addingTimeInterval(10)

        let applied = CloudRuleBridge.applying(cloud, to: existing)

        XCTAssertEqual(applied.name, "Changed on Mac")
        XCTAssertEqual(applied.selectionData, Data([1, 2, 3, 4]))
    }
    #endif

    func testLegacyRuleMigratesToLiveActivityGroupAndBaselineBlockingGroup() {
        let rule = CloudRulePreference(
            name: "News",
            windows: [CloudTimeWindow(weekdays: [2], startMinutes: 600, endMinutes: 720)],
            domains: [CloudDomainPreference(domain: "example.com", category: "news", source: "user")]
        )
        var document = CloudPreferencesDocument(schemaVersion: 1, rules: [rule])

        document.migrateLegacyRulesIfNeeded()

        XCTAssertEqual(document.schemaVersion, 2)
        XCTAssertEqual(document.activityGroups.map(\.id), [rule.id])
        XCTAssertEqual(document.baseline.blockingGroups.map(\.id), [rule.id])
        XCTAssertEqual(document.compiledRules().first?.domains, rule.domains)
    }

    func testActivityGroupChangesPropagateToBaselineAndActiveRetreat() {
        let activityID = UUID()
        let group = CloudActivityGroup(
            id: activityID,
            name: "Feeds",
            domains: [CloudDomainPreference(domain: "old.example", category: "social", source: "user")]
        )
        let baselineGroup = CloudBlockingGroup(name: "Baseline", activityGroupIDs: [activityID])
        let retreatGroup = CloudBlockingGroup(name: "Retreat", activityGroupIDs: [activityID])
        var retreat = CloudRetreat(
            name: "Reset",
            plannedStart: Date(timeIntervalSince1970: 0),
            plannedEnd: Date(timeIntervalSince1970: 10_000),
            state: .active
        )
        retreat.appendVersion(blockingGroups: [retreatGroup], modificationPolicy: .init(severity: "none"))
        var document = CloudPreferencesDocument(
            activityGroups: [group],
            baseline: CloudBaseline(blockingGroups: [baselineGroup]),
            retreats: [retreat]
        )

        document.activityGroups[0].domains = [
            CloudDomainPreference(domain: "new.example", category: "social", source: "user")
        ]
        let compiled = document.compiledRules(at: Date(timeIntervalSince1970: 100))

        XCTAssertEqual(compiled.count, 2)
        XCTAssertTrue(compiled.allSatisfy { $0.domains.map(\.domain) == ["new.example"] })
    }

    func testDashboardIncludesEnabledBlockingGroupsOutsideTheirWindows() {
        let activity = CloudActivityGroup(name: "Feeds")
        let enabled = CloudBlockingGroup(
            name: "Enabled outside window",
            activityGroupIDs: [activity.id],
            timeWindow: CloudTimeWindowPlan(
                paintMode: .block,
                slots: [CloudTimeWindow(weekdays: [2], startMinutes: 9 * 60, endMinutes: 10 * 60)]
            ),
            isEnabled: true
        )
        let disabled = CloudBlockingGroup(
            name: "Disabled",
            activityGroupIDs: [activity.id],
            isEnabled: false
        )
        let document = CloudPreferencesDocument(
            activityGroups: [activity],
            baseline: CloudBaseline(blockingGroups: [disabled, enabled])
        )

        let rules = document.dashboardBlockingRules(at: Date(timeIntervalSince1970: 0))

        XCTAssertEqual(rules.map(\.name), ["Enabled outside window"])
        XCTAssertEqual(rules.first?.windows, enabled.timeWindow.effectiveBlockingSlots())
    }

    func testDeletingActivityGroupRemovesLiveLinksButRetainsHistoricalMarker() {
        let activity = CloudActivityGroup(name: "Deleted")
        let blocking = CloudBlockingGroup(activityGroupIDs: [activity.id])
        var active = CloudRetreat(state: .active)
        active.appendVersion(blockingGroups: [blocking], modificationPolicy: .init(severity: "none"))
        var completed = CloudRetreat(state: .completed)
        completed.appendVersion(blockingGroups: [blocking], modificationPolicy: .init(severity: "none"))
        var document = CloudPreferencesDocument(
            activityGroups: [activity],
            baseline: CloudBaseline(blockingGroups: [blocking]),
            retreats: [active, completed]
        )

        document.deleteActivityGroup(id: activity.id, at: Date(timeIntervalSince1970: 500))

        XCTAssertTrue(document.baseline.blockingGroups.isEmpty)
        XCTAssertTrue(document.retreats[0].currentVersion?.blockingGroups.isEmpty == true)
        XCTAssertEqual(document.retreats[1].currentVersion?.blockingGroups.first?.activityGroupIDs, [activity.id])
        XCTAssertEqual(document.activityGroupTombstones.first?.name, "Deleted")
    }

    func testTimeWindowTemplateCreatesIndependentCopy() {
        let template = CloudTimeWindowTemplate(
            value: CloudTimeWindowPlan(slots: [CloudTimeWindow(weekdays: [2], startMinutes: 60, endMinutes: 120)])
        )
        let copy = template.makeIndependentCopy()

        XCTAssertNotEqual(copy.id, template.value.id)
        XCTAssertNotEqual(copy.slots[0].id, template.value.slots[0].id)
        XCTAssertEqual(copy.slots[0].startMinutes, 60)
    }

    func testRetreatBlockingGroupCopyPreservesConfigurationWithIndependentIdentity() {
        let activityID = UUID()
        let source = CloudBlockingGroup(
            name: "Feeds",
            activityGroupIDs: [activityID],
            timeWindow: CloudTimeWindowPlan(
                paintMode: .allow,
                slots: [CloudTimeWindow(weekdays: [2, 3], startMinutes: 540, endMinutes: 660)]
            ),
            usageBudget: CloudUsageBudget(dailyLimitMinutes: 45, weeklyLimitMinutes: 180),
            enforcementMode: "fortressAllowList",
            modificationPolicy: CloudRuleLockdownPreference(severity: "delayed")
        )

        let copy = source.makeIndependentCopy(at: Date(timeIntervalSince1970: 500))

        XCTAssertNotEqual(copy.id, source.id)
        XCTAssertEqual(copy.sourceBlockingGroupID, source.id)
        XCTAssertNotEqual(copy.timeWindow.id, source.timeWindow.id)
        XCTAssertNotEqual(copy.timeWindow.slots[0].id, source.timeWindow.slots[0].id)
        XCTAssertEqual(copy.activityGroupIDs, [activityID])
        XCTAssertEqual(copy.name, source.name)
        XCTAssertEqual(copy.timeWindow.paintMode, .allow)
        XCTAssertEqual(copy.timeWindow.slots[0].weekdays, [2, 3])
        XCTAssertEqual(copy.usageBudget, source.usageBudget)
        XCTAssertEqual(copy.enforcementMode, source.enforcementMode)
        XCTAssertEqual(copy.modificationPolicy, source.modificationPolicy)
    }

    func testRetreatSelectionEnablesDisabledReusableBlockingGroup() {
        let source = CloudBlockingGroup(name: "Available", isEnabled: false)

        let groups = CloudRetreatGroupVersioning.versionedGroups(
            from: [source],
            replacing: [],
            at: Date(timeIntervalSince1970: 500)
        )

        XCTAssertEqual(groups.count, 1)
        XCTAssertTrue(groups[0].isEnabled)
        XCTAssertNotEqual(groups[0].id, source.id)
        XCTAssertEqual(groups[0].sourceBlockingGroupID, source.id)
    }

    func testAddingNewBlockingGroupToOldRetreatPreservesExistingIdentity() {
        let firstSource = CloudBlockingGroup(name: "Original", isEnabled: false)
        let secondSource = CloudBlockingGroup(name: "Created later", isEnabled: false)
        let oldVersion = CloudRetreatGroupVersioning.versionedGroups(
            from: [firstSource],
            replacing: [],
            at: Date(timeIntervalSince1970: 100)
        )

        let revised = CloudRetreatGroupVersioning.versionedGroups(
            from: [firstSource, secondSource],
            replacing: oldVersion,
            at: Date(timeIntervalSince1970: 200)
        )

        XCTAssertEqual(revised.count, 2)
        XCTAssertEqual(revised[0].id, oldVersion[0].id)
        XCTAssertEqual(revised[0].sourceBlockingGroupID, firstSource.id)
        XCTAssertTrue(revised.allSatisfy(\.isEnabled))
        XCTAssertEqual(revised[1].sourceBlockingGroupID, secondSource.id)
        XCTAssertNotEqual(revised[1].id, secondSource.id)
    }

    func testOldRetreatRecognizesOnlyItsRepresentedBaselineGroups() {
        let original = CloudBlockingGroup(name: "Original", activityGroupIDs: [UUID()])
        let addedLater = CloudBlockingGroup(name: "Later", activityGroupIDs: [UUID()])
        let retreatCopy = original.makeIndependentCopy()

        XCTAssertTrue(CloudRetreatGroupVersioning.represents(retreatCopy, baselineGroup: original))
        XCTAssertFalse(CloudRetreatGroupVersioning.represents(retreatCopy, baselineGroup: addedLater))
    }

    func testAllowancePaintingCompilesToBlockedComplement() {
        let plan = CloudTimeWindowPlan(
            paintMode: .allow,
            slots: [CloudTimeWindow(weekdays: [2], startMinutes: 9 * 60, endMinutes: 10 * 60)]
        )
        let blocked = plan.effectiveBlockingSlots()
        let monday = blocked.filter { $0.weekdays.contains(2) }

        XCTAssertTrue(monday.contains { $0.startMinutes == 0 && $0.endMinutes == 9 * 60 })
        XCTAssertTrue(monday.contains { $0.startMinutes == 10 * 60 && $0.endMinutes == 1_440 })
        XCTAssertTrue(blocked.contains { $0.weekdays.contains(3) && $0.startMinutes == 0 && $0.endMinutes == 1_440 })
    }

    func testAllowanceCompilationMergesIntervalsWithoutMinuteSizedStorage() {
        let plan = CloudTimeWindowPlan(
            paintMode: .allow,
            slots: [
                CloudTimeWindow(weekdays: [2], startMinutes: 9 * 60, endMinutes: 11 * 60),
                CloudTimeWindow(weekdays: [2], startMinutes: 10 * 60, endMinutes: 12 * 60)
            ]
        )

        let monday = plan.effectiveBlockingSlots().filter { $0.weekdays.contains(2) }
        XCTAssertEqual(monday.count, 2)
        XCTAssertTrue(monday.contains { $0.startMinutes == 0 && $0.endMinutes == 9 * 60 })
        XCTAssertTrue(monday.contains { $0.startMinutes == 12 * 60 && $0.endMinutes == 1_440 })
    }

    func testMalformedAllowanceMinutesFailClosedWithoutCrashing() {
        let plan = CloudTimeWindowPlan(
            paintMode: .allow,
            slots: [CloudTimeWindow(weekdays: [2], startMinutes: 1_500, endMinutes: -20)]
        )

        let blocked = plan.effectiveBlockingSlots()
        XCTAssertEqual(blocked.count, 1)
        XCTAssertEqual(blocked[0].weekdays, Set(1...7))
        XCTAssertEqual(blocked[0].startMinutes, 0)
        XCTAssertEqual(blocked[0].endMinutes, 1_440)
    }

    func testAllDayAllowanceRetainsOvernightOccurrenceSemantics() {
        let plan = CloudTimeWindowPlan(
            paintMode: .allow,
            slots: [CloudTimeWindow(weekdays: [7], startMinutes: 9 * 60, endMinutes: 9 * 60)]
        )

        let blocked = plan.effectiveBlockingSlots()
        let saturday = blocked.filter { $0.weekdays.contains(7) }
        let sunday = blocked.filter { $0.weekdays.contains(1) }
        XCTAssertTrue(saturday.contains { $0.startMinutes == 0 && $0.endMinutes == 9 * 60 })
        XCTAssertTrue(sunday.contains { $0.startMinutes == 9 * 60 && $0.endMinutes == 1_440 })
    }

    func testDuplicateActivityGroupIdentifiersChooseNewestRecord() {
        let id = UUID()
        let older = CloudActivityGroup(
            id: id,
            modifiedAt: Date(timeIntervalSince1970: 100),
            domains: [CloudDomainPreference(domain: "old.example", category: "other", source: "user")]
        )
        let newer = CloudActivityGroup(
            id: id,
            modifiedAt: Date(timeIntervalSince1970: 200),
            domains: [CloudDomainPreference(domain: "new.example", category: "other", source: "user")]
        )
        let blocking = CloudBlockingGroup(activityGroupIDs: [id])
        let document = CloudPreferencesDocument(
            activityGroups: [older, newer],
            baseline: CloudBaseline(blockingGroups: [blocking])
        )

        XCTAssertEqual(document.compiledRules().first?.domains.map(\.domain), ["new.example"])
    }

    func testModificationPolicyUsesRestrictiveMaximumInEveryDimension() {
        let first = CloudRuleLockdownPreference(
            severity: "delayed",
            unlockDelayDays: 5,
            passageWordCount: 40,
            confirmationWindowHours: 12,
            editWindowHours: 8,
            allowsTimeExtensions: true,
            maximumTimeExtensionHours: 3
        )
        let second = CloudRuleLockdownPreference(
            severity: "repeatedConfirmations",
            unlockDelayDays: 2,
            passageWordCount: 80,
            confirmationWindowHours: 6,
            editWindowHours: 12,
            allowsTimeExtensions: false,
            maximumTimeExtensionHours: 1
        )

        let result = CloudRuleLockdownPreference.restrictiveMaximum([first, second])

        XCTAssertEqual(result.severity, "repeatedConfirmations")
        XCTAssertEqual(result.unlockDelayDays, 5)
        XCTAssertEqual(result.passageWordCount, 80)
        XCTAssertEqual(result.confirmationWindowHours, 6)
        XCTAssertEqual(result.editWindowHours, 8)
        XCTAssertFalse(result.allowsTimeExtensions)
        XCTAssertEqual(result.maximumTimeExtensionHours, 1)
    }

    func testPassageOnlyPolicyIgnoresStaleSerializedDelay() {
        let result = CloudRuleLockdownPreference.restrictiveMaximum([
            CloudRuleLockdownPreference(
                severity: "passageOnly",
                unlockDelayDays: 30,
                passageWordCount: 40
            )
        ])

        XCTAssertEqual(result.severity, "passageOnly")
        XCTAssertEqual(result.unlockDelayDays, 0)
    }

    func testRetreatLifecycleRecordsVersionAndRun() {
        let now = Date(timeIntervalSince1970: 1_000)
        var retreat = CloudRetreat(
            plannedStart: now.addingTimeInterval(-100),
            plannedEnd: now.addingTimeInterval(100),
            state: .draft
        )
        retreat.appendVersion(blockingGroups: [CloudBlockingGroup()], modificationPolicy: .init(), at: now)
        retreat.start(at: now.addingTimeInterval(10))
        retreat.finish(early: true, at: now.addingTimeInterval(20))

        XCTAssertEqual(retreat.currentVersionNumber, 1)
        XCTAssertEqual(retreat.state, .endedEarly)
        XCTAssertEqual(retreat.runs.first?.versionNumber, 1)
        XCTAssertEqual(retreat.runs.first?.terminalState, .endedEarly)
    }

    func testActiveRetreatCannotEndEarlyBeforeItsChangePolicyUnlocks() {
        var retreat = CloudRetreat(state: .active)
        retreat.appendVersion(
            blockingGroups: [CloudBlockingGroup()],
            modificationPolicy: CloudRuleLockdownPreference(
                severity: "passageOnly",
                unlockDelayDays: 0
            )
        )

        XCTAssertFalse(CloudRetreatEarlyEndGate.canEndEarly(
            retreat,
            authorizationIsUnlocked: false,
            appDefault: .init(severity: "none")
        ))
        XCTAssertTrue(CloudRetreatEarlyEndGate.canEndEarly(
            retreat,
            authorizationIsUnlocked: true,
            appDefault: .init(severity: "none")
        ))
    }

    func testRetreatEarlyEndUsesMostRestrictiveVersionPolicy() {
        var retreat = CloudRetreat(
            state: .active,
            modificationPolicy: .init(severity: "none")
        )
        retreat.appendVersion(
            blockingGroups: [CloudBlockingGroup()],
            modificationPolicy: CloudRuleLockdownPreference(
                severity: "repeatedConfirmations",
                unlockDelayDays: 7,
                passageWordCount: 80,
                confirmationWindowHours: 12,
                editWindowHours: 2
            )
        )

        let policy = CloudRetreatEarlyEndGate.policy(
            for: retreat,
            appDefault: .init(severity: "none")
        )
        XCTAssertTrue(policy.requiresAuthorization)
        XCTAssertEqual(policy.unlockDelayDays, 7)
        XCTAssertTrue(policy.repeatConfirmations)
        XCTAssertEqual(policy.passageWordCount, 80)
        XCTAssertEqual(policy.confirmationWindowHours, 12)
        XCTAssertEqual(policy.editWindowHours, 2)
    }

    func testUnprotectedRetreatCanEndEarlyWithoutUnlock() {
        var retreat = CloudRetreat(state: .active)
        retreat.appendVersion(
            blockingGroups: [CloudBlockingGroup()],
            modificationPolicy: .init(severity: "none")
        )

        XCTAssertTrue(CloudRetreatEarlyEndGate.canEndEarly(
            retreat,
            authorizationIsUnlocked: false,
            appDefault: .init(severity: "delayed")
        ))
    }

    func testScheduledRetreatTransitionsAndCompletesAtPlannedTimes() {
        let start = Date(timeIntervalSince1970: 2_000)
        let end = Date(timeIntervalSince1970: 3_000)
        var retreat = CloudRetreat(plannedStart: start, plannedEnd: end)
        retreat.appendVersion(blockingGroups: [CloudBlockingGroup()], modificationPolicy: .init())

        retreat.start(at: start.addingTimeInterval(-100))
        XCTAssertEqual(retreat.state, .scheduled)
        XCTAssertTrue(retreat.runs.isEmpty)

        retreat.reconcile(at: start.addingTimeInterval(10))
        XCTAssertEqual(retreat.state, .active)
        XCTAssertEqual(retreat.runs.first?.actualStart, start)

        retreat.reconcile(at: end.addingTimeInterval(10))
        XCTAssertEqual(retreat.state, .completed)
        XCTAssertEqual(retreat.runs.first?.actualEnd, end)
        XCTAssertEqual(retreat.runs.first?.terminalState, .completed)
    }
}

extension CloudPreferencesTests {
    /// Blocking windows are recomputed from the allowance plan on every load and
    /// save. A fresh identity each time would restart every Device Activity
    /// monitor on every sync, and a monitor restarted inside its own window can
    /// no longer be relied on to deliver the interval end that lifts its shield.
    func testDerivedBlockingWindowsKeepTheirIdentityAcrossRecomputation() {
        let plan = CloudTimeWindowPlan(
            paintMode: .allow,
            slots: [CloudTimeWindow(weekdays: [2, 3, 4], startMinutes: 18 * 60, endMinutes: 20 * 60)]
        )

        let first = plan.effectiveBlockingSlots()
        let second = plan.effectiveBlockingSlots()

        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        XCTAssertEqual(Set(first.map(\.id)).count, first.count, "Derived windows must stay distinct")
    }

    func testDerivedWindowIdentityChangesWhenTheScheduleChanges() {
        let evening = CloudTimeWindowPlan(
            paintMode: .allow,
            slots: [CloudTimeWindow(weekdays: [2], startMinutes: 18 * 60, endMinutes: 20 * 60)]
        )
        var later = evening
        later.slots = [CloudTimeWindow(weekdays: [2], startMinutes: 19 * 60, endMinutes: 20 * 60)]

        XCTAssertNotEqual(
            Set(evening.effectiveBlockingSlots().map(\.id)),
            Set(later.effectiveBlockingSlots().map(\.id))
        )
    }

    /// Two plans that describe the same hours still have to stay independent,
    /// or their monitors and shield stores would collide.
    func testDerivedWindowIdentityIsScopedToItsPlan() {
        let slots = [CloudTimeWindow(weekdays: [2], startMinutes: 18 * 60, endMinutes: 20 * 60)]
        let first = CloudTimeWindowPlan(paintMode: .allow, slots: slots)
        let second = CloudTimeWindowPlan(paintMode: .allow, slots: slots)

        XCTAssertNotEqual(
            Set(first.effectiveBlockingSlots().map(\.id)),
            Set(second.effectiveBlockingSlots().map(\.id))
        )
    }
}

extension CloudPreferencesTests {
    private func runningRetreat(
        start: Date,
        end: Date,
        severity: String
    ) -> CloudRetreat {
        var policy = CloudRuleLockdownPreference()
        policy.severity = severity
        policy.unlockDelayDays = 3
        var retreat = CloudRetreat(
            name: "All things",
            goal: "Peace",
            plannedStart: start,
            plannedEnd: end,
            state: .active,
            modificationPolicy: policy
        )
        retreat.appendVersion(blockingGroups: [], modificationPolicy: policy, at: start)
        return retreat
    }

    /// The early-end process is decoration if the end date can simply be
    /// dragged backwards, so shortening passes through the same gate.
    func testShorteningARunningRetreatCountsAsWeakeningIt() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let retreat = runningRetreat(start: start, end: start.addingTimeInterval(39 * 3_600), severity: "delayed")

        XCTAssertTrue(CloudRetreatEarlyEndGate.weakensPlannedInterval(
            retreat, plannedStart: start, plannedEnd: start.addingTimeInterval(3_600)
        ))
    }

    /// Pushing the start past now stops enforcement just as surely.
    func testMovingARunningRetreatsStartLaterCountsAsWeakeningIt() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let retreat = runningRetreat(start: start, end: start.addingTimeInterval(39 * 3_600), severity: "delayed")

        XCTAssertTrue(CloudRetreatEarlyEndGate.weakensPlannedInterval(
            retreat, plannedStart: start.addingTimeInterval(3_600), plannedEnd: start.addingTimeInterval(39 * 3_600)
        ))
    }

    private func blockingGroup(_ name: String, domains: [String]) -> CloudBlockingGroup {
        var group = CloudBlockingGroup()
        group.name = name
        group.isEnabled = true
        group.targets = CloudBlockingTargets(domains: domains.map {
            CloudDomainPreference(domain: $0, category: "other", source: "manual")
        })
        return group
    }

    /// A running Retreat holding `groups` under a passage-only change policy,
    /// and an edit of it built the way both models build one.
    private func retreatEdit(
        holding groups: [CloudBlockingGroup],
        to selected: [CloudBlockingGroup],
        policy: CloudRuleLockdownPreference? = nil,
        name: String? = nil
    ) -> (CloudRetreat, CloudRetreat) {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var lock = CloudRuleLockdownPreference(severity: "passageOnly", unlockDelayDays: 0)
        lock.passageWordCount = 40
        var retreat = CloudRetreat(name: "Hold", plannedStart: start, plannedEnd: start.addingTimeInterval(86_400),
                                   state: .active, modificationPolicy: lock)
        retreat.appendVersion(blockingGroups: CloudRetreatGroupVersioning.versionedGroups(from: groups, replacing: [], at: start),
                              modificationPolicy: lock, at: start)
        var edited = retreat
        if let name { edited.name = name }
        edited.appendVersion(
            blockingGroups: CloudRetreatGroupVersioning.versionedGroups(
                from: selected, replacing: retreat.currentVersion?.blockingGroups ?? [], at: start.addingTimeInterval(60)),
            modificationPolicy: policy ?? lock, at: start.addingTimeInterval(60))
        return (retreat, edited)
    }

    private func weakens(_ edit: (CloudRetreat, CloudRetreat)) -> Bool {
        CloudRetreatEarlyEndGate.weakensActiveRetreat(edit.0, proposed: edit.1, activityGroups: [], appDefault: .init(severity: "none"))
    }

    /// Swapping a running Retreat's group out releases those sites exactly as
    /// ending it early would, so it must pass the same change policy.
    func testSwappingARunningRetreatsGroupCountsAsWeakeningIt() {
        let social = blockingGroup("Social", domains: ["social.example"])
        let news = blockingGroup("News", domains: ["news.example"])
        XCTAssertTrue(weakens(retreatEdit(holding: [social], to: [news])))
    }

    func testDroppingOneOfARunningRetreatsGroupsCountsAsWeakeningIt() {
        let social = blockingGroup("Social", domains: ["social.example"])
        let news = blockingGroup("News", domains: ["news.example"])
        XCTAssertTrue(weakens(retreatEdit(holding: [social, news], to: [social])))
    }

    /// Setting the change policy to "none" would let the next save, or an
    /// early end, through without any passage.
    func testLoweringARunningRetreatsChangePolicyCountsAsWeakeningIt() {
        let social = blockingGroup("Social", domains: ["social.example"])
        XCTAssertTrue(weakens(retreatEdit(holding: [social], to: [social], policy: .init(severity: "none"))))
        var shorter = CloudRuleLockdownPreference(severity: "passageOnly", unlockDelayDays: 0)
        shorter.passageWordCount = 20
        XCTAssertTrue(weakens(retreatEdit(holding: [social], to: [social], policy: shorter)))
    }

    /// A Baseline group edited after the Retreat started reaches the Retreat
    /// only through a save; a looser copy is a weakening even with the same id.
    func testLooseningARunningRetreatsGroupCopyCountsAsWeakeningIt() {
        let social = blockingGroup("Social", domains: ["social.example", "video.example"])
        var trimmed = social
        trimmed.targets?.domains.removeAll { $0.domain == "video.example" }
        XCTAssertTrue(weakens(retreatEdit(holding: [social], to: [trimmed])))
        var unscheduled = social
        unscheduled.timeWindow.slots = []
        XCTAssertTrue(weakens(retreatEdit(holding: [social], to: [unscheduled])))
    }

    /// Strengthening and cosmetic edits stay ordinary edits.
    func testAddingToARunningRetreatOrRenamingItIsNotWeakening() {
        let social = blockingGroup("Social", domains: ["social.example"])
        let news = blockingGroup("News", domains: ["news.example"])
        XCTAssertFalse(weakens(retreatEdit(holding: [social], to: [social])))
        XCTAssertFalse(weakens(retreatEdit(holding: [social], to: [social, news], name: "Hold harder")))
        var wider = social
        wider.targets?.domains.append(CloudDomainPreference(domain: "more.example", category: "other", source: "manual"))
        XCTAssertFalse(weakens(retreatEdit(holding: [social], to: [wider])))
        var stricter = CloudRuleLockdownPreference(severity: "delayed", unlockDelayDays: 2)
        stricter.passageWordCount = 60
        XCTAssertFalse(weakens(retreatEdit(holding: [social], to: [social], policy: stricter)))
    }

    /// Before a Retreat starts it holds nothing; its own editors govern it.
    func testEditingARetreatThatHasNotStartedIsNeverWeakening() {
        let social = blockingGroup("Social", domains: ["social.example"])
        let news = blockingGroup("News", domains: ["news.example"])
        var edit = retreatEdit(holding: [social], to: [news], policy: .init(severity: "none"))
        edit.0.state = .scheduled
        edit.1.state = .scheduled
        XCTAssertFalse(weakens(edit))
    }

    func testLengtheningARunningRetreatNeedsNoAuthorization() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let retreat = runningRetreat(start: start, end: start.addingTimeInterval(39 * 3_600), severity: "delayed")

        XCTAssertFalse(CloudRetreatEarlyEndGate.weakensPlannedInterval(
            retreat, plannedStart: start, plannedEnd: start.addingTimeInterval(80 * 3_600)
        ))
    }

    /// A Retreat that has not started holds nothing, so editing its dates is
    /// an ordinary edit.
    func testAScheduledRetreatCanStillBeRescheduled() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var retreat = runningRetreat(start: start, end: start.addingTimeInterval(39 * 3_600), severity: "delayed")
        retreat.state = .scheduled

        XCTAssertFalse(CloudRetreatEarlyEndGate.weakensPlannedInterval(
            retreat, plannedStart: start, plannedEnd: start.addingTimeInterval(3_600)
        ))
    }

    /// With no change policy the Retreat was never a commitment, so shortening
    /// it is allowed — the gate reports the weakening, `canEndEarly` permits it.
    func testAnUnpolicedRetreatCanBeShortenedWithoutAPassage() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let retreat = runningRetreat(start: start, end: start.addingTimeInterval(39 * 3_600), severity: "none")

        XCTAssertTrue(CloudRetreatEarlyEndGate.weakensPlannedInterval(
            retreat, plannedStart: start, plannedEnd: start.addingTimeInterval(3_600)
        ))
        XCTAssertTrue(CloudRetreatEarlyEndGate.canEndEarly(
            retreat, authorizationIsUnlocked: false, appDefault: CloudRuleLockdownPreference()
        ))
    }

    // MARK: - Access delay

    func testWaitDecodesAsZeroWhenAbsentAndClampsToADay() throws {
        let legacy = try JSONDecoder().decode(CloudRuleLockdownPreference.self, from: Data(#"{"allowsTimeExtensions":true}"#.utf8))
        XCTAssertNil(legacy.temporaryAccessWaitMinutes)
        XCTAssertEqual(legacy.effectiveTemporaryAccessWaitMinutes, 0)
        let huge = try JSONDecoder().decode(CloudRuleLockdownPreference.self, from: Data(#"{"temporaryAccessWaitMinutes":5000}"#.utf8))
        XCTAssertEqual(huge.effectiveTemporaryAccessWaitMinutes, 1_440)
        let negative = try JSONDecoder().decode(CloudRuleLockdownPreference.self, from: Data(#"{"temporaryAccessWaitMinutes":-4}"#.utf8))
        XCTAssertNil(negative.temporaryAccessWaitMinutes)
        var policy = CloudRuleLockdownPreference()
        policy.setTemporaryAccessWait(minutes: 15)
        let roundTrip = try JSONDecoder().decode(CloudRuleLockdownPreference.self, from: JSONEncoder().encode(policy))
        XCTAssertEqual(roundTrip.effectiveTemporaryAccessWaitMinutes, 15)
        policy.setTemporaryAccessWait(minutes: 0)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(policy), as: UTF8.self).contains("temporaryAccessWaitMinutes"),
                       "No wait encodes exactly as before")
    }

    func testTheStricterPolicyWaitsLonger() {
        var short = CloudRuleLockdownPreference(severity: "passageOnly", allowsTimeExtensions: true)
        short.setTemporaryAccessWait(minutes: 5)
        var long = short
        long.setTemporaryAccessWait(minutes: 45)
        XCTAssertEqual(CloudRuleLockdownPreference.restrictiveMaximum([short, long]).effectiveTemporaryAccessWaitMinutes, 45)
        // An unlocked group still keeps its own wait, and appDefault keeps the group's.
        var unlocked = CloudRuleLockdownPreference(severity: "none", allowsTimeExtensions: true)
        unlocked.setTemporaryAccessWait(minutes: 20)
        XCTAssertEqual(CloudRuleLockdownPreference.restrictiveMaximum([unlocked]).effectiveTemporaryAccessWaitMinutes, 20)
        var inherited = CloudRuleLockdownPreference(severity: "appDefault", allowsTimeExtensions: true)
        inherited.setTemporaryAccessWait(minutes: 25)
        XCTAssertEqual(CloudRuleLockdownPreference.restrictiveMaximum(
            [inherited], appDefault: .init(severity: "passageOnly")).effectiveTemporaryAccessWaitMinutes, 25)
    }

    func testLoweringAGroupsWaitWeakensARunningRetreatAndRaisingItDoesNot() {
        var social = blockingGroup("Social", domains: ["social.example"])
        social.modificationPolicy = CloudRuleLockdownPreference(severity: "passageOnly", allowsTimeExtensions: true)
        social.modificationPolicy.setTemporaryAccessWait(minutes: 30)
        var shorter = social
        shorter.modificationPolicy.setTemporaryAccessWait(minutes: 10)
        var longer = social
        longer.modificationPolicy.setTemporaryAccessWait(minutes: 60)
        XCTAssertTrue(weakens(retreatEdit(holding: [social], to: [shorter])))
        XCTAssertFalse(weakens(retreatEdit(holding: [social], to: [longer])))
        XCTAssertFalse(weakens(retreatEdit(holding: [social], to: [social])))
    }

    // MARK: - App default resolves to a real lock (audit round 1, finding 2)

    private func appDefaultFixture(published: CloudRuleLockdownPreference?) -> (CloudPreferencesDocument, UUID, UUID) {
        let inheritingID = UUID(), explicitID = UUID()
        let targets = CloudBlockingTargets(domains: [CloudDomainPreference(domain: "news.example", category: "news", source: "user")])
        var inheriting = CloudBlockingGroup(id: inheritingID, name: "Inherits", isEnabled: true)
        inheriting.targets = targets
        inheriting.modificationPolicy = CloudRuleLockdownPreference(severity: "appDefault")
        var explicit = CloudBlockingGroup(id: explicitID, name: "Explicit", isEnabled: true)
        explicit.targets = targets
        explicit.modificationPolicy = CloudRuleLockdownPreference(severity: "passageOnly", passageWordCount: 60)
        let document = CloudPreferencesDocument(
            baseline: CloudBaseline(blockingGroups: [inheriting, explicit]),
            appDefaultPolicy: published.map { CloudAppDefaultPolicy(policy: $0, publisherID: UUID(), modifiedAt: Date(timeIntervalSince1970: 1)) }
        )
        return (document, inheritingID, explicitID)
    }

    private var threeDayAppLock: CloudRuleLockdownPreference { CloudRuleLockdownPreference(severity: "delayed", unlockDelayDays: 3, passageWordCount: 80) }

    func testAppDefaultGroupCompilesToThePublishedAppWideLock() throws {
        let (document, inheritingID, _) = appDefaultFixture(published: threeDayAppLock)
        let rule = try XCTUnwrap(document.compiledRules().first { $0.id == inheritingID })
        // Before the fix this was "none": the group had no lock at all.
        XCTAssertEqual(rule.lockdown.severity, "delayed")
        XCTAssertEqual(rule.lockdown.unlockDelayDays, 3)
        XCTAssertEqual(rule.lockdown.passageWordCount, 80)
        XCTAssertEqual(document.compiledRules(at: Date()).first { $0.id == inheritingID }?.lockdown, rule.lockdown)
    }

    func testAppDefaultWithoutAnyPublishedProtectionStillMeansNoLock() throws {
        let (document, inheritingID, explicitID) = appDefaultFixture(published: nil)
        XCTAssertEqual(document.compiledRules().first { $0.id == inheritingID }?.lockdown.severity, "none")
        // An explicit group compiles identically with or without a published default.
        let (published, _, _) = appDefaultFixture(published: threeDayAppLock)
        func explicitRule(_ doc: CloudPreferencesDocument) -> CloudRuleLockdownPreference? {
            doc.compiledRules().first { $0.name == "Explicit" }?.lockdown
        }
        XCTAssertEqual(explicitRule(document), explicitRule(published))
        XCTAssertEqual(explicitRule(document)?.severity, "passageOnly")
        _ = explicitID
    }

    func testDocumentWithoutAppDefaultEncodesAndDecodesAsBefore() throws {
        let (document, _, _) = appDefaultFixture(published: nil)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(document), encoding: .utf8))
        XCTAssertFalse(json.contains("appDefaultPolicy"))
        let legacy = Data(#"{"schemaVersion":3,"baseline":{"id":"00000000-0000-0000-0000-000000000001","modifiedAt":0,"blockingGroups":[],"modificationPolicy":{"severity":"none"}}}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(CloudPreferencesDocument.self, from: legacy).appDefaultPolicy)
        let (published, _, _) = appDefaultFixture(published: threeDayAppLock)
        let roundTrip = try JSONDecoder().decode(CloudPreferencesDocument.self, from: JSONEncoder().encode(published))
        XCTAssertEqual(roundTrip.appDefaultPolicy, published.appDefaultPolicy)
    }

    func testAppDefaultCannotBeLoosenedByAbsenceOrByAnotherDevice() {
        let phone = UUID(), otherPhone = UUID()
        let published = CloudAppDefaultPolicy(policy: threeDayAppLock, publisherID: phone, modifiedAt: Date(timeIntervalSince1970: 1))
        // The Mac (no local setting) keeps the last value when an older build
        // re-saved the document without it.
        XCTAssertEqual(CloudAppDefaultPolicy.resolve(incoming: nil, lastKnown: published, local: nil), published)
        XCTAssertEqual(CloudAppDefaultPolicy.resolve(incoming: published, lastKnown: nil, local: nil), published)
        // Another iPhone with a looser setting cannot lower it, even via absence.
        let none = CloudAppDefaultPolicy.unprotected
        XCTAssertEqual(CloudAppDefaultPolicy.resolve(incoming: published, lastKnown: nil, local: (none, otherPhone))?.policy, threeDayAppLock)
        XCTAssertEqual(CloudAppDefaultPolicy.resolve(incoming: nil, lastKnown: published, local: (none, otherPhone))?.policy, threeDayAppLock)
        // ...but may raise it.
        let stricter = CloudRuleLockdownPreference(severity: "delayed", unlockDelayDays: 7, passageWordCount: 80)
        XCTAssertEqual(CloudAppDefaultPolicy.resolve(incoming: published, lastKnown: nil, local: (stricter, otherPhone))?.policy, stricter)
        // The publisher loosens its own value (its own app-wide unlock gated that).
        XCTAssertEqual(CloudAppDefaultPolicy.resolve(incoming: published, lastKnown: nil, local: (none, phone))?.policy, none)
        // Nothing to protect and nothing published: the document stays as before.
        XCTAssertNil(CloudAppDefaultPolicy.resolve(incoming: nil, lastKnown: nil, local: (none, phone)))
    }

    func testIPhoneProjectionKeepsAppDefaultForLiveResolution() throws {
        let (document, inheritingID, explicitID) = appDefaultFixture(published: nil)
        let projected = document.compiledRulesResolvingAppDefaultLive(localAppDefault: threeDayAppLock)
        XCTAssertEqual(projected.first { $0.id == inheritingID }?.lockdown.severity, "appDefault")
        XCTAssertEqual(projected.first { $0.id == explicitID }?.lockdown, document.compiledRules().first { $0.id == explicitID }?.lockdown)
    }

    func testLegacyOwnershipMigrationDoesNotEraseAppDefault() {
        let activity = CloudActivityGroup(name: "Feeds", domains: [CloudDomainPreference(domain: "a.example", category: "social", source: "user")])
        var group = CloudBlockingGroup(name: "Linked", activityGroupIDs: [activity.id])
        group.modificationPolicy = CloudRuleLockdownPreference(severity: "appDefault")
        let owned = group.owningTargets(from: [activity])
        XCTAssertNotNil(owned.targets)
        XCTAssertEqual(owned.modificationPolicy.severity, "appDefault")
    }

    // MARK: - A Retreat's natural end releases its copies (audit round 1, finding 4)

    private func runningRetreat(copyID: UUID, end: Date) -> CloudRetreat {
        var copy = CloudBlockingGroup(id: copyID, name: "Retreat copy", isEnabled: true)
        copy.targets = CloudBlockingTargets(domains: [CloudDomainPreference(domain: "a.example", category: "social", source: "user")])
        copy.modificationPolicy = CloudRuleLockdownPreference(severity: "delayed", unlockDelayDays: 3)
        var retreat = CloudRetreat(name: "Focus week", plannedStart: Date(timeIntervalSince1970: 0), plannedEnd: end, state: .active)
        retreat.appendVersion(blockingGroups: [copy], modificationPolicy: .init(severity: "delayed", unlockDelayDays: 3))
        return retreat
    }

    func testFinishedRetreatReleasesOnlyItsOwnCopiesAtTrustedTime() {
        let copyID = UUID(), end = Date(timeIntervalSince1970: 10_000)
        let current = CloudPreferencesDocument(retreats: [runningRetreat(copyID: copyID, end: end)])
        var proposed = current
        proposed.reconcileRetreatLifecycles(at: end.addingTimeInterval(1))
        XCTAssertEqual(proposed.retreats[0].state, .completed, "A natural end is completed, never ended early")
        // Past the planned end by trusted time: the copy is released.
        XCTAssertEqual(CloudPreferencesDocument.ruleIDsReleasedByFinishedRetreats(
            current: current, proposed: proposed, trustedNow: end.addingTimeInterval(1)), [copyID])
        // Wall clock moved forward but trusted time is still inside the run.
        XCTAssertTrue(CloudPreferencesDocument.ruleIDsReleasedByFinishedRetreats(
            current: current, proposed: proposed, trustedNow: end.addingTimeInterval(-60)).isEmpty)
        // A copy that is also a Baseline group stays protected.
        var shared = proposed
        var baselineGroup = CloudBlockingGroup(id: copyID, name: "Baseline", isEnabled: true)
        baselineGroup.targets = CloudBlockingTargets()
        shared.baseline.blockingGroups = [baselineGroup]
        XCTAssertTrue(CloudPreferencesDocument.ruleIDsReleasedByFinishedRetreats(
            current: current, proposed: shared, trustedNow: end.addingTimeInterval(1)).isEmpty)
    }

    func testShorteningARetreatCannotReleaseItsCopies() {
        let copyID = UUID(), end = Date(timeIntervalSince1970: 10_000)
        let current = CloudPreferencesDocument(retreats: [runningRetreat(copyID: copyID, end: end)])
        var proposed = current
        proposed.retreats[0].plannedEnd = Date(timeIntervalSince1970: 5_000)
        XCTAssertTrue(CloudPreferencesDocument.ruleIDsReleasedByFinishedRetreats(
            current: current, proposed: proposed, trustedNow: Date(timeIntervalSince1970: 6_000)).isEmpty)
    }

    func testRetreatLifecycleDefaultsUseTrustedTime() {
        let end = Date().addingTimeInterval(-1_800)
        var document = CloudPreferencesDocument(retreats: [runningRetreat(copyID: UUID(), end: end)])
        let saved = CloudTrustedTime.provider
        defer { CloudTrustedTime.provider = saved; ClockTamperGuard.shared.setOffsetForTesting(0) }
        // Trusted time is an hour behind the wall: the clock was moved forward.
        ClockTamperGuard.shared.setOffsetForTesting(-3_600)
        CloudTrustedTime.provider = { ClockTamperGuard.shared.conservativeNow() }
        document.reconcileRetreatLifecycles()
        XCTAssertEqual(document.retreats[0].state, .active)
        XCTAssertEqual(document.compiledRules().count, 1)
    }

    /// Audit round 2, finding 11: the Mac's last-known app-wide policy lives in
    /// a protected ledger; the resolver reads and writes only that ledger.
    func testRetreatInheritsRetainedAppDefaultAfterCloudFieldDisappears() {
        let ledger = InMemoryKeyValueLedger()
        let strict = CloudRuleLockdownPreference(severity: "repeatedConfirmations", unlockDelayDays: 4,
                                                passageWordCount: 140, confirmationWindowHours: 3)
        let resolve = CloudAppDefaultRetention.resolver(defaults: ledger)
        _ = resolve(.init(policy: strict, publisherID: UUID(), modifiedAt: Date()))
        _ = resolve(nil)
        let inherited = CloudAppDefaultRetention.retreatPolicy(in: ledger, fallback: CloudAppDefaultPolicy.unprotected)
        let retreat = CloudRetreat(state: .active, modificationPolicy: .init(severity: "appDefault"))
        let policy = CloudRetreatEarlyEndGate.policy(for: retreat, appDefault: inherited)
        XCTAssertTrue(policy.repeatConfirmations)
        XCTAssertEqual(policy.unlockDelayDays, 4)
        XCTAssertEqual(policy.passageWordCount, 140)
        XCTAssertEqual(policy.confirmationWindowHours, 3)
    }

    func testAppDefaultRetentionUsesTheLedgerItIsGiven() throws {
        let ledger = InMemoryKeyValueLedger()
        let strict = CloudAppDefaultPolicy(policy: CloudRuleLockdownPreference(severity: "delayed"), publisherID: UUID(), modifiedAt: Date())
        let resolve = CloudAppDefaultRetention.resolver(defaults: ledger)
        XCTAssertEqual(resolve(strict), strict)
        XCTAssertEqual(CloudAppDefaultRetention.lastKnown(in: ledger), strict)
        // A document without the field keeps the value kept in the ledger.
        XCTAssertEqual(resolve(nil), strict)
        XCTAssertEqual(CloudAppDefaultRetention.installationID(in: ledger), CloudAppDefaultRetention.installationID(in: ledger))
    }
}
