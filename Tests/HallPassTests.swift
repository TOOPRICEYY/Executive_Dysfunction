import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

/// Hall passes and peeks: the pure rules every host shares.
final class HallPassTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let day: TimeInterval = 86_400

    // MARK: Rolling allowance

    func testTwoPerWeekByDefaultAndAUseComesBackExactlySevenDaysLater() {
        XCTAssertEqual(HallPassAllowance.evaluate(uses: [], perWeek: HallPass.defaultPerWeek, now: now),
                       HallPassAllowance(perWeek: 2, left: 2, nextBackAt: nil))
        let used = now
        let one = HallPassAllowance.evaluate(uses: [used], perWeek: 2, now: now.addingTimeInterval(60))
        XCTAssertEqual(one.left, 1)
        XCTAssertEqual(one.nextBackAt, used.addingTimeInterval(7 * day))
        let before = HallPassAllowance.evaluate(uses: [used], perWeek: 2, now: used.addingTimeInterval(7 * day - 1))
        XCTAssertEqual(before.left, 1, "Not back one second early")
        let back = HallPassAllowance.evaluate(uses: [used], perWeek: 2, now: used.addingTimeInterval(7 * day))
        XCTAssertEqual(back, HallPassAllowance(perWeek: 2, left: 2, nextBackAt: nil))
    }

    func testNoneLeftNamesWhenTheNextOneReturnsEvenAfterLowering() {
        let first = now, second = now.addingTimeInterval(2 * day)
        let none = HallPassAllowance.evaluate(uses: [second, first], perWeek: 2, now: now.addingTimeInterval(3 * day))
        XCTAssertEqual(none.left, 0)
        XCTAssertEqual(none.nextBackAt, first.addingTimeInterval(7 * day))
        // Lowered to one: the older use returning still leaves none, so the
        // next free pass comes when the newer one returns.
        let lowered = HallPassAllowance.evaluate(uses: [first, second], perWeek: 1, now: now.addingTimeInterval(3 * day))
        XCTAssertEqual(lowered.left, 0)
        XCTAssertEqual(lowered.nextBackAt, second.addingTimeInterval(7 * day))
        XCTAssertNil(HallPassAllowance.evaluate(uses: [first], perWeek: 0, now: now).nextBackAt)
        XCTAssertEqual(HallPassAllowance.evaluate(uses: [], perWeek: 99, now: now).perWeek, 7, "Clamped to 0-7")
    }

    func testMovingTheClockForwardDoesNotBringPassesBackWhenJudgedByTrustedTime() {
        // The hosts judge returns with CloudTrustedTime (the earlier clock):
        // a wall clock eight days ahead does not count.
        let wallAhead = now.addingTimeInterval(8 * day)
        let trusted = min(wallAhead, now.addingTimeInterval(60))
        XCTAssertEqual(HallPassAllowance.evaluate(uses: [now], perWeek: 1, now: trusted).left, 0)
    }

    // MARK: Delayed raise, immediate lower, cancel

    func testLoweringAppliesAtOnceAndRaisingWaitsSevenDays() {
        let start = CloudHallPassSettings.standard
        let lowered = start.setting(HallPassCount(perWeek: 1), at: now)
        XCTAssertEqual(lowered.effectivePerWeek(at: now), 1)
        XCTAssertNil(lowered.pending)

        let raised = lowered.setting(HallPassCount(perWeek: 3), at: now)
        XCTAssertEqual(raised.effectivePerWeek(at: now), 1)
        XCTAssertEqual(raised.waiting(at: now)?.value.perWeek, 3)
        XCTAssertEqual(raised.waiting(at: now)?.effectiveAt, now.addingTimeInterval(7 * day))
        XCTAssertEqual(raised.effectivePerWeek(at: now.addingTimeInterval(7 * day - 1)), 1)
        XCTAssertEqual(raised.effectivePerWeek(at: now.addingTimeInterval(7 * day)), 3)

        // Asking again for the waiting value keeps its date; a new value restarts it.
        let later = now.addingTimeInterval(2 * day)
        XCTAssertEqual(raised.setting(HallPassCount(perWeek: 3), at: later).pending?.effectiveAt, now.addingTimeInterval(7 * day))
        XCTAssertEqual(raised.setting(HallPassCount(perWeek: 4), at: later).pending?.effectiveAt, later.addingTimeInterval(7 * day))
        // Lowering drops a waiting raise; so does cancelling.
        XCTAssertNil(raised.setting(HallPassCount(perWeek: 0), at: later).pending)
        XCTAssertEqual(raised.setting(HallPassCount(perWeek: 0), at: later).effectivePerWeek(at: later), 0)
        let cancelled = raised.cancellingPending(at: later)
        XCTAssertNil(cancelled.pending)
        XCTAssertEqual(cancelled.effectivePerWeek(at: now.addingTimeInterval(30 * day)), 1)
    }

    func testAbsenceNeverResetsAndAnUnwaitedRaiseIsMadeToWait() {
        let known = CloudHallPassSettings(current: HallPassCount(perWeek: 0))
        // An older build re-saved the document without the field.
        XCTAssertEqual(CloudHallPassSettings.resolve(incoming: nil, lastKnown: known, at: now), known)
        // A hand-written (or delay-skipping) raise straight to 7 waits from now.
        let forged = CloudHallPassSettings(current: HallPassCount(perWeek: 7))
        let resolved = CloudHallPassSettings.resolve(incoming: forged, lastKnown: known, at: now)
        XCTAssertEqual(resolved?.effectivePerWeek(at: now), 0)
        XCTAssertEqual(resolved?.waiting(at: now)?.effectiveAt, now.addingTimeInterval(7 * day))
        // Seen again a day later, it keeps the first date rather than sliding forever.
        let again = CloudHallPassSettings.resolve(incoming: forged, lastKnown: resolved, at: now.addingTimeInterval(day))
        XCTAssertEqual(again?.waiting(at: now.addingTimeInterval(day))?.effectiveAt, now.addingTimeInterval(7 * day))
        // A proper delayed raise from another device and a lowering both pass.
        let proper = known.setting(HallPassCount(perWeek: 2), at: now)
        XCTAssertEqual(CloudHallPassSettings.resolve(incoming: proper, lastKnown: known, at: now), proper)
        let lower = CloudHallPassSettings(current: HallPassCount(perWeek: 1))
        XCTAssertEqual(CloudHallPassSettings.resolve(incoming: CloudHallPassSettings(current: HallPassCount(perWeek: 0)),
                                                     lastKnown: lower, at: now)?.effectivePerWeek(at: now), 0)
    }

    func testRetentionResolverKeepsTheLastValueInTheLedger() {
        let ledger = InMemoryKeyValueLedger()
        let resolve: (CloudHallPassSettings?) -> CloudHallPassSettings? =
            LocalPassSettingsRetention.resolver(key: LocalPassSettingsRetention.hallPassKey, defaults: ledger, now: { self.now })
        XCTAssertNil(resolve(nil), "Nothing known and nothing sent: absent, so the document stays as before")
        let zero = CloudHallPassSettings(current: HallPassCount(perWeek: 0))
        XCTAssertEqual(resolve(zero), zero)
        XCTAssertEqual(resolve(nil), zero, "A later document without the field keeps 0")
    }

    func testDocumentWithoutTheSettingsEncodesAsBefore() throws {
        let plain = try JSONEncoder().encode(CloudPreferencesDocument())
        let text = String(decoding: plain, as: UTF8.self)
        XCTAssertFalse(text.contains("hallPasses"))
        XCTAssertFalse(text.contains("peeks"))
        var document = CloudPreferencesDocument()
        document.hallPasses = CloudHallPassSettings.standard.setting(HallPassCount(perWeek: 1), at: now)
        document.peeks = CloudPeekSettings.standard.setting(PeekTerms(minutes: 5, intervalHours: 12), at: now)
        let decoded = try JSONDecoder().decode(CloudPreferencesDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(decoded.effectiveHallPasses.effectivePerWeek(at: now), 1)
        XCTAssertEqual(decoded.effectivePeeks.effective(at: now), PeekTerms(minutes: 5, intervalHours: 12))
        XCTAssertEqual(CloudPreferencesDocument().effectivePeeks.effective(at: now), PeekTerms(minutes: 8, intervalHours: 8))
    }

    // MARK: Peek terms

    func testPeekTighteningAppliesAtOnceAndLooseningWaitsPerDimension() {
        let start = CloudPeekSettings.standard
        let tighter = start.setting(PeekTerms(minutes: 5, intervalHours: 12), at: now)
        XCTAssertEqual(tighter.effective(at: now), PeekTerms(minutes: 5, intervalHours: 12))
        XCTAssertNil(tighter.pending)
        // Longer peeks but also longer gaps: the gap applies now, the length waits.
        let mixed = start.setting(PeekTerms(minutes: 15, intervalHours: 12), at: now)
        XCTAssertEqual(mixed.effective(at: now), PeekTerms(minutes: 8, intervalHours: 12))
        XCTAssertEqual(mixed.waiting(at: now)?.value, PeekTerms(minutes: 15, intervalHours: 12))
        XCTAssertEqual(mixed.effective(at: now.addingTimeInterval(7 * day)), PeekTerms(minutes: 15, intervalHours: 12))
        XCTAssertEqual(mixed.cancellingPending(at: now).effective(at: now.addingTimeInterval(30 * day)),
                       PeekTerms(minutes: 8, intervalHours: 12))
        XCTAssertEqual(PeekTerms(minutes: 90, intervalHours: 0), PeekTerms(minutes: 30, intervalHours: 1), "Clamped")
    }

    func testOnePeekPerIntervalCountedFromItsStart() {
        XCTAssertNil(Peek.availableAt(lastStartedAt: nil, intervalHours: 8, now: now))
        XCTAssertEqual(Peek.availableAt(lastStartedAt: now, intervalHours: 8, now: now.addingTimeInterval(8 * 3_600 - 1)),
                       now.addingTimeInterval(8 * 3_600))
        XCTAssertNil(Peek.availableAt(lastStartedAt: now, intervalHours: 8, now: now.addingTimeInterval(8 * 3_600)))
    }

    func testPeekValidationCoversExactlyOneGroup() throws {
        let id = UUID()
        let ok = [HallPassRequest.Candidate(id: id, name: "Social", verdict: .eligible)]
        let peek = try Peek.validate(groupID: id, terms: .standard, uses: [], active: [], candidates: ok, startedAt: now)
        XCTAssertEqual(peek.kind, .peek)
        XCTAssertEqual(peek.ruleIDs, [id])
        XCTAssertEqual(peek.endsAt, now.addingTimeInterval(8 * 60))
        XCTAssertEqual(peek.reason, "")
        XCTAssertThrowsError(try Peek.validate(groupID: id, terms: .standard,
                                               uses: [PeekUse(startedAt: now.addingTimeInterval(-3_600), ruleIDs: [id])],
                                               active: [], candidates: ok, startedAt: now, format: { _ in "9:40 PM" })) { error in
            XCTAssertEqual((error as? HallPassRequest.Refusal)?.message, "Social: Next peek at 9:40 PM.")
        }
        let notBlocking = [HallPassRequest.Candidate(id: id, name: "Social", verdict: .init(ok: false, reason: "Not blocking right now."))]
        XCTAssertThrowsError(try Peek.validate(groupID: id, terms: .standard, uses: [], active: [],
                                               candidates: notBlocking, startedAt: now)) { error in
            XCTAssertEqual((error as? HallPassRequest.Refusal)?.message, "Social: Not blocking right now.")
        }
    }

    // MARK: One peek per group

    func testEachGroupsPeekComesBackIntervalHoursAfterThatGroupsLastPeek() {
        let social = UUID(), news = UUID()
        let uses = [PeekUse(startedAt: now, ruleIDs: [social]),
                    PeekUse(startedAt: now.addingTimeInterval(2 * 3_600), ruleIDs: [news])]
        let later = now.addingTimeInterval(3 * 3_600)
        XCTAssertEqual(Peek.availableAt(for: social, uses: uses, intervalHours: 8, now: later), now.addingTimeInterval(8 * 3_600))
        XCTAssertEqual(Peek.availableAt(for: news, uses: uses, intervalHours: 8, now: later), now.addingTimeInterval(10 * 3_600))
        XCTAssertNil(Peek.availableAt(for: social, uses: uses, intervalHours: 8, now: now.addingTimeInterval(8 * 3_600)),
                     "Rolling: back exactly at its own start plus the interval")
        XCTAssertNotNil(Peek.availableAt(for: news, uses: uses, intervalHours: 8, now: now.addingTimeInterval(8 * 3_600)))
        XCTAssertNil(Peek.availableAt(for: UUID(), uses: uses, intervalHours: 8, now: later), "An unpeeked group has its peek")
    }

    func testPeekingOneGroupNeverUsesAnothersAndSeveralRunAtOnce() throws {
        let storage = InMemoryKeyValueLedger()
        let ledger = LocalPassLedger(storage: storage, kind: .peek)
        let social = UUID(), news = UUID()
        let candidates = [HallPassRequest.Candidate(id: social, name: "Social", verdict: .eligible),
                          HallPassRequest.Candidate(id: news, name: "News", verdict: .eligible)]
        let first = try Peek.validate(groupID: social, terms: .standard, uses: ledger.peekUses(), active: ledger.activePasses(),
                                      candidates: candidates, startedAt: now)
        ledger.start(first)
        XCTAssertThrowsError(try Peek.validate(groupID: social, terms: .standard, uses: ledger.peekUses(),
                                               active: ledger.activePasses(), candidates: candidates,
                                               startedAt: now.addingTimeInterval(60), format: { _ in "T" })) { error in
            XCTAssertEqual((error as? HallPassRequest.Refusal)?.message, "Social: A peek is running until T.")
        }
        let second = try Peek.validate(groupID: news, terms: PeekTerms(minutes: 5, intervalHours: 8), uses: ledger.peekUses(),
                                       active: ledger.activePasses(), candidates: candidates, startedAt: now.addingTimeInterval(120))
        ledger.start(second)
        XCTAssertEqual(Set(ledger.currentPasses(at: now.addingTimeInterval(180)).map(\.ruleIDs)), [[social], [news]],
                       "Both peeks run at once, each on its own group")
        // News ends first (5 min from 2 min); Social keeps running to 8 min.
        let mid = now.addingTimeInterval(7 * 60 + 30)
        XCTAssertEqual(ledger.currentPasses(at: mid).map(\.id), [first.id])
        XCTAssertEqual(ledger.activePasses().map(\.id), [first.id], "Only the finished one is cleared")
        XCTAssertTrue(ledger.currentPasses(at: now.addingTimeInterval(8 * 60)).isEmpty)
        XCTAssertEqual(Set(ledger.peekUses().compactMap(\.ruleIDs).flatMap { $0 }), [social, news])
    }

    func testEndingOnePeekByIDLeavesTheOthersRunning() {
        let ledger = LocalPassLedger(storage: InMemoryKeyValueLedger(), kind: .peek)
        let a = LocalPass(kind: .peek, ruleIDs: [UUID()], startedAt: now, endsAt: now.addingTimeInterval(480))
        let b = LocalPass(kind: .peek, ruleIDs: [UUID()], startedAt: now, endsAt: now.addingTimeInterval(480))
        ledger.start(a)
        ledger.start(b)
        XCTAssertEqual(ledger.end(id: a.id), a)
        XCTAssertEqual(ledger.activePasses(), [b])
        XCTAssertEqual(ledger.peekUses().count, 2, "No refund")
        var marked = b
        marked.restoreUsageRuleIDs = b.ruleIDs
        ledger.save(marked)
        XCTAssertEqual(ledger.activePasses(), [marked], "Saving replaces by id")
    }

    func testPeekUsesKeepOnlyTheLatestPerGroup() {
        let a = UUID(), b = UUID()
        let uses = [PeekUse(startedAt: now, ruleIDs: [a]),
                    PeekUse(startedAt: now.addingTimeInterval(10), ruleIDs: nil),
                    PeekUse(startedAt: now.addingTimeInterval(20), ruleIDs: [a, b]),
                    PeekUse(startedAt: now.addingTimeInterval(30), ruleIDs: [a]),
                    PeekUse(startedAt: now.addingTimeInterval(5), ruleIDs: nil)]
        XCTAssertEqual(LocalPassLedger.compacted(uses).map(\.startedAt),
                       [10, 20, 30].map { now.addingTimeInterval($0) })
    }

    func testUsePeekNamesOneGroupAndAnOlderScreensSingleElementListStillWorks() throws {
        let id = UUID()
        XCTAssertEqual(try Peek.requestedGroupID(["groupID": id.uuidString]), id)
        XCTAssertEqual(try Peek.requestedGroupID(["groupIDs": [id.uuidString]]), id)
        XCTAssertThrowsError(try Peek.requestedGroupID(["groupIDs": [id.uuidString, UUID().uuidString]])) { error in
            XCTAssertEqual((error as? HallPassRequest.Refusal)?.message, "A peek covers one group. Peek at each group on its own.")
        }
        XCTAssertThrowsError(try Peek.requestedGroupID(["groupIDs": [String]()]))
        XCTAssertThrowsError(try Peek.requestedGroupID([:]))
        XCTAssertThrowsError(try Peek.requestedGroupID(["groupID": "not a uuid"]))
    }

    // MARK: Upgrading from one device-wide peek never grants one

    func testALegacyDeviceWidePeekUseCountsAgainstEveryGroupUntilItAgesOut() throws {
        let storage = InMemoryKeyValueLedger()
        let usedAt = now.addingTimeInterval(-3_600)
        storage.set(try JSONEncoder().encode([usedAt]), forKey: LocalPassLedger.legacyPeekUsesKey)
        let ledger = LocalPassLedger(storage: storage, kind: .peek)
        XCTAssertEqual(ledger.peekUses(), [PeekUse(startedAt: usedAt, ruleIDs: nil)])
        for group in [UUID(), UUID()] {
            XCTAssertEqual(Peek.availableAt(for: group, uses: ledger.peekUses(), intervalHours: 8, now: now),
                           usedAt.addingTimeInterval(8 * 3_600), "No group gets a peek from the upgrade")
            XCTAssertNil(Peek.availableAt(for: group, uses: ledger.peekUses(), intervalHours: 8,
                                          now: usedAt.addingTimeInterval(8 * 3_600)))
        }
        // The first per-group peek after it keeps the legacy use.
        let social = UUID()
        ledger.start(LocalPass(kind: .peek, ruleIDs: [social], startedAt: usedAt.addingTimeInterval(8 * 3_600),
                               endsAt: usedAt.addingTimeInterval(8 * 3_600 + 480)))
        XCTAssertEqual(ledger.peekUses().count, 2)
        XCTAssertNotNil(storage.data(forKey: "peek.uses.v2"))
    }

    func testALegacyRunningPeekCountsOnlyAgainstTheGroupsItRecorded() throws {
        let storage = InMemoryKeyValueLedger()
        let social = UUID(), news = UUID(), other = UUID()
        let older = now.addingTimeInterval(-20 * 3_600)
        let legacy = LocalPass(kind: .peek, ruleIDs: [social, news], startedAt: now.addingTimeInterval(-60),
                               endsAt: now.addingTimeInterval(420))
        storage.set(try JSONEncoder().encode([older, legacy.startedAt]), forKey: LocalPassLedger.legacyPeekUsesKey)
        storage.set(try JSONEncoder().encode(legacy), forKey: LocalPassLedger.legacyPeekActiveKey)
        let ledger = LocalPassLedger(storage: storage, kind: .peek)
        XCTAssertEqual(ledger.activePasses(), [legacy], "The running peek keeps running")
        XCTAssertNotNil(Peek.availableAt(for: social, uses: ledger.peekUses(), intervalHours: 8, now: now))
        XCTAssertNotNil(Peek.availableAt(for: news, uses: ledger.peekUses(), intervalHours: 8, now: now))
        XCTAssertNil(Peek.availableAt(for: other, uses: ledger.peekUses(), intervalHours: 8, now: now),
                     "The older use (20 h ago) has aged out; the running one named its groups")
        // Starting another group's peek carries both groups' use over.
        ledger.start(LocalPass(kind: .peek, ruleIDs: [other], startedAt: now, endsAt: now.addingTimeInterval(480)))
        XCTAssertEqual(ledger.activePasses().count, 2)
        XCTAssertNotNil(Peek.availableAt(for: social, uses: ledger.peekUses(), intervalHours: 8, now: now.addingTimeInterval(60)))
        XCTAssertNotNil(Peek.availableAt(for: other, uses: ledger.peekUses(), intervalHours: 8, now: now.addingTimeInterval(60)))
    }

    func testDamagedPeekUsesNeverHandOutPeeks() {
        let storage = InMemoryKeyValueLedger()
        storage.set(Data("garbage".utf8), forKey: "peek.uses.v2")
        let uses = LocalPassLedger(storage: storage, kind: .peek).peekUses()
        XCTAssertNotNil(Peek.availableAt(for: UUID(), uses: uses, intervalHours: 1, now: Date()))
    }

    // MARK: Eligibility

    func testEligibilityReasons() {
        func verdict(onDevice: Bool = true, enabled: Bool = true, lockdown: Date? = nil, retreat: String? = nil, allowed: Bool = true) -> HallPassEligibility.Verdict {
            HallPassEligibility.evaluate(isOnDevice: onDevice, isEnabled: enabled, lockdownUntil: lockdown, retreatName: retreat,
                                         allowsHallPasses: allowed, deviceName: "iPhone", now: now)
        }
        XCTAssertEqual(verdict(), .eligible)
        XCTAssertEqual(verdict(lockdown: now.addingTimeInterval(60)).reason, "Held by a lockdown.")
        XCTAssertEqual(verdict(lockdown: now.addingTimeInterval(-60)), .eligible, "A finished lockdown holds nothing")
        XCTAssertEqual(verdict(retreat: "Exam week").reason, "Held by the running Retreat “Exam week”.")
        XCTAssertEqual(verdict(allowed: false).reason, "Hall passes are turned off for this group.")
        XCTAssertEqual(verdict(enabled: false).reason, "This group is off.")
        XCTAssertEqual(verdict(onDevice: false).reason, "Not on this iPhone.")
        XCTAssertFalse(verdict(lockdown: now.addingTimeInterval(60), allowed: true).ok)
    }

    // MARK: The request: explanation, duration, groups, one at a time

    private func request(
        _ ids: [UUID]? = nil,
        minutes: Int = 60,
        reason: String = "Writing the grant report tonight",
        left: Int = 2,
        active: LocalPass? = nil,
        candidates: [HallPassRequest.Candidate]? = nil
    ) throws -> LocalPass {
        let id = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        return try HallPassRequest.validate(
            groupIDs: ids ?? [id], minutes: minutes, reason: reason,
            allowance: HallPassAllowance(perWeek: 2, left: left, nextBackAt: left == 0 ? now.addingTimeInterval(day) : nil),
            active: active,
            candidates: candidates ?? [.init(id: id, name: "Social", verdict: .eligible)],
            startedAt: now)
    }

    func testTwentyCharactersTrimmedCountingCharactersNotWordsOrUnits() throws {
        XCTAssertThrowsError(try request(reason: String(repeating: "a", count: 19)))
        XCTAssertNoThrow(try request(reason: String(repeating: "a", count: 20)))
        XCTAssertThrowsError(try request(reason: "   " + String(repeating: "a", count: 19) + "\n\t "), "Trimmed first")
        XCTAssertEqual(try request(reason: "  " + String(repeating: "b", count: 20) + "  ").reason, String(repeating: "b", count: 20))
        // A family emoji is many code points and UTF-16 units but one character.
        XCTAssertEqual(HallPass.reasonLength("👨‍👩‍👧‍👦"), 1)
        XCTAssertThrowsError(try request(reason: String(repeating: "👨‍👩‍👧‍👦", count: 19)))
        XCTAssertNoThrow(try request(reason: String(repeating: "👨‍👩‍👧‍👦", count: 20)))
        // "é" as one code point or as e + combining accent: one character either way.
        XCTAssertEqual(HallPass.reasonLength("e\u{301}"), 1)
        XCTAssertNoThrow(try request(reason: String(repeating: "e\u{301}", count: 20)))
        XCTAssertThrowsError(try request(reason: String(repeating: "x", count: 1_001)))
    }

    func testDurationBounds() throws {
        for minutes in HallPass.durations { XCTAssertNoThrow(try request(minutes: minutes)) }
        for minutes in [0, 10, 45, 481, 600, -30] { XCTAssertThrowsError(try request(minutes: minutes), "\(minutes)") }
        let eight = try request(minutes: 480)
        XCTAssertEqual(eight.endsAt, now.addingTimeInterval(8 * 3_600))
        XCTAssertEqual(eight.kind, .hallPass)
    }

    func testRefusals() {
        let id = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        XCTAssertThrowsError(try request(left: 0)) { error in
            XCTAssertTrue((error as? HallPassRequest.Refusal)?.message.hasPrefix("No hall passes left.") == true)
        }
        let running = LocalPass(ruleIDs: [id], startedAt: now.addingTimeInterval(-60), endsAt: now.addingTimeInterval(600), reason: "x")
        XCTAssertThrowsError(try request(active: running), "One hall pass at a time")
        XCTAssertNoThrow(try request(active: LocalPass(ruleIDs: [id], startedAt: now.addingTimeInterval(-7_200),
                                                       endsAt: now.addingTimeInterval(-60), reason: "x")), "A finished one does not count")
        XCTAssertThrowsError(try request([]))
        XCTAssertThrowsError(try request([id, id]), "Duplicates")
        XCTAssertThrowsError(try request([UUID()]), "Unknown group")
        XCTAssertThrowsError(try request(candidates: [.init(id: id, name: "Social",
            verdict: .init(ok: false, reason: "Held by a lockdown."))])) { error in
            XCTAssertEqual((error as? HallPassRequest.Refusal)?.message, "Social: Held by a lockdown.")
        }
        XCTAssertEqual(HallPassRequest.unavailableReason(allowance: HallPassAllowance(perWeek: 0, left: 0, nextBackAt: nil),
                                                         active: nil, now: now, format: { _ in "" }),
                       "Hall passes are set to 0 per week.")
    }

    // MARK: Bounds and clocks

    func testAPassNeverOutlastsItsKindsCapWhateverWasStored() {
        let hall = LocalPass(kind: .hallPass, ruleIDs: [UUID()], startedAt: now, endsAt: now.addingTimeInterval(30 * day))
        XCTAssertEqual(hall.boundedEnd, now.addingTimeInterval(8 * 3_600))
        let peek = LocalPass(kind: .peek, ruleIDs: [UUID()], startedAt: now, endsAt: now.addingTimeInterval(day))
        XCTAssertEqual(peek.boundedEnd, now.addingTimeInterval(30 * 60))
        XCTAssertTrue(peek.isActive(at: now.addingTimeInterval(29 * 60)))
        XCTAssertFalse(peek.isActive(at: now.addingTimeInterval(30 * 60)))
    }

    func testEveryClockMustAgreeThePassIsOpen() {
        let pass = LocalPass(ruleIDs: [UUID()], startedAt: now, endsAt: now.addingTimeInterval(3_600))
        XCTAssertTrue(pass.isActive(at: now.addingTimeInterval(60)))
        // The wall clock was moved back an hour before the end: trusted time
        // says it is over, so it is over.
        XCTAssertFalse(pass.isActive(at: now.addingTimeInterval(1_800), trusted: now.addingTimeInterval(3_700)))
        // Moved forward past the start? Not before it actually started.
        XCTAssertFalse(pass.isActive(at: now.addingTimeInterval(60), trusted: now.addingTimeInterval(-60)))
    }

    // MARK: Ledger: local only, no refund

    func testLedgerRecordsUseEndsWithoutRefundAndTouchesOnlyItsOwnKeys() {
        let storage = InMemoryKeyValueLedger()
        let ledger = LocalPassLedger(storage: storage, kind: .hallPass)
        let pass = LocalPass(ruleIDs: [UUID()], startedAt: now, endsAt: now.addingTimeInterval(3_600), reason: "Writing the grant report tonight")
        ledger.start(pass)
        XCTAssertEqual(ledger.current(at: now.addingTimeInterval(60)), pass)
        XCTAssertEqual(ledger.allowance(perWeek: 2, now: now.addingTimeInterval(60)).left, 1)
        XCTAssertEqual(ledger.end(), pass)
        XCTAssertNil(ledger.active())
        XCTAssertEqual(ledger.allowance(perWeek: 2, now: now.addingTimeInterval(120)).left, 1, "Ending early gives nothing back")
        // Nothing reaches the temporary-access ledger, budget or backoff keys.
        XCTAssertEqual(Set(storage.values.keys), ["hall-pass.uses.v1"])
        XCTAssertNil(storage.data(forKey: TemporaryAllowanceBackoff.defaultsKey))

        let peeks = LocalPassLedger(storage: storage, kind: .peek)
        XCTAssertNil(peeks.active(), "Kinds are kept apart")
        peeks.start(LocalPass(kind: .peek, ruleIDs: [UUID()], startedAt: now, endsAt: now.addingTimeInterval(480)))
        XCTAssertEqual(peeks.lastStartedAt, now)
        XCTAssertNil(peeks.current(at: now.addingTimeInterval(600)), "A finished peek is cleared")
        XCTAssertNil(peeks.active())
        XCTAssertEqual(Set(storage.values.keys), ["hall-pass.uses.v1", "peek.uses.v2", "peek.active.v2"])
    }

    func testHistoryRecordsOneEventPerGroupWithTheExplanation() {
        let a = UUID(), b = UUID()
        let pass = LocalPass(ruleIDs: [a, b], startedAt: now, endsAt: now.addingTimeInterval(7_200), reason: "Writing the grant report tonight")
        let events = BypassEvent.hallPass(pass, names: [a: "Social", b: "News"])
        XCTAssertEqual(events.map(\.groupName), ["Social", "News"])
        XCTAssertTrue(events.allSatisfy { $0.source == .hallPass && $0.reflection == pass.reason && $0.grantedMinutes == 120 && $0.isValid })
        XCTAssertEqual(BypassEvent.hallPass(pass, names: [:]).map(\.id), events.map(\.id), "Stable ids: recording twice adds nothing")
        let peek = BypassEvent.hallPass(LocalPass(kind: .peek, ruleIDs: [a], startedAt: now, endsAt: now.addingTimeInterval(480)), names: [:])
        XCTAssertEqual(peek.first?.source, .peek)
        XCTAssertNil(peek.first?.reflection)
        XCTAssertEqual(BypassEvent.Source.hallPass.title, "Hall pass")
    }

    // MARK: The per-group switch is part of the lock

    func testTheSwitchIsStoredOnlyWhenOffAndRestrictiveMaximumKeepsItOff() throws {
        var policy = CloudRuleLockdownPreference(severity: "delayed")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(policy), as: UTF8.self).contains("allowsHallPasses"))
        policy.setAllowsHallPasses(false)
        let decoded = try JSONDecoder().decode(CloudRuleLockdownPreference.self, from: JSONEncoder().encode(policy))
        XCTAssertFalse(decoded.effectiveAllowsHallPasses)
        let on = CloudRuleLockdownPreference(severity: "delayed")
        XCTAssertFalse(CloudRuleLockdownPreference.restrictiveMaximum([on, policy]).effectiveAllowsHallPasses)
        XCTAssertFalse(CloudRuleLockdownPreference.restrictiveMaximum([CloudRuleLockdownPreference(severity: "none"), policy]).effectiveAllowsHallPasses,
                       "Independent of the edit lock, like temporary access")
        // Turning it back on is a loosening, turning it off is not.
        XCTAssertFalse(CloudAppDefaultPolicy.isSameOrStricter(on, than: policy))
        XCTAssertTrue(CloudAppDefaultPolicy.isSameOrStricter(policy, than: on))
        // App default carries the group's own switch.
        var inheriting = CloudRuleLockdownPreference(severity: "appDefault")
        inheriting.setAllowsHallPasses(false)
        XCTAssertFalse(inheriting.resolvingAppDefault(to: CloudRuleLockdownPreference(severity: "delayed")).effectiveAllowsHallPasses)
    }

    func testTurningTheSwitchOnInARunningRetreatIsAWeakening() {
        let start = now.addingTimeInterval(-3_600)
        var group = CloudBlockingGroup(id: UUID())
        group.name = "Social"
        group.targets = CloudBlockingTargets(domains: [CloudDomainPreference(domain: "x.com", category: "social", source: "manual")])
        group.modificationPolicy = CloudRuleLockdownPreference(severity: "none")
        group.modificationPolicy.setAllowsHallPasses(false)
        var existing = CloudRetreat()
        existing.name = "Exam week"
        existing.state = .active
        existing.plannedStart = start
        existing.plannedEnd = now.addingTimeInterval(3 * day)
        existing.versions = [CloudRetreatVersion(id: UUID(), number: 1, createdAt: start, blockingGroups: [group],
                                                 modificationPolicy: CloudRuleLockdownPreference(severity: "none"))]
        existing.currentVersionNumber = 1
        var proposed = existing
        proposed.versions[0].blockingGroups[0].modificationPolicy.setAllowsHallPasses(true)
        XCTAssertTrue(CloudRetreatEarlyEndGate.weakensActiveRetreat(existing, proposed: proposed, activityGroups: [],
                                                                    appDefault: CloudRuleLockdownPreference(severity: "none")))
        XCTAssertFalse(CloudRetreatEarlyEndGate.weakensActiveRetreat(proposed, proposed: existing, activityGroups: [],
                                                                     appDefault: CloudRuleLockdownPreference(severity: "none")))
    }

    func testSharedScreensReadAndSaveTheSwitch() throws {
        var group = CloudBlockingGroup(id: UUID())
        group.name = "Social"
        group.targets = CloudBlockingTargets()
        let shown = SharedInterfaceGroup(group)
        XCTAssertEqual(shown.hallPassAllowed, true)
        var edit = shown
        edit.hallPassAllowed = false
        XCTAssertFalse(try edit.merging(into: group).modificationPolicy.effectiveAllowsHallPasses)
        var untouched = shown
        untouched.hallPassAllowed = nil
        var off = group
        off.modificationPolicy.setAllowsHallPasses(false)
        XCTAssertFalse(try untouched.merging(into: off).modificationPolicy.effectiveAllowsHallPasses, "Absent: unchanged")
    }
}
