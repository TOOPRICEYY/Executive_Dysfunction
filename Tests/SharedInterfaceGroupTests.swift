import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

final class SharedInterfaceGroupTests: XCTestCase {
    func testRetreatCheckpointPassageUsesPlannedEndForBothRequestAndConfirmation() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let deadline = start.addingTimeInterval(1.5 * Lockdown.day)
        let policy = CloudRetreatChangePolicy(requiresAuthorization: true, unlockDelayDays: 5,
            repeatConfirmations: true, passageWordCount: 80, confirmationWindowHours: 6, editWindowHours: 1)
        let configuration = policy.lockdownConfiguration(endingNoLaterThan: deadline)
        var process = UnlockProcess(startedAt: start)
        let due = start.addingTimeInterval(Lockdown.day)
        let waiting = Lockdown.phase(of: process, configuration: configuration, at: start)
        XCTAssertFalse(waiting.acceptsRetreatPassage)
        let phase = Lockdown.phase(of: process, configuration: configuration, at: due)
        XCTAssertEqual(phase, .confirmationDue(unlocksAt: deadline, deadline: due.addingTimeInterval(21_600),
                                               checkpoint: 1, total: 1))
        XCTAssertTrue(phase.acceptsRetreatPassage)
        process.confirmedAt.append(due)
        XCTAssertEqual(Lockdown.phase(of: process, configuration: configuration, at: due),
                       .unlocked(editWindowEndsAt: due.addingTimeInterval(3_600)))
    }

    func testCloudGroupRevisionRejectsEditsDeletionAndConcurrentCreation() {
        let original = group()
        let expected = CloudBaseline(blockingGroups: [original])
        var document = CloudPreferencesDocument(baseline: expected)
        func matches(_ baseline: CloudBaseline) -> Bool {
            document.matchesGroupRevision(original.id, baseline: baseline, appDefault: CloudAppDefaultPolicy.unprotected)
        }
        XCTAssertTrue(matches(expected))
        XCTAssertFalse(matches(CloudBaseline()))
        document.baseline.blockingGroups[0].targets?.windowsPublisherRules.insert("Remote")
        XCTAssertFalse(matches(expected))
        document.baseline.blockingGroups = []
        XCTAssertFalse(matches(expected))
        XCTAssertTrue(matches(CloudBaseline()))
        document.baseline.modificationPolicy = .init(severity: "repeatedConfirmations")
        XCTAssertFalse(matches(CloudBaseline()))
    }

    func testReclassificationPreservesUncheckedCategoryOnExistingWebsite() throws {
        var original = group()
        original.targets?.websiteCategories = ["social", "education"]
        var draft = SharedInterfaceGroup(original)
        draft.categories = ["social"]
        draft.domainCategories = [.init(domain: "example.com", category: "education", source: "heuristic")]
        let saved = try draft.merging(into: original)
        XCTAssertEqual(saved.targets?.websiteCategories, ["social"])
        XCTAssertEqual(saved.targets?.domains.first?.source, "heuristic")
    }

    @MainActor
    func testShieldPassageCannotOutliveRequestOrNormalLifetime() async throws {
        let now = Date()
        let store = SharedInterfaceChallengeStore()
        let expiry = now.addingTimeInterval(15)
        let short = store.issue(passage: "confirm", revision: "r", now: now, expiresBy: expiry) { _ in
            XCTFail("Expired request was granted")
        }
        XCTAssertEqual(short.expiry, expiry)
        do {
            try await store.submit(id: short.id, typed: "confirm", revision: "r", now: expiry)
            XCTFail("Expected an expired passage")
        } catch let error as SharedInterfaceError { XCTAssertTrue(error.endsChallenge) }
        XCTAssertFalse(store.isOpen(short.id))
        let long = store.issue(passage: "confirm", revision: "r", now: now, expiresBy: .distantFuture) { _ in }
        XCTAssertEqual(long.expiry, now.addingTimeInterval(1_800))
    }

    func testSnapshotHistoryKeepsNewestWholeEventsAndNonemptyReflections() throws {
        let events = (0...1_000).map { i in
            BypassEvent.emergencyDisable(at: Date(timeIntervalSince1970: Double(i)), recoveryWarningLive: false)
        }
        var history = events
        history[999].reflection = "  "
        history[1_000].reflection = "I am taking a break."
        let rows = SharedInterfaceHistory.rows(history, iso: { String($0.timeIntervalSince1970) })
        XCTAssertEqual(rows.count, 1_000)
        XCTAssertEqual(rows.first?["id"], events[1].id.uuidString)
        XCTAssertNil(rows[998]["reflection"])
        let data = try SharedInterfaceHistory.encodeReply(["snapshot": ["bypasses": rows]], budget: 1_000)
        XCTAssertLessThanOrEqual(data.count, 1_000)
        let reply = try JSONDecoder().decode([String: [String: [[String: String]]]].self, from: data)
        let last = try XCTUnwrap(reply["snapshot"]?["bypasses"]?.last)
        XCTAssertEqual(last["id"], history[1_000].id.uuidString)
        XCTAssertEqual(last["reflection"], history[1_000].reflection)
    }

    func testPassageComparisonKeepsAlignmentAndSupportsMaximumBackoff() {
        let short = PassageDiff.compare(typed: "river stray flows home", passage: "river quietly flows home")
        XCTAssertEqual(short.map(\.kind), [.matched, .incorrect, .missing, .matched, .matched])
        XCTAssertFalse(PassageDiff.compare(typed: "River", passage: "river", caseSensitive: true).allSatisfy { $0.kind == .matched })
        let words = (0..<38_400).map { "word\($0)" }
        let typed = words.enumerated().filter { $0.offset != 100 }.map(\.element).joined(separator: " ")
        let tokens = PassageDiff.compare(typed: typed, passage: words.joined(separator: " "))
        XCTAssertEqual(tokens.filter { $0.kind == .matched }.count, 38_399)
        XCTAssertEqual(tokens.filter { $0.kind == .missing }.map(\.text), ["word100"])
    }
    private func group() -> CloudBlockingGroup {
        var group = CloudBlockingGroup(name: "Protected settings", modificationPolicy: .init(severity: "passageOnly", passageWordCount: 40, confirmationWindowHours: 12, editWindowHours: 3))
        group.targets = CloudBlockingTargets(domains: [.init(domain: "example.com", category: "education", source: "import")],
            websiteCategories: ["social"], macApplicationIdentifiers: ["org.example.app"],
            windowsExecutablePaths: ["C:\\Example\\Example.exe"], windowsPublisherRules: ["Publisher"], deviceLocalSelectionCount: 7)
        group.usageBudget.dailyLimitMinutes = 45
        return group
    }
    func testRenamePreservesNativeOnlyFieldsAndDomainMetadata() throws {
        let original = group()
        var dto = SharedInterfaceGroup(original); dto.name = "Renamed"
        let revised = try dto.merging(into: original)
        XCTAssertEqual(revised.targets, original.targets)
        XCTAssertEqual(revised.usageBudget, original.usageBudget)
        XCTAssertEqual(revised.modificationPolicy, original.modificationPolicy)
        XCTAssertEqual(revised.timeWindow.id, original.timeWindow.id)
        XCTAssertEqual(revised.name, "Renamed")
    }
    /// The shared editor now carries what only the native editors had: the
    /// allow-only mode, website categories, usage limits and the lock windows.
    func testSharedEditorDetailsMergeAndAbsentOnesStayUntouched() throws {
        let original = group()
        var dto = SharedInterfaceGroup(original)
        XCTAssertEqual(dto.mode, "block")
        XCTAssertEqual(dto.categories, ["social"])
        XCTAssertEqual(dto.budget?.dailyMinutes, 45)
        XCTAssertEqual(dto.changePolicy.editWindowHours, 3)
        dto.mode = "allowOnly"; dto.categories = ["news", "video"]
        dto.budget = .init(dailyMinutes: nil, weeklyMinutes: 300)
        dto.changePolicy.editWindowHours = 1; dto.changePolicy.confirmationWindowHours = 6
        let revised = try dto.merging(into: original)
        XCTAssertEqual(revised.enforcementMode, "fortressAllowList")
        XCTAssertEqual(revised.targets?.websiteCategories, ["news", "video"])
        XCTAssertEqual(revised.usageBudget, CloudUsageBudget(dailyLimitMinutes: nil, weeklyLimitMinutes: 300))
        XCTAssertEqual(revised.modificationPolicy.editWindowHours, 1)
        XCTAssertEqual(revised.modificationPolicy.confirmationWindowHours, 6)
        // An older screen that sends none of them changes none of them.
        dto = SharedInterfaceGroup(original)
        dto.mode = nil; dto.categories = nil; dto.budget = nil
        dto.changePolicy.editWindowHours = nil; dto.changePolicy.confirmationWindowHours = nil
        let untouched = try dto.merging(into: original)
        XCTAssertEqual(untouched.targets, original.targets)
        XCTAssertEqual(untouched.usageBudget, original.usageBudget)
        XCTAssertEqual(untouched.modificationPolicy, original.modificationPolicy)
        XCTAssertEqual(untouched.enforcementMode, original.enforcementMode)
        dto.categories = ["not-a-category"]
        XCTAssertThrowsError(try dto.merging(into: original))
        dto = SharedInterfaceGroup(original); dto.budget = .init(dailyMinutes: 0, weeklyMinutes: nil)
        XCTAssertThrowsError(try dto.merging(into: original))
    }
    /// A website is enforced only while its category is on. One typed into the
    /// shared editor used to be filed under "other" without turning it on.
    func testAddedWebsiteTurnsItsCategoryOnAndClassificationApplies() throws {
        let original = group()
        XCTAssertFalse(original.targets?.websiteCategories.contains("other") ?? true)
        var dto = SharedInterfaceGroup(original)
        dto.domains += ["new.example", "chat.example"]
        dto.domainCategories = [.init(domain: "chat.example", category: "aiTools", source: "heuristic")]
        let revised = try dto.merging(into: original)
        XCTAssertEqual(revised.targets?.websiteCategories, ["social", "other", "aiTools"])
        XCTAssertEqual(revised.targets?.domains.first { $0.domain == "chat.example" }?.category, "aiTools")
        XCTAssertEqual(revised.targets?.domains.first { $0.domain == "example.com" }, original.targets?.domains.first)
        dto.domainCategories = [.init(domain: "chat.example", category: "casino", source: "heuristic")]
        XCTAssertThrowsError(try dto.merging(into: original))
        dto.domainCategories = nil
        dto.otherTargets = .init(windowsPaths: ["C:\\Games\\Game.exe"], windowsPublishers: [])
        let windows = try dto.merging(into: original)
        XCTAssertEqual(windows.targets?.windowsExecutablePaths, ["C:\\Games\\Game.exe"])
        XCTAssertEqual(windows.targets?.windowsPublisherRules, [])
    }
    func testUnresolvedImportsCannotBeSilentlyReplaced() {
        var original = group(); original.targets = nil
        XCTAssertThrowsError(try SharedInterfaceGroup(original).merging(into: original))
    }
    func testNewDomainsPreserveExistingMetadata() throws {
        let original = group(); var dto = SharedInterfaceGroup(original)
        dto.domains += ["https://other.example/path", "EXAMPLE.COM"]
        let revised = try dto.merging(into: original)
        XCTAssertEqual(revised.targets?.domains.count, 2)
        XCTAssertEqual(revised.targets?.domains.first, original.targets?.domains.first)
    }
    func testInvalidDomainAndWindowRejected() {
        let original = group(); var dto = SharedInterfaceGroup(original)
        dto.domains = ["javascript:bad"]
        XCTAssertThrowsError(try dto.merging(into: original))
        dto = SharedInterfaceGroup(original)
        dto.schedule.slots = [.init(weekdays: [9], startMinutes: 2, endMinutes: 3)]
        XCTAssertThrowsError(try dto.merging(into: original))
    }
    func testInheritedPolicyIsNotAccidentallyWeakenedOrPinned() throws {
        var original = group(); original.modificationPolicy.severity = "appDefault"
        let dto = SharedInterfaceGroup(original)
        XCTAssertEqual(dto.changePolicy.kind, "inherited")
        XCTAssertEqual(try dto.merging(into: original).modificationPolicy, original.modificationPolicy)
        XCTAssertThrowsError(try dto.merging(into: nil))
    }
    /// The maximum is configured in minutes now, so a value that is not a whole
    /// number of hours is legitimate. Only a value outside the permitted range
    /// is refused.
    func testTemporaryAccessAcceptsMinutesAndRefusesOutOfRange() throws {
        let original = group()
        var dto = SharedInterfaceGroup(original)

        dto.temporaryPolicy.maximumMinutes = 90
        XCTAssertEqual(
            try dto.merging(into: original).modificationPolicy.effectiveMaximumTemporaryAccessMinutes,
            90
        )

        dto.temporaryPolicy.maximumMinutes = 1
        XCTAssertEqual(
            try dto.merging(into: original).modificationPolicy.effectiveMaximumTemporaryAccessMinutes,
            1
        )

        dto.temporaryPolicy.maximumMinutes = 0
        XCTAssertThrowsError(try dto.merging(into: original))
        dto.temporaryPolicy.maximumMinutes = 481
        XCTAssertThrowsError(try dto.merging(into: original))
    }
    /// One stored value outside the contract's range made the shared screens
    /// reject the whole snapshot. It is now shown clamped, and sending the
    /// shown value back unchanged keeps the stored one: displaying a lock can
    /// never change it.
    func testOutOfRangeStoredValuesAreShownClampedAndKeptOnAnEcho() throws {
        var original = group()
        original.modificationPolicy.passageWordCount = 500
        original.modificationPolicy.unlockDelayDays = 400
        original.modificationPolicy.temporaryAllowanceResetDays = 0
        let dto = SharedInterfaceGroup(original)
        XCTAssertEqual(dto.changePolicy.words, 300)
        XCTAssertEqual(dto.changePolicy.delayDays, 365)
        XCTAssertEqual(dto.temporaryPolicy.resetDays, 1)
        let echoed = try dto.merging(into: original).modificationPolicy
        XCTAssertEqual(echoed.passageWordCount, 500)
        XCTAssertEqual(echoed.unlockDelayDays, 400)
        XCTAssertEqual(echoed.temporaryAllowanceResetDays, 0)
        var edited = dto
        edited.changePolicy.words = 250
        XCTAssertEqual(try edited.merging(into: original).modificationPolicy.passageWordCount, 250)
        XCTAssertEqual(SharedInterfaceGroup.keepingStored(40, stored: 40, range: 20...300), 40)
        XCTAssertEqual(SharedInterfaceGroup.keepingStored(300, stored: nil, range: 20...300), 300)
    }

    /// The shared access dialog offers exactly these minutes, so they must be
    /// what the handler accepts: the model's list, less what the timing rule
    /// refuses, and a reason when nothing is left.
    func testTemporaryOfferIsWhatTheHostAccepts() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let all = TemporaryAccessDuration.allCases
        let free = SharedInterfaceTemporaryOffer.accepted(base: all, existing: nil, waitMinutes: 0, lockdownUntil: nil, now: now)
        XCTAssertEqual(free.minutes, [1, 5, 10, 30, 60, 120, 240, 480])
        XCTAssertNil(free.reason)

        // Live access ending in 5 minutes, with a 10-minute wait: any new grant
        // would leave a gap, which the handler refuses.
        let live = RuleTimeAllowance(ruleID: UUID(), expiresAt: now.addingTimeInterval(300), totalMinutesGranted: 10,
                                     grantCount: 1, restoreUsageShield: false)
        let gap = SharedInterfaceTemporaryOffer.accepted(base: all, existing: live, waitMinutes: 10, lockdownUntil: nil, now: now)
        XCTAssertEqual(gap.minutes, [])
        XCTAssertTrue(gap.reason?.hasPrefix("Access is already scheduled.") ?? false, gap.reason ?? "")

        let held = SharedInterfaceTemporaryOffer.accepted(base: [], existing: nil, waitMinutes: 0,
                                                         lockdownUntil: now.addingTimeInterval(3_600), now: now)
        XCTAssertEqual(held.minutes, [])
        XCTAssertTrue(held.reason?.hasPrefix("A lockdown holds this group") ?? false)

        let spent = SharedInterfaceTemporaryOffer.accepted(base: [], existing: live, waitMinutes: 0, lockdownUntil: nil, now: now)
        XCTAssertTrue(spent.reason?.contains("maximum is used up") ?? false)
        XCTAssertNil(SharedInterfaceTemporaryOffer.accepted(base: [], existing: nil, waitMinutes: 0, lockdownUntil: nil, now: now).reason)
    }
    /// Regression: a passage that matched was consumed before its action ran,
    /// so an action that failed for a fixable reason left a dialog that could
    /// never succeed.
    @MainActor
    func testMatchedPassageSurvivesAFixableFailureButNotAnEndingOne() async throws {
        let store = SharedInterfaceChallengeStore()
        var runs = 0
        let issued = store.issue(passage: "keep the promise", revision: "r1") { _ in
            runs += 1
            if runs == 1 { throw SharedInterfaceError("The filter is not ready yet.") }
        }
        do {
            try await store.submit(id: issued.id, typed: "Keep  the promise", revision: "r1")
            XCTFail("The action failed, so the submission must fail")
        } catch let error as SharedInterfaceError { XCTAssertFalse(error.endsChallenge) }
        XCTAssertTrue(store.isOpen(issued.id), "A fixable failure must not spend the passage")
        try await store.submit(id: issued.id, typed: "keep the promise", revision: "r1")
        XCTAssertEqual(runs, 2)
        XCTAssertFalse(store.isOpen(issued.id), "Success spends the passage")

        let ending = store.issue(passage: "keep the promise", revision: "r1") { _ in
            throw SharedInterfaceError("The unlock lapsed. Request a new passage.", endsChallenge: true)
        }
        do {
            try await store.submit(id: ending.id, typed: "keep the promise", revision: "r1")
            XCTFail("The action failed")
        } catch let error as SharedInterfaceError { XCTAssertTrue(error.endsChallenge) }
        XCTAssertFalse(store.isOpen(ending.id))
    }

    @MainActor
    func testExpiredOrInvalidatedPassageEndsAndNeverRunsItsAction() async {
        let store = SharedInterfaceChallengeStore()
        var ran = false
        let now = Date()
        let issued = store.issue(passage: "keep the promise", revision: "r1", now: now) { _ in ran = true }
        do {
            try await store.submit(id: issued.id, typed: "keep the promise", revision: "r2", now: now)
            XCTFail("Settings changed since the passage was shown")
        } catch let error as SharedInterfaceError { XCTAssertTrue(error.endsChallenge) } catch { XCTFail("\(error)") }
        let late = store.issue(passage: "keep the promise", revision: "r1", now: now) { _ in ran = true }
        do {
            try await store.submit(id: late.id, typed: "keep the promise", revision: "r1", now: now.addingTimeInterval(31 * 60))
            XCTFail("The passage expired")
        } catch let error as SharedInterfaceError { XCTAssertTrue(error.endsChallenge) } catch { XCTFail("\(error)") }
        XCTAssertFalse(ran)
        // The flag reaches the reply envelope through NSError.
        XCTAssertEqual((SharedInterfaceError("x", endsChallenge: true) as NSError).userInfo[SharedInterfaceError.challengeEndedKey] as? Bool, true)
        XCTAssertNil((SharedInterfaceError("x") as NSError).userInfo[SharedInterfaceError.challengeEndedKey])
        XCTAssertEqual((SharedInterfaceError("x") as NSError).localizedDescription, "x")
    }

    /// The Mac's Network Extension removal compares the passage exactly; the
    /// challenge must too, or a loosely typed passage passes the first check
    /// and is then refused by the gate.
    @MainActor
    func testStrictPassageMustBeTypedExactly() async throws {
        let passage = "I understand, and I choose this."
        XCTAssertFalse(SharedInterfaceChallengeStore.matches("i understand, and i choose this.", passage: passage, strict: true))
        XCTAssertFalse(SharedInterfaceChallengeStore.matches("I understand,  and I choose this.", passage: passage, strict: true))
        XCTAssertTrue(SharedInterfaceChallengeStore.matches(passage, passage: passage, strict: true))
        XCTAssertTrue(SharedInterfaceChallengeStore.matches("i understand, and i choose this.", passage: passage, strict: false))
        let store = SharedInterfaceChallengeStore()
        var ran = false
        let issued = store.issue(passage: passage, revision: "r1", strict: true) { _ in ran = true }
        do {
            try await store.submit(id: issued.id, typed: passage.lowercased(), revision: "r1")
            XCTFail("A strict passage typed in lower case must not match")
        } catch let error as SharedInterfaceError { XCTAssertFalse(error.endsChallenge) }
        XCTAssertFalse(ran)
        XCTAssertTrue(store.isOpen(issued.id), "A mismatch never spends the passage")
        #if os(macOS)
        let challenge = DesktopNetworkExtensionRemovalGate.makeChallenge()
        let required = challenge.requiredPassage
        XCTAssertTrue(SharedInterfaceChallengeStore.matches(required, passage: required, strict: false))
        XCTAssertEqual(DesktopNetworkExtensionRemovalGate.validate(typedPassage: "anchor", challenge: challenge), .passageMismatch)
        #endif
    }
    /// Regression: the shared screen sends dates in whole seconds, so a
    /// running retreat's `Date()`-precise end came back a fraction earlier and
    /// a plain rename was refused as shortening it.
    func testWholeSecondEchoOfAStoredRetreatDateIsTheStoredDate() {
        var retreat = CloudRetreat()
        retreat.state = .active
        retreat.plannedStart = Date(timeIntervalSince1970: 1_800_000_000.25)
        retreat.plannedEnd = Date(timeIntervalSince1970: 1_800_086_400.875)
        let wire = ISO8601DateFormatter()
        let sentStart = wire.date(from: wire.string(from: retreat.plannedStart))!
        let sentEnd = wire.date(from: wire.string(from: retreat.plannedEnd))!
        XCTAssertTrue(CloudRetreatEarlyEndGate.weakensPlannedInterval(retreat, plannedStart: sentStart, plannedEnd: sentEnd),
                      "Without snapping, the echoed end reads as shortening")

        let start = SharedInterfaceInstant.keepingStored(sentStart, stored: retreat.plannedStart)
        let end = SharedInterfaceInstant.keepingStored(sentEnd, stored: retreat.plannedEnd)
        XCTAssertEqual(start, retreat.plannedStart)
        XCTAssertEqual(end, retreat.plannedEnd)
        XCTAssertFalse(CloudRetreatEarlyEndGate.weakensPlannedInterval(retreat, plannedStart: start, plannedEnd: end))

        // A real change of a second or more is passed through untouched, so
        // shortening still reaches the change policy.
        let earlier = retreat.plannedEnd.addingTimeInterval(-60)
        XCTAssertEqual(SharedInterfaceInstant.keepingStored(earlier, stored: retreat.plannedEnd), earlier)
        XCTAssertTrue(CloudRetreatEarlyEndGate.weakensPlannedInterval(retreat, plannedStart: start, plannedEnd: earlier))
        // A new retreat has nothing stored to keep.
        XCTAssertEqual(SharedInterfaceInstant.keepingStored(sentEnd, stored: nil), sentEnd)
    }

    func testWaitMinutesTravelsValidatesAndIsLeftAloneWhenAbsent() throws {
        var original = group()
        original.modificationPolicy.allowsTimeExtensions = true
        original.modificationPolicy.setTemporaryAccessWait(minutes: 20)
        var dto = SharedInterfaceGroup(original)
        XCTAssertEqual(dto.temporaryPolicy.waitMinutes, 20)
        dto.temporaryPolicy.waitMinutes = 45
        XCTAssertEqual(try dto.merging(into: original).modificationPolicy.effectiveTemporaryAccessWaitMinutes, 45)
        dto.temporaryPolicy.waitMinutes = nil
        XCTAssertEqual(try dto.merging(into: original).modificationPolicy.effectiveTemporaryAccessWaitMinutes, 20,
                       "A screen that does not know the field leaves it alone")
        dto.temporaryPolicy.waitMinutes = 1_441
        XCTAssertThrowsError(try dto.merging(into: original))
        dto.temporaryPolicy.waitMinutes = -1
        XCTAssertThrowsError(try dto.merging(into: original))
        dto.temporaryPolicy.waitMinutes = 0
        XCTAssertNil(try dto.merging(into: original).modificationPolicy.temporaryAccessWaitMinutes)
    }

    /// A bonus peek during peek downtime: nothing starts and nothing is
    /// charged until the host has checked the typed 20-word passage.
    @MainActor
    func testADowntimeBonusPeekStartsOnlyAfterItsTwentyWordPassage() async throws {
        let passage = CommitmentPassage.generate(wordCount: PeekDowntime.passageWords)
        XCTAssertEqual(passage.split(whereSeparator: \.isWhitespace).count, 20)
        let now = Date(timeIntervalSince1970: 1_799_676_800)
        let social = UUID(), device = UUID()
        let terms = PeekTerms(minutes: 8, intervalHours: 8, bonusPenaltyDays: 4,
                              downtime: [PeekDowntimeWindow(days: Array(1...7), start: 0, end: 0)])
        let ledger = LocalPassLedger(storage: InMemoryKeyValueLedger(), kind: .peek)
        var penalties: [PeekPenalty] = []
        let store = SharedInterfaceChallengeStore()
        let issued = store.issue(passage: passage, revision: "r1") { _ in
            // What the host does on acceptance: validate again in full, then start.
            let verdict = Peek.bonusVerdict(otherwise: .eligible, regularAvailableAt: nil, minutes: 8, inDowntime: true)
            let started = try Peek.validateBonus(groupID: social, terms: terms, penaltyMinutes: 0,
                active: ledger.activePasses(), candidates: [.init(id: social, name: "Social", verdict: verdict)],
                startedAt: now, deviceID: device)
            ledger.start(started.pass)
            penalties.append(started.penalty)
        }
        do {
            try await store.submit(id: issued.id, typed: "let me in", revision: "r1")
            XCTFail("A wrong passage must be refused")
        } catch let error as SharedInterfaceError { XCTAssertEqual(error.message, "The passage does not match.") }
        XCTAssertTrue(ledger.activePasses().isEmpty, "Nothing opened")
        XCTAssertTrue(penalties.isEmpty, "Nothing charged")
        try await store.submit(id: issued.id, typed: passage, revision: "r1")
        XCTAssertEqual(ledger.activePasses().count, 1)
        XCTAssertEqual(ledger.activePasses().first?.bonus, true)
        XCTAssertEqual(penalties.map(\.minutes), [2], "The usual cost: ceil(8 / 5)")
        XCTAssertTrue(ledger.peekUses().isEmpty, "The regular peek is not used up")
        XCTAssertFalse(store.isOpen(issued.id), "One passage, one bonus peek")
    }
}
