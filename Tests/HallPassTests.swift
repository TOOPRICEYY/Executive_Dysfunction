import XCTest
#if !DESKTOP_HOSTLESS_TESTS
@testable import Holdfast
#endif

/// Hall passes and peeks: the pure rules every host shares.
final class HallPassTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_799_676_800) // after `peekAmnestyCutoff`; same weekday and time as 1_790_000_000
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
        XCTAssertEqual(mixed.waiting(at: now)?.effectiveAt, now.addingTimeInterval(4 * day))
        XCTAssertEqual(mixed.effective(at: now.addingTimeInterval(4 * day - 1)), PeekTerms(minutes: 8, intervalHours: 12))
        XCTAssertEqual(mixed.effective(at: now.addingTimeInterval(4 * day)), PeekTerms(minutes: 15, intervalHours: 12))
        XCTAssertEqual(mixed.cancellingPending(at: now).effective(at: now.addingTimeInterval(30 * day)),
                       PeekTerms(minutes: 8, intervalHours: 12))
        XCTAssertEqual(PeekTerms(minutes: 90, intervalHours: 0), PeekTerms(minutes: 30, intervalHours: 1), "Clamped")
    }

    func testEachPeekSettingWaitsFourDaysWhileHallPassesWaitSeven() {
        XCTAssertEqual(PeekTerms.looseningDelay, 4 * day)
        XCTAssertEqual(HallPassCount.looseningDelay, 7 * day)
        let start = CloudPeekSettings(current: PeekTerms(minutes: 5, intervalHours: 12, bonusPenaltyDays: 10))
        let loosenings = [PeekTerms(minutes: 10, intervalHours: 12, bonusPenaltyDays: 10),  // longer peek
                          PeekTerms(minutes: 5, intervalHours: 6, bonusPenaltyDays: 10),   // shorter gap
                          PeekTerms(minutes: 5, intervalHours: 12, bonusPenaltyDays: 2)]   // shorter-lasting cost
        for requested in loosenings {
            let changed = start.setting(requested, at: now)
            XCTAssertEqual(changed.waiting(at: now)?.effectiveAt, now.addingTimeInterval(4 * day), "\(requested)")
            XCTAssertEqual(changed.effective(at: now.addingTimeInterval(4 * day - 1)), start.current, "\(requested)")
            XCTAssertEqual(changed.effective(at: now.addingTimeInterval(4 * day)), requested, "\(requested)")
        }
        // An unwaited loosening arriving from another device waits four days from now.
        let forged = CloudPeekSettings(current: PeekTerms(minutes: 30, intervalHours: 12, bonusPenaltyDays: 10))
        XCTAssertEqual(CloudPeekSettings.resolve(incoming: forged, lastKnown: start, at: now)?.waiting(at: now)?.effectiveAt,
                       now.addingTimeInterval(4 * day))
        // Hall passes keep the full seven days.
        XCTAssertEqual(CloudHallPassSettings.standard.setting(HallPassCount(perWeek: 5), at: now).pending?.effectiveAt,
                       now.addingTimeInterval(7 * day))
    }

    func testAPeekChangeRecordedUnderTheSevenDayDelayKeepsItsDate() throws {
        // A loosening asked for before the delay became four days was recorded
        // with a date seven days out. No request time was stored, so it keeps
        // that date: it neither applies sooner nor gets pushed later.
        let asked = now.addingTimeInterval(-day)
        let recorded = asked.addingTimeInterval(7 * day)
        let json = #"{"current":{"minutes":5,"intervalHours":8,"bonusPenaltyDays":4},"pending":{"value":{"minutes":10,"intervalHours":8,"bonusPenaltyDays":4},"effectiveAt":\#(recorded.timeIntervalSinceReferenceDate)}}"#
        let old = try JSONDecoder().decode(CloudPeekSettings.self, from: Data(json.utf8))
        XCTAssertEqual(old.waiting(at: now)?.effectiveAt, recorded)
        XCTAssertEqual(old.effective(at: asked.addingTimeInterval(4 * day)).minutes, 5, "Not sooner than recorded")
        XCTAssertEqual(old.effective(at: recorded.addingTimeInterval(-1)).minutes, 5)
        XCTAssertEqual(old.effective(at: recorded).minutes, 10)
        // Asking again for the same value, here or on another device, keeps the recorded date.
        XCTAssertEqual(old.setting(old.pending!.value, at: now).pending?.effectiveAt, recorded)
        XCTAssertEqual(CloudPeekSettings.resolve(incoming: old, lastKnown: old, at: now)?.pending?.effectiveAt, recorded)
        // Asking for something else starts a fresh four-day wait.
        let different = old.setting(PeekTerms(minutes: 12, intervalHours: 8), at: now)
        XCTAssertEqual(different.pending?.effectiveAt, now.addingTimeInterval(4 * day))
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
        let ledger = LocalPassLedger(storage: storage, kind: .peek)
        let uses = ledger.peekUses()
        XCTAssertNotNil(Peek.availableAt(for: UUID(), uses: uses, intervalHours: 1, now: Date()))
        XCTAssertEqual(ledger.peekUses().map(\.startedAt.timeIntervalSinceReferenceDate), uses.map(\.startedAt.timeIntervalSinceReferenceDate),
                       "The substitute use keeps its time, so peeks come back")
    }

    func testTighteningOnePartKeepsTheDateOfAnotherLoosening() {
        let waiting = CloudPeekSettings(current: PeekTerms(minutes: 5, intervalHours: 8, bonusPenaltyDays: 4))
            .setting(PeekTerms(minutes: 10, intervalHours: 8, bonusPenaltyDays: 4), at: now)
        let later = now.addingTimeInterval(3 * day)
        let next = waiting.setting(PeekTerms(minutes: 10, intervalHours: 8, bonusPenaltyDays: 7), at: later)
        XCTAssertEqual(next.current.minutes, 5)
        XCTAssertEqual(next.current.bonusPenaltyDays, 7, "The stricter part applies at once")
        XCTAssertEqual(next.pending?.effectiveAt, now.addingTimeInterval(4 * day))
        let looser = waiting.setting(PeekTerms(minutes: 11, intervalHours: 8, bonusPenaltyDays: 4), at: later)
        XCTAssertEqual(looser.pending?.effectiveAt, later.addingTimeInterval(4 * day))
    }

    func testRemovingFinishedPassesReturnsThemWithWhatToRestore() {
        let ledger = LocalPassLedger(storage: InMemoryKeyValueLedger(), kind: .peek)
        let group = UUID()
        ledger.start(LocalPass(kind: .peek, ruleIDs: [group], startedAt: now, endsAt: now.addingTimeInterval(480),
                               restoreUsageRuleIDs: [group]))
        XCTAssertTrue(ledger.removeFinished(at: now.addingTimeInterval(479)).isEmpty)
        XCTAssertEqual(ledger.removeFinished(at: now.addingTimeInterval(480)).map(\.restoreUsageRuleIDs), [[group]])
        XCTAssertTrue(ledger.activePasses().isEmpty)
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

/// Bonus peeks: their cost, the effective length, and the synced costs.
final class BonusPeekTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_799_676_800) // after `peekAmnestyCutoff`; same weekday and time as 1_790_000_000
    private let day: TimeInterval = 86_400
    private let device = UUID()

    private final class FakeCloud: LockdownCloudTransport {
        var stored: [String: Any] = [:]
        var values: [String: Any] { stored }
        func set(_ data: Data, forKey key: String) { stored[key] = data }
        func remove(_ key: String) { stored[key] = nil }
        func synchronize() {}
    }

    private func penalty(_ minutes: Int, started: Date? = nil, days: Double = 4, id: UUID = UUID()) -> PeekPenalty {
        let start = started ?? now
        return PeekPenalty(id: id, startedAt: start, minutes: minutes, expiresAt: start.addingTimeInterval(days * day), deviceID: device)
    }

    // MARK: Cost

    func testCostIsCeilingOfAFifthAndRefusedBelowOneMinute() {
        let table: [(Int, Int?)] = [(8, 2), (6, 2), (5, 1), (4, 1), (3, 1), (2, 1), (1, nil), (30, 6)]
        for (minutes, cost) in table {
            if let cost {
                XCTAssertEqual(Peek.bonusCost(minutes: minutes), cost, "\(minutes)")
                XCTAssertEqual(Peek.lengthAfterBonus(minutes: minutes), minutes - cost, "\(minutes)")
            } else {
                XCTAssertNil(Peek.lengthAfterBonus(minutes: minutes), "\(minutes) would go under a minute")
            }
        }
    }

    func testEffectiveLengthSubtractsCostsAndNeverGoesUnderOneMinute() {
        XCTAssertEqual(Peek.effectiveMinutes(configured: 8, penaltyMinutes: 0), 8)
        XCTAssertEqual(Peek.effectiveMinutes(configured: 8, penaltyMinutes: 2), 6)
        XCTAssertEqual(Peek.effectiveMinutes(configured: 8, penaltyMinutes: 50), 1)
        XCTAssertEqual(Peek.effectiveMinutes(configured: 8, penaltyMinutes: -5), 8, "A negative cost never lengthens")
    }

    func testCostsStackAndEachComesBackAtItsOwnExpiry() {
        var ledger = PeekPenaltyLedger()
        ledger.insert(penalty(2), now: now)                                   // 8 -> 6
        ledger.insert(penalty(2, started: now.addingTimeInterval(day)), now: now)  // 6 -> 4
        XCTAssertEqual(ledger.totalMinutes(at: now.addingTimeInterval(day)), 4)
        XCTAssertEqual(Peek.effectiveMinutes(configured: 8, penaltyMinutes: ledger.totalMinutes(at: now.addingTimeInterval(day))), 4)
        XCTAssertEqual(ledger.totalMinutes(at: now.addingTimeInterval(4 * day - 1)), 4)
        XCTAssertEqual(ledger.totalMinutes(at: now.addingTimeInterval(4 * day)), 2, "The first comes back at exactly four days")
        XCTAssertEqual(ledger.totalMinutes(at: now.addingTimeInterval(5 * day)), 0)
        XCTAssertEqual(ledger.unexpired(at: now.addingTimeInterval(day)).map(\.expiresAt),
                       [now.addingTimeInterval(4 * day), now.addingTimeInterval(5 * day)], "Soonest first")
    }

    // MARK: Offer and validation

    func testOfferedOnlyWhenTheRegularPeekIsUsedAndOtherwiseEligible() {
        let later = now.addingTimeInterval(3_600)
        XCTAssertEqual(Peek.bonusVerdict(otherwise: .eligible, regularAvailableAt: nil, minutes: 8),
                       .init(ok: false, reason: "Your regular peek is available."))
        XCTAssertEqual(Peek.bonusVerdict(otherwise: .eligible, regularAvailableAt: later, minutes: 8), .eligible)
        XCTAssertEqual(Peek.bonusVerdict(otherwise: .eligible, regularAvailableAt: later, minutes: 1),
                       .init(ok: false, reason: "Peeks are already at 1 minute."))
        let held = HallPassEligibility.Verdict(ok: false, reason: "Held by a lockdown.")
        XCTAssertEqual(Peek.bonusVerdict(otherwise: held, regularAvailableAt: later, minutes: 8), held)
    }

    func testBonusPeekLastsTheEffectiveLengthAddsItsCostAndLeavesTheRegularTimerAlone() throws {
        let storage = InMemoryKeyValueLedger()
        let ledger = LocalPassLedger(storage: storage, kind: .peek)
        let social = UUID()
        let candidates = [HallPassRequest.Candidate(id: social, name: "Social", verdict: .eligible)]
        let regular = try Peek.validate(groupID: social, terms: .standard, uses: [], active: [], candidates: candidates, startedAt: now)
        ledger.start(regular)
        let usesBefore = ledger.peekUses()
        let at = now.addingTimeInterval(20 * 60)
        let terms = PeekTerms(minutes: 8, intervalHours: 8, bonusPenaltyDays: 4)
        let bonus = try Peek.validateBonus(groupID: social, terms: terms, penaltyMinutes: 0, active: ledger.activePasses(),
                                           candidates: candidates, startedAt: at, deviceID: device)
        XCTAssertTrue(bonus.pass.bonus)
        XCTAssertEqual(bonus.pass.kind, .peek)
        XCTAssertEqual(bonus.pass.boundedEnd, at.addingTimeInterval(8 * 60))
        XCTAssertEqual(bonus.penalty, PeekPenalty(id: bonus.pass.id, startedAt: at, minutes: 2,
                                                  expiresAt: at.addingTimeInterval(4 * day), deviceID: device))
        ledger.start(bonus.pass)
        XCTAssertEqual(ledger.peekUses(), usesBefore, "No peek use recorded")
        XCTAssertEqual(Peek.availableAt(for: social, uses: ledger.peekUses(), intervalHours: 8, now: at),
                       now.addingTimeInterval(8 * 3_600), "Regular peek still comes back on its own schedule")
        XCTAssertTrue(try XCTUnwrap(ledger.active(id: bonus.pass.id)).bonus, "Survives storage")
    }

    func testBonusRefusedWhenItWouldGoUnderAMinuteOrAPeekIsRunning() throws {
        let social = UUID()
        let candidates = [HallPassRequest.Candidate(id: social, name: "Social", verdict: .eligible)]
        XCTAssertThrowsError(try Peek.validateBonus(groupID: social, terms: PeekTerms(minutes: 8, intervalHours: 8), penaltyMinutes: 7,
                                                    active: [], candidates: candidates, startedAt: now, deviceID: device)) {
            XCTAssertEqual(($0 as? HallPassRequest.Refusal)?.message, "Peeks are already at 1 minute.")
        }
        let running = LocalPass(kind: .peek, ruleIDs: [social], startedAt: now, endsAt: now.addingTimeInterval(300))
        XCTAssertThrowsError(try Peek.validateBonus(groupID: social, terms: .standard, penaltyMinutes: 0, active: [running],
                                                    candidates: candidates, startedAt: now.addingTimeInterval(60), deviceID: device))
        let refused = [HallPassRequest.Candidate(id: social, name: "Social", verdict: .init(ok: false, reason: "Your regular peek is available."))]
        XCTAssertThrowsError(try Peek.validateBonus(groupID: social, terms: .standard, penaltyMinutes: 0, active: [],
                                                    candidates: refused, startedAt: now, deviceID: device)) {
            XCTAssertEqual(($0 as? HallPassRequest.Refusal)?.message, "Social: Your regular peek is available.")
        }
        // Configured 30: lasts 30, costs 6.
        let big = try Peek.validateBonus(groupID: social, terms: PeekTerms(minutes: 30, intervalHours: 8), penaltyMinutes: 0,
                                         active: [], candidates: candidates, startedAt: now, deviceID: device)
        XCTAssertEqual(big.penalty.minutes, 6)
        XCTAssertEqual(big.pass.boundedEnd, now.addingTimeInterval(30 * 60))
    }

    func testRegularPeeksAlsoUseTheEffectiveLength() throws {
        let social = UUID()
        let pass = try Peek.validate(groupID: social, terms: .standard, uses: [], active: [],
                                     candidates: [.init(id: social, name: "Social", verdict: .eligible)],
                                     startedAt: now, penaltyMinutes: 3)
        XCTAssertEqual(pass.boundedEnd, now.addingTimeInterval(5 * 60))
        XCTAssertFalse(pass.bonus)
    }

    // MARK: Days setting

    func testShorterCostDurationWaitsFourDaysLongerAppliesAtOnce() throws {
        let start = CloudPeekSettings.standard
        XCTAssertEqual(start.effective(at: now).bonusPenaltyDays, 4)
        let longer = start.setting(PeekTerms(minutes: 8, intervalHours: 8, bonusPenaltyDays: 10), at: now)
        XCTAssertEqual(longer.effective(at: now).bonusPenaltyDays, 10)
        XCTAssertNil(longer.waiting(at: now))
        let shorter = longer.setting(PeekTerms(minutes: 8, intervalHours: 8, bonusPenaltyDays: 2), at: now)
        XCTAssertEqual(shorter.effective(at: now).bonusPenaltyDays, 10)
        XCTAssertEqual(shorter.waiting(at: now)?.value.bonusPenaltyDays, 2)
        XCTAssertEqual(shorter.effective(at: now.addingTimeInterval(4 * day - 1)).bonusPenaltyDays, 10)
        XCTAssertEqual(shorter.effective(at: now.addingTimeInterval(4 * day)).bonusPenaltyDays, 2)
        XCTAssertEqual(PeekTerms(minutes: 8, intervalHours: 8, bonusPenaltyDays: 99).bonusPenaltyDays, 14, "Clamped")
        // An older document without the field decodes to the default, and a
        // device that knew a longer value holds it for four days.
        let old = try JSONDecoder().decode(PeekTerms.self, from: Data(#"{"minutes":8,"intervalHours":8}"#.utf8))
        XCTAssertEqual(old.bonusPenaltyDays, 4)
        let resolved = CloudPeekSettings.resolve(incoming: CloudPeekSettings(current: old), lastKnown: longer, at: now)
        XCTAssertEqual(resolved?.effective(at: now).bonusPenaltyDays, 10)
        // Existing costs keep their recorded expiry whatever the setting does.
        var costs = PeekPenaltyLedger()
        costs.insert(penalty(2, days: 10), now: now)
        XCTAssertEqual(costs.unexpired(at: now).first?.expiresAt, now.addingTimeInterval(10 * day))
    }

    // MARK: Sync

    func testMergeIsAUnionByIDIdempotentAndNeverLowersARecord() {
        let a = penalty(2), b = penalty(1, started: now.addingTimeInterval(60))
        var left = PeekPenaltyLedger(records: [a], now: now)
        let right = PeekPenaltyLedger(records: [b], now: now)
        left.merge(right, now: now)
        XCTAssertEqual(Set(left.records.keys), [a.id, b.id])
        let again = left
        left.merge(right, now: now)
        left.merge(again, now: now)
        XCTAssertEqual(left, again, "Idempotent")
        var edited = a
        edited.minutes = 1
        edited.expiresAt = now.addingTimeInterval(60)
        left.insert(edited, now: now)
        XCTAssertEqual(left.records[a.id]?.minutes, 2, "A lowered copy never lowers it")
        XCTAssertEqual(left.records[a.id]?.expiresAt, a.expiresAt)
    }

    func testCorruptRecordsAreClampedNotDropped() {
        var huge = penalty(500, days: 365)
        huge.startedAt = now.addingTimeInterval(30 * day)
        huge.expiresAt = now.addingTimeInterval(400 * day)
        var zero = penalty(0)
        zero.minutes = -3
        let ledger = PeekPenaltyLedger(records: [huge, zero], now: now)
        let clampedHuge = ledger.records[huge.id]!
        XCTAssertEqual(clampedHuge.minutes, 30)
        XCTAssertEqual(clampedHuge.startedAt, now.addingTimeInterval(PeekPenalty.futureSkew))
        XCTAssertEqual(clampedHuge.expiresAt, now.addingTimeInterval(PeekPenalty.futureSkew + 14 * day))
        XCTAssertEqual(ledger.records[zero.id]?.minutes, 1, "Never under a minute")
        XCTAssertEqual(Peek.effectiveMinutes(configured: 30, penaltyMinutes: ledger.totalMinutes(at: now)), 1)
    }

    func testStoreUnionsCloudAndLocalCopyAndPrunesOnlyAfterExpiry() throws {
        let cloud = FakeCloud()
        let local = InMemoryKeyValueLedger()
        let store = ICloudPeekPenaltyStore(ledger: local, cloud: cloud)
        let mine = penalty(2)
        store.record(mine, at: now)
        let key = ICloudPeekPenaltyStore.recordPrefix + mine.id.uuidString
        XCTAssertNotNil(cloud.stored[key], "Published")
        // Another device's cost arrives through iCloud.
        let theirs = penalty(1, started: now.addingTimeInterval(60))
        cloud.stored[ICloudPeekPenaltyStore.recordPrefix + theirs.id.uuidString] = try JSONEncoder().encode(theirs)
        XCTAssertEqual(store.reconcile(at: now.addingTimeInterval(120)).totalMinutes(at: now.addingTimeInterval(120)), 3)
        // Deleting a key from iCloud does not remove it: the local copy writes it back.
        cloud.stored[key] = nil
        XCTAssertEqual(store.reconcile(at: now.addingTimeInterval(180)).totalMinutes(at: now.addingTimeInterval(180)), 3)
        XCTAssertNotNil(cloud.stored[key], "Written back")
        // Editing the iCloud copy down is undone too.
        var lowered = mine
        lowered.minutes = 1
        cloud.stored[key] = try JSONEncoder().encode(lowered)
        store.reconcile(at: now.addingTimeInterval(240))
        XCTAssertEqual(try JSONDecoder().decode(PeekPenalty.self, from: try XCTUnwrap(cloud.stored[key] as? Data)).minutes, 2)
        // Wiping the local copy: iCloud brings it back.
        local.removeObject(forKey: ICloudPeekPenaltyStore.localKey)
        XCTAssertEqual(store.reconcile(at: now.addingTimeInterval(300)).totalMinutes(at: now.addingTimeInterval(300)), 3)
        // Not pruned a second early (trusted time), gone after.
        let justBefore = mine.expiresAt.addingTimeInterval(-1)
        XCTAssertNotNil(store.reconcile(at: justBefore).records[mine.id])
        XCTAssertNotNil(cloud.stored[key])
        let after = theirs.expiresAt
        XCTAssertTrue(store.reconcile(at: after).records.isEmpty)
        XCTAssertNil(cloud.stored[key], "Expired keys removed")
    }

    func testWithdrawTakesBackACostWhosePeekNeverStarted() {
        let cloud = FakeCloud()
        let store = ICloudPeekPenaltyStore(ledger: InMemoryKeyValueLedger(), cloud: cloud)
        let cost = penalty(2)
        store.record(cost, at: now, publish: false)
        XCTAssertTrue(cloud.stored.isEmpty, "Not published before the peek starts")
        store.withdraw(cost.id, at: now)
        XCTAssertTrue(store.reconcile(at: now).records.isEmpty)
    }

    func testHistoryRecordsTheCostOnlyForABonusPeek() {
        let id = UUID()
        var pass = LocalPass(kind: .peek, ruleIDs: [id], startedAt: now, endsAt: now.addingTimeInterval(480), bonus: true)
        XCTAssertEqual(BypassEvent.hallPass(pass, names: [id: "Social"], bonusCostMinutes: 2).first?.bonusCostMinutes, 2)
        pass.bonus = false
        XCTAssertNil(BypassEvent.hallPass(pass, names: [id: "Social"], bonusCostMinutes: 2).first?.bonusCostMinutes)
    }
}

/// The one-off peek amnesty for the owner's testing (`peekAmnestyCutoff`):
/// uses and bonus-peek costs from before it never count and are pruned
/// everywhere; from it on, everything counts as always.
final class PeekAmnestyTests: XCTestCase {
    private let day: TimeInterval = 86_400
    private let group = UUID()
    private var before: Date { peekAmnestyCutoff.addingTimeInterval(-3_600) }
    private var after: Date { peekAmnestyCutoff.addingTimeInterval(60) }
    /// Shortly after the cutoff, while every pre-cutoff cost would still run.
    private var now: Date { peekAmnestyCutoff.addingTimeInterval(2 * 3_600) }

    private final class FakeCloud: LockdownCloudTransport {
        var stored: [String: Any] = [:]
        var values: [String: Any] { stored }
        func set(_ data: Data, forKey key: String) { stored[key] = data }
        func remove(_ key: String) { stored[key] = nil }
        func synchronize() {}
    }

    private func penalty(_ minutes: Int, started: Date) -> PeekPenalty {
        PeekPenalty(id: UUID(), startedAt: started, minutes: minutes, expiresAt: started.addingTimeInterval(4 * day), deviceID: UUID())
    }

    func testCutoffIsTheFixedInstant() {
        XCTAssertEqual(ISO8601DateFormatter().string(from: peekAmnestyCutoff), "2026-12-16T13:54:06Z")
    }

    func testPeekUsesBeforeTheCutoffNeverCountAndArePruned() throws {
        let storage = InMemoryKeyValueLedger()
        let other = UUID()
        let stored = [PeekUse(startedAt: before, ruleIDs: [group]), PeekUse(startedAt: after, ruleIDs: [other])]
        storage.set(try JSONEncoder().encode(stored), forKey: "peek.uses.v2")
        let ledger = LocalPassLedger(storage: storage, kind: .peek)
        XCTAssertEqual(ledger.peekUses(), [PeekUse(startedAt: after, ruleIDs: [other])], "Only the use at or after the cutoff counts")
        let kept = try JSONDecoder().decode([PeekUse].self, from: XCTUnwrap(storage.data(forKey: "peek.uses.v2")))
        XCTAssertEqual(kept, [PeekUse(startedAt: after, ruleIDs: [other])], "The earlier use is gone from the store")
        // At the cutoff exactly: kept.
        storage.set(try JSONEncoder().encode([PeekUse(startedAt: peekAmnestyCutoff, ruleIDs: [group])]), forKey: "peek.uses.v2")
        XCTAssertEqual(ledger.peekUses().count, 1)
    }

    func testLegacyPeekUsesBeforeTheCutoffNeverCount() throws {
        let storage = InMemoryKeyValueLedger()
        storage.set(try JSONEncoder().encode([before]), forKey: LocalPassLedger.legacyPeekUsesKey)
        XCTAssertTrue(LocalPassLedger(storage: storage, kind: .peek).peekUses().isEmpty)
        storage.set(try JSONEncoder().encode([before, after]), forKey: LocalPassLedger.legacyPeekUsesKey)
        XCTAssertEqual(LocalPassLedger(storage: storage, kind: .peek).uses(), [after])
    }

    func testARunningPeekIsNotEnded() throws {
        let storage = InMemoryKeyValueLedger()
        let ledger = LocalPassLedger(storage: storage, kind: .peek)
        let running = LocalPass(kind: .peek, ruleIDs: [group], startedAt: before, endsAt: now.addingTimeInterval(600))
        storage.set(try JSONEncoder().encode([running]), forKey: ledger.activeKey)
        XCTAssertEqual(ledger.activePasses().map(\.id), [running.id])
    }

    func testHallPassUsesAreUntouched() {
        let ledger = LocalPassLedger(storage: InMemoryKeyValueLedger(), kind: .hallPass)
        ledger.start(LocalPass(ruleIDs: [group], startedAt: before, endsAt: before.addingTimeInterval(600), reason: "x"))
        XCTAssertEqual(ledger.uses(), [before])
    }

    func testCostsBeforeTheCutoffNeverEnterALedger() {
        let old = penalty(1, started: before), new = penalty(2, started: after)
        let ledger = PeekPenaltyLedger(records: [old, new], now: now)
        XCTAssertNil(ledger.records[old.id])
        XCTAssertEqual(ledger.totalMinutes(at: now), 2)
        var merged = PeekPenaltyLedger(records: [new], now: now)
        merged.merge(PeekPenaltyLedger(records: [old], now: now), now: now)
        XCTAssertEqual(merged.records.count, 1)
    }

    func testICloudAndTheLocalCopyCannotBringOldCostsBack() throws {
        let cloud = FakeCloud(), local = InMemoryKeyValueLedger()
        let store = ICloudPeekPenaltyStore(ledger: local, cloud: cloud)
        // The owner's state: three costs before the cutoff, in iCloud and in
        // the protected copy, as an older build wrote them.
        let old = [penalty(1, started: before), penalty(1, started: before.addingTimeInterval(60)), penalty(1, started: before.addingTimeInterval(120))]
        for cost in old { cloud.stored[ICloudPeekPenaltyStore.recordPrefix + cost.id.uuidString] = try JSONEncoder().encode(cost) }
        local.set(try JSONEncoder().encode(old), forKey: ICloudPeekPenaltyStore.localKey)
        let reconciled = store.reconcile(at: now)
        XCTAssertTrue(reconciled.records.isEmpty)
        XCTAssertTrue(cloud.stored.isEmpty, "Old iCloud keys removed")
        XCTAssertEqual(try JSONDecoder().decode([PeekPenalty].self, from: XCTUnwrap(local.data(forKey: ICloudPeekPenaltyStore.localKey))), [])
        // An older device writes one back: still nothing.
        cloud.stored[ICloudPeekPenaltyStore.recordPrefix + old[0].id.uuidString] = try JSONEncoder().encode(old[0])
        XCTAssertTrue(store.reconcile(at: now).records.isEmpty)
        // Configured length again: 5 minutes, not 2.
        XCTAssertEqual(Peek.effectiveMinutes(configured: 5, penaltyMinutes: store.reconcile(at: now).totalMinutes(at: now)), 5)
        // A cost from after the cutoff counts and syncs as always.
        let fresh = penalty(1, started: after)
        store.record(fresh, at: now)
        XCTAssertNotNil(cloud.stored[ICloudPeekPenaltyStore.recordPrefix + fresh.id.uuidString])
        XCTAssertEqual(Peek.effectiveMinutes(configured: 5, penaltyMinutes: store.reconcile(at: now).totalMinutes(at: now)), 4)
    }
}

/// The one-off correction of a time between peeks over 8 hours set before
/// build 128 (`PeekIntervalCorrection`), through the real document store.
final class PeekIntervalCorrectionTests: XCTestCase {
    private let day: TimeInterval = 86_400
    private let start = Date(timeIntervalSince1970: 1_799_676_800)
    private let accident = CloudPeekSettings(current: PeekTerms(minutes: 5, intervalHours: 23, bonusPenaltyDays: 6))
    private let fixed = CloudPeekSettings(current: PeekTerms(minutes: 5, intervalHours: 8, bonusPenaltyDays: 6))

    /// iCloud's key-value store as one dictionary every device shares.
    private final class FakeICloud: NSUbiquitousKeyValueStore {
        var stored: [String: Data] = [:]
        override func data(forKey aKey: String) -> Data? { stored[aKey] }
        override func set(_ aData: Data?, forKey aKey: String) { stored[aKey] = aData }
        override func synchronize() -> Bool { true }
    }

    /// One device: its protected storage, and either build.
    private final class Device {
        let ledger = InMemoryKeyValueLedger()
        let cloud: FakeICloud
        var now: Date
        init(_ cloud: FakeICloud, now: Date, lastSeen: CloudPeekSettings? = nil) throws {
            self.cloud = cloud
            self.now = now
            if let lastSeen { ledger.set(try JSONEncoder().encode(lastSeen), forKey: LocalPassSettingsRetention.peekKey) }
        }

        var store: ICloudPreferencesStore {
            let store = ICloudPreferencesStore(store: cloud)
            store.peekResolver = PeekIntervalCorrection.resolver(defaults: ledger, now: { self.now })
            return store
        }
        func peeks() throws -> CloudPeekSettings { try store.load().effectivePeeks }
        func hours() throws -> Int { try peeks().effective(at: now).intervalHours }
        func choose(hours: Int) throws {
            var document = try store.load()
            let terms = document.effectivePeeks.effective(at: now)
            document.peeks = document.effectivePeeks.setting(
                PeekTerms(minutes: terms.minutes, intervalHours: hours, bonusPenaltyDays: terms.bonusPenaltyDays), at: now)
            try store.save(document)
        }

        /// What build 127 does on a load and save: its own resolver and key,
        /// and no field it does not know.
        func saveFromBuild127(_ change: (CloudPeekSettings) -> CloudPeekSettings = { $0 }) throws {
            let resolve: (CloudPeekSettings?) -> CloudPeekSettings? = LocalPassSettingsRetention.resolver(
                key: LocalPassSettingsRetention.peekKey, defaults: ledger, now: { self.now })
            let data = try XCTUnwrap(cloud.stored[ICloudPreferencesStore.documentKey])
            var document = try JSONDecoder().decode(CloudPreferencesDocument.self, from: data)
            document.peeks = resolve(resolve(document.peeks).map(change))
            document.peekIntervalCorrected = nil
            cloud.stored[ICloudPreferencesStore.documentKey] = try JSONEncoder().encode(document)
        }
    }

    private func cloud(_ peeks: CloudPeekSettings?) throws -> FakeICloud {
        let cloud = FakeICloud()
        cloud.stored[ICloudPreferencesStore.documentKey] = try JSONEncoder().encode(CloudPreferencesDocument(peeks: peeks))
        return cloud
    }

    func testTwentyThreeHoursBecomesEightAtOnceWithLengthAndBonusDaysUntouched() throws {
        let device = try Device(cloud(accident), now: start, lastSeen: accident)
        XCTAssertEqual(try device.peeks(), fixed)
        // Also when only the document, or only the device, still holds it.
        XCTAssertEqual(try Device(cloud(accident), now: start).peeks(), fixed)
        XCTAssertEqual(try Device(cloud(nil), now: start, lastSeen: accident).peeks(), fixed)
    }

    func testEightHoursOrLessIsUntouched() throws {
        for hours in [1, 6, 8] {
            let settings = CloudPeekSettings(current: PeekTerms(minutes: 5, intervalHours: hours, bonusPenaltyDays: 6))
            XCTAssertEqual(try Device(cloud(settings), now: start, lastSeen: settings).peeks(), settings)
        }
    }

    func testItAppliesOnceThenTighteningSticksAndLooseningWaitsFourDays() throws {
        let device = try Device(cloud(accident), now: start, lastSeen: accident)
        XCTAssertEqual(try device.hours(), 8)
        try device.choose(hours: 23)
        XCTAssertEqual(try device.hours(), 23)
        device.now = start.addingTimeInterval(60)
        XCTAssertEqual(try device.hours(), 23)
        try device.choose(hours: 8)
        let asked = device.now
        XCTAssertEqual(try device.peeks().waiting(at: asked)?.effectiveAt, asked.addingTimeInterval(4 * day))
        device.now = asked.addingTimeInterval(4 * day - 1)
        XCTAssertEqual(try device.hours(), 23)
        device.now = asked.addingTimeInterval(4 * day)
        XCTAssertEqual(try device.hours(), 8)
    }

    func testAWaitingChangeFromBeforeIsSettled() throws {
        func corrected(waitingFor terms: PeekTerms) throws -> CloudPeekSettings {
            let old = CloudPeekSettings(current: accident.current, pending: .init(value: terms, effectiveAt: start.addingTimeInterval(day)))
            return try Device(cloud(old), now: start, lastSeen: old).peeks()
        }
        // The change back to 8 has nothing left to do; a longer gap never waits.
        XCTAssertEqual(try corrected(waitingFor: PeekTerms(minutes: 5, intervalHours: 8, bonusPenaltyDays: 6)), fixed)
        XCTAssertEqual(try corrected(waitingFor: PeekTerms(minutes: 5, intervalHours: 12, bonusPenaltyDays: 6)), fixed)
        // A shorter gap and a longer peek keep their date.
        let shorter = try corrected(waitingFor: PeekTerms(minutes: 5, intervalHours: 4, bonusPenaltyDays: 6))
        XCTAssertEqual(shorter.current, fixed.current)
        XCTAssertEqual(shorter.pending, .init(value: PeekTerms(minutes: 5, intervalHours: 4, bonusPenaltyDays: 6), effectiveAt: start.addingTimeInterval(day)))
        let longer = try corrected(waitingFor: PeekTerms(minutes: 10, intervalHours: 23, bonusPenaltyDays: 6))
        XCTAssertEqual(longer.current, fixed.current)
        XCTAssertEqual(longer.pending, .init(value: PeekTerms(minutes: 10, intervalHours: 8, bonusPenaltyDays: 6), effectiveAt: start.addingTimeInterval(day)))
    }

    func testTwoDevicesConvergeThroughAnOldBuildSavingItBack() throws {
        let shared = try cloud(accident)
        let phone = try Device(shared, now: start, lastSeen: accident)
        let mac = try Device(shared, now: start, lastSeen: accident)
        let old = try Device(shared, now: start, lastSeen: accident)
        XCTAssertEqual(try phone.hours(), 8)
        try phone.store.save(phone.store.load())
        XCTAssertEqual(try mac.peeks(), fixed)
        // Build 127 holds the 8 hours for four days and writes 23 back.
        try old.saveFromBuild127()
        let written = try JSONDecoder().decode(CloudPreferencesDocument.self, from: XCTUnwrap(shared.stored[ICloudPreferencesStore.documentKey]))
        XCTAssertEqual(written.peeks?.current.intervalHours, 23)
        XCTAssertEqual(try phone.peeks(), fixed)
        XCTAssertEqual(try mac.peeks(), fixed)
        try mac.store.save(mac.store.load())
        XCTAssertEqual(try phone.peeks(), fixed)
        // Updated later, the old device agrees at once.
        XCTAssertEqual(try old.peeks(), fixed)
    }

    func testALaterLongerIntervalSurvivesOldBuildsReinstallsAndClocks() throws {
        let shared = try cloud(accident)
        let phone = try Device(shared, now: start, lastSeen: accident)
        let old = try Device(shared, now: start, lastSeen: accident)
        try phone.choose(hours: 23)
        // An old build re-saves it, which drops the document's mark.
        try old.saveFromBuild127()
        XCTAssertNil(try JSONDecoder().decode(CloudPreferencesDocument.self, from: XCTUnwrap(shared.stored[ICloudPreferencesStore.documentKey])).peekIntervalCorrected)
        XCTAssertEqual(try phone.hours(), 23)
        // Reinstalled (nothing kept on the device), at any clock: the iCloud record answers.
        for now in [start.addingTimeInterval(-365 * day), start, start.addingTimeInterval(365 * day)] {
            XCTAssertEqual(try Device(shared, now: now).hours(), 23)
        }
        // The old device updating for the first time gets 23 too, not 8.
        XCTAssertEqual(try old.hours(), 23)
        // Downgrade on the same device, save, and update again.
        try phone.saveFromBuild127()
        XCTAssertEqual(try phone.hours(), 23)
        // The device's own copy holds even if the record is gone.
        try phone.saveFromBuild127()
        shared.stored[PeekIntervalCorrection.recordKey] = nil
        XCTAssertEqual(try phone.hours(), 23)
    }

    func testPublishingTheAppDefaultDoesNotCarryTheOldIntervalThrough() throws {
        let shared = try cloud(accident)
        let phone = try Device(shared, now: start, lastSeen: accident)
        let store = phone.store
        store.appDefaultResolver = CloudAppDefaultRetention.resolver(
            defaults: phone.ledger, local: { CloudRuleLockdownPreference(severity: "passageOnly") })
        try store.publishAppDefaultPolicyIfNeeded()
        let written = try JSONDecoder().decode(CloudPreferencesDocument.self, from: XCTUnwrap(shared.stored[ICloudPreferencesStore.documentKey]))
        XCTAssertEqual(written.peeks, fixed)
        XCTAssertEqual(written.peekIntervalCorrected, true)
    }

    // MARK: Peek downtime through the store

    private let nights = [PeekDowntimeWindow(days: [2, 3, 4, 5, 6], start: 22 * 60, end: 7 * 60)]

    /// What a build before downtime writes: the same document with no
    /// `downtime` key anywhere in the peek settings.
    private func stripDowntime(_ cloud: FakeICloud) throws {
        func strip(_ value: Any) -> Any {
            if var object = value as? [String: Any] {
                object.removeValue(forKey: "downtime")
                return object.mapValues(strip)
            }
            return value
        }
        let data = try XCTUnwrap(cloud.stored[ICloudPreferencesStore.documentKey])
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        document["peeks"] = strip(try XCTUnwrap(document["peeks"]))
        cloud.stored[ICloudPreferencesStore.documentKey] = try JSONSerialization.data(withJSONObject: document)
    }
    private func choose(_ device: Device, downtime: [PeekDowntimeWindow]) throws {
        var document = try device.store.load()
        let terms = document.effectivePeeks.effective(at: device.now)
        document.peeks = document.effectivePeeks.setting(
            PeekTerms(minutes: terms.minutes, intervalHours: terms.intervalHours,
                      bonusPenaltyDays: terms.bonusPenaltyDays, downtime: downtime), at: device.now)
        try device.store.save(document)
    }

    func testDowntimeSyncsAndAnOldBuildSavingItBackCannotEraseIt() throws {
        let shared = try cloud(fixed)
        let phone = try Device(shared, now: start, lastSeen: fixed), mac = try Device(shared, now: start, lastSeen: fixed)
        try choose(phone, downtime: nights)
        XCTAssertEqual(try mac.peeks().effective(at: start).effectiveDowntime, nights, "Synced, in force at once")
        _ = try phone.peeks()
        // A build before downtime loads and saves: the key is gone from iCloud.
        try stripDowntime(shared)
        XCTAssertEqual(try phone.peeks().effective(at: start).effectiveDowntime, nights)
        XCTAssertEqual(try mac.peeks().effective(at: start).effectiveDowntime, nights)
        // The next save from a current build writes it back.
        try phone.choose(hours: 8)
        let written = try JSONDecoder().decode(CloudPreferencesDocument.self,
                                               from: XCTUnwrap(shared.stored[ICloudPreferencesStore.documentKey]))
        XCTAssertEqual(written.peeks?.current.effectiveDowntime, nights)
    }

    func testRemovingDowntimeWaitsFourDaysOnEveryDeviceEvenThroughAnOldBuild() throws {
        let shared = try cloud(fixed)
        let phone = try Device(shared, now: start, lastSeen: fixed), mac = try Device(shared, now: start, lastSeen: fixed)
        try choose(phone, downtime: nights)
        _ = try mac.peeks()
        let later = start.addingTimeInterval(day)
        phone.now = later; mac.now = later
        try choose(phone, downtime: [])
        XCTAssertEqual(try mac.peeks().effective(at: later).effectiveDowntime, nights, "Still in force")
        XCTAssertEqual(try mac.peeks().waiting(at: later)?.effectiveAt, later.addingTimeInterval(4 * day))
        try stripDowntime(shared)
        XCTAssertEqual(try mac.peeks().effective(at: later).effectiveDowntime, nights, "An old build cannot hurry it")
        XCTAssertEqual(try mac.peeks().waiting(at: later)?.effectiveAt, later.addingTimeInterval(4 * day))
        let before = later.addingTimeInterval(4 * day - 1), after = later.addingTimeInterval(4 * day)
        mac.now = before
        XCTAssertEqual(try mac.peeks().effective(at: before).effectiveDowntime, nights)
        mac.now = after
        XCTAssertEqual(try mac.peeks().effective(at: after).effectiveDowntime, [])
    }
}

/// Peek downtime: hours in which a regular peek cannot be started.
final class PeekDowntimeTests: XCTestCase {
    private let day: TimeInterval = 86_400
    private let newYork = TimeZone(identifier: "America/New_York")!
    private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
    /// Friday night into Saturday morning.
    private let friday = [PeekDowntimeWindow(days: [6], start: 22 * 60, end: 7 * 60)]

    /// A local time in the week of Sunday 3 January 2027 (`weekday` 1 = Sunday).
    private func at(_ weekday: Int, _ hour: Int, _ minute: Int = 0, in zone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2027, month: 1, day: 2 + weekday, hour: hour, minute: minute))!
    }
    private func active(_ windows: [PeekDowntimeWindow], _ date: Date, _ zone: TimeZone) -> Bool {
        PeekDowntime.isActive(windows, readings: [.init(date: date, zone: zone)])
    }

    // MARK: Coverage

    func testAWindowCrossesMidnightIntoTheNextDayOnlyFromItsOwnDays() {
        XCTAssertFalse(active(friday, at(6, 21, 59, in: newYork), newYork))
        XCTAssertTrue(active(friday, at(6, 22, in: newYork), newYork))
        XCTAssertTrue(active(friday, at(7, 6, 59, in: newYork), newYork), "Saturday morning belongs to Friday's window")
        XCTAssertFalse(active(friday, at(7, 7, in: newYork), newYork), "The end is exclusive")
        XCTAssertFalse(active(friday, at(7, 23, in: newYork), newYork), "Saturday night is not a chosen day")
        XCTAssertFalse(active(friday, at(6, 6, in: newYork), newYork), "Friday morning would be Thursday's window")
        XCTAssertFalse(active(friday, at(5, 23, in: newYork), newYork))
    }

    func testSaturdayNightWrapsIntoSundayAndEqualTimesAreTwentyFourHours() {
        let saturday = [PeekDowntimeWindow(days: [7], start: 23 * 60, end: 60)]
        XCTAssertTrue(active(saturday, at(1, 0, 30, in: newYork), newYork), "Wraps around the end of the week")
        XCTAssertFalse(active(saturday, at(1, 1, in: newYork), newYork))
        XCTAssertEqual(PeekDowntime.coverage(saturday).count, 120)
        let monday = [PeekDowntimeWindow(days: [2], start: 9 * 60, end: 9 * 60)]
        XCTAssertEqual(PeekDowntime.coverage(monday).count, 1_440)
        XCTAssertTrue(active(monday, at(3, 8, 59, in: newYork), newYork))
        XCTAssertFalse(active(monday, at(3, 9, in: newYork), newYork))
        XCTAssertEqual(PeekDowntime.coverage([.wholeWeek]).count, PeekDowntime.minutesPerWeek)
        XCTAssertFalse(active([], at(6, 23, in: newYork), newYork), "Empty by default: never in downtime")
    }

    func testItNamesWhenDowntimeEnds() {
        let now = at(6, 23, in: newYork)
        XCTAssertEqual(PeekDowntime.activeUntil(friday, readings: [.init(date: now, zone: newYork)], reference: now),
                       at(7, 7, in: newYork))
        XCTAssertNil(PeekDowntime.activeUntil(friday, readings: [.init(date: at(7, 8, in: newYork), zone: newYork)], reference: now))
        XCTAssertEqual(PeekDowntime.refusal(until: now) { _ in "7:00 AM" }, "Peek downtime until 7:00 AM.")
        let all = PeekDowntime.activeUntil([.wholeWeek], readings: [.init(date: now, zone: newYork)], reference: now)
        XCTAssertEqual(all, now.addingTimeInterval(7 * day), "A week that is all downtime is capped, not endless")
    }

    // MARK: Clocks and time zones

    func testEitherClockInsideDowntimeKeepsItOn() {
        let inside = at(6, 23, in: newYork), outside = at(7, 9, in: newYork)
        // The wall clock was moved past the end; trusted time has not moved.
        XCTAssertTrue(PeekDowntime.isActive(friday, readings: [.init(date: outside, zone: newYork), .init(date: inside, zone: newYork)]))
        // The wall clock was moved back out of it; same answer.
        XCTAssertTrue(PeekDowntime.isActive(friday, readings: [.init(date: inside, zone: newYork), .init(date: outside, zone: newYork)]))
        XCTAssertFalse(PeekDowntime.isActive(friday, readings: [.init(date: outside, zone: newYork), .init(date: outside, zone: newYork)]))
        // It ends only when it has ended by both.
        let until = PeekDowntime.activeUntil(friday, readings: [.init(date: at(7, 6, in: newYork), zone: newYork),
                                                               .init(date: inside, zone: newYork)], reference: inside)
        XCTAssertEqual(until, at(7, 7, in: newYork))
    }

    func testChangingTheTimeZoneDoesNotOpenRegularPeeksForFourDays() {
        let ledger = InMemoryKeyValueLedger()
        let zones = PeekDowntimeZones(storage: ledger)
        let home = at(6, 22, 30, in: newYork) // 7:30 PM in Los Angeles: outside the window there
        XCTAssertEqual(zones.observe(newYork, at: home), [newYork])
        let judged = zones.observe(losAngeles, at: home.addingTimeInterval(60))
        XCTAssertEqual(judged.first, losAngeles)
        XCTAssertEqual(Set(judged), [newYork, losAngeles], "The zone just left still counts")
        XCTAssertFalse(active(friday, home, losAngeles))
        XCTAssertTrue(PeekDowntime.isActive(friday, readings: judged.map { .init(date: home, zone: $0) }))
        // Los Angeles' own Friday night counts as well: both local times apply.
        let west = at(6, 23, in: losAngeles) // 2 AM Saturday in New York: inside there too
        XCTAssertTrue(PeekDowntime.isActive(friday, readings: judged.map { .init(date: west, zone: $0) }))
        let lateWest = at(7, 6, in: losAngeles) // 9 AM in New York
        XCTAssertTrue(PeekDowntime.isActive(friday, readings: judged.map { .init(date: lateWest, zone: $0) }))
        // Not seen for four days: forgotten, to the second.
        XCTAssertEqual(Set(zones.observe(losAngeles, at: home.addingTimeInterval(4 * day - 1))), [newYork, losAngeles])
        XCTAssertEqual(zones.observe(losAngeles, at: home.addingTimeInterval(4 * day)), [losAngeles])
    }

    func testSwitchingThroughManyZonesNeverEvictsTheOneInDowntime() {
        let zones = PeekDowntimeZones(storage: InMemoryKeyValueLedger())
        let home = at(6, 23, in: newYork)
        zones.observe(newYork, at: home)
        var judged: [TimeZone] = []
        for (index, name) in TimeZone.knownTimeZoneIdentifiers.enumerated() {
            judged = zones.observe(TimeZone(identifier: name)!, at: home.addingTimeInterval(Double(index)))
        }
        XCTAssertLessThan(judged.count, 60)
        XCTAssertTrue(judged.contains { $0.secondsFromGMT(for: home) == newYork.secondsFromGMT(for: home) })
        XCTAssertTrue(PeekDowntime.isActive(friday, readings: judged.map { .init(date: home, zone: $0) }))
    }

    func testDowntimeEndIsRightAcrossAClockChange() {
        // 2027-03-14, 2:00 AM: New York's clocks go forward.
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = newYork
        let night = [PeekDowntimeWindow(days: [7], start: 22 * 60, end: 7 * 60)]
        let before = calendar.date(from: DateComponents(year: 2027, month: 3, day: 13, hour: 23))!
        XCTAssertEqual(PeekDowntime.activeUntil(night, readings: [.init(date: before, zone: newYork)], reference: before),
                       calendar.date(from: DateComponents(year: 2027, month: 3, day: 14, hour: 7)))
        for end in [120, 150, 180] { // 2:00 and 2:30 do not exist that night
            XCTAssertEqual(PeekDowntime.activeUntil([PeekDowntimeWindow(days: [7], start: 22 * 60, end: end)],
                                                    readings: [.init(date: before, zone: newYork)], reference: before),
                           calendar.date(from: DateComponents(year: 2027, month: 3, day: 14, hour: 3)), "\(end)")
        }
        let autumn = calendar.date(from: DateComponents(year: 2027, month: 11, day: 6, hour: 23))!
        XCTAssertEqual(PeekDowntime.activeUntil(night, readings: [.init(date: autumn, zone: newYork)], reference: autumn),
                       calendar.date(from: DateComponents(year: 2027, month: 11, day: 7, hour: 7)))
    }

    func testMovingTheClockBackDoesNotForgetAZone() {
        let ledger = InMemoryKeyValueLedger()
        let zones = PeekDowntimeZones(storage: ledger)
        let home = at(6, 22, 30, in: newYork)
        zones.observe(newYork, at: home)
        XCTAssertEqual(Set(zones.observe(losAngeles, at: home.addingTimeInterval(-30 * day))), [newYork, losAngeles])
        // Unreadable storage reads as nothing seen; the current zone always counts.
        ledger.set(Data("nonsense".utf8), forKey: PeekDowntimeZones.key)
        XCTAssertEqual(zones.observe(losAngeles, at: home), [losAngeles])
    }

    // MARK: Tightening and loosening

    private let start = Date(timeIntervalSince1970: 1_799_676_800)
    private func terms(_ windows: [PeekDowntimeWindow]) -> PeekTerms {
        PeekTerms(minutes: 5, intervalHours: 8, bonusPenaltyDays: 4, downtime: windows)
    }

    func testAddingOrWideningAppliesAtOnce() {
        var settings = CloudPeekSettings(current: terms([])).setting(terms(friday), at: start)
        XCTAssertEqual(settings.current.effectiveDowntime, friday)
        XCTAssertNil(settings.pending)
        let wider = [PeekDowntimeWindow(days: [6, 7], start: 21 * 60, end: 8 * 60)]
        settings = settings.setting(terms(wider), at: start)
        XCTAssertEqual(settings.current.effectiveDowntime, wider)
        XCTAssertNil(settings.pending)
        // The same coverage written differently is no change at all.
        let split = [PeekDowntimeWindow(days: [6, 7], start: 21 * 60, end: 0), PeekDowntimeWindow(days: [7, 1], start: 0, end: 8 * 60)]
        XCTAssertNil(settings.setting(terms(split), at: start).pending)
    }

    func testRemovingOrShrinkingWaitsFourDays() {
        let settings = CloudPeekSettings(current: terms(friday))
        let shorter = [PeekDowntimeWindow(days: [6], start: 23 * 60, end: 7 * 60)]
        for requested in [[], shorter] {
            let next = settings.setting(terms(requested), at: start)
            XCTAssertEqual(next.current.effectiveDowntime, friday, "Still in force")
            XCTAssertEqual(next.pending?.value.effectiveDowntime, requested)
            XCTAssertEqual(next.pending?.effectiveAt, start.addingTimeInterval(4 * day))
            XCTAssertEqual(next.effective(at: start.addingTimeInterval(4 * day - 1)).effectiveDowntime, friday)
            XCTAssertEqual(next.effective(at: start.addingTimeInterval(4 * day)).effectiveDowntime, requested)
        }
    }

    func testAMixedChangeAddsNowAndRemovesLater() {
        let monday = [PeekDowntimeWindow(days: [2], start: 9 * 60, end: 17 * 60)]
        let next = CloudPeekSettings(current: terms(friday)).setting(terms(monday), at: start)
        let now = PeekDowntime.coverage(next.current.effectiveDowntime)
        XCTAssertEqual(now, PeekDowntime.coverage(friday).union(PeekDowntime.coverage(monday)), "Both apply for now")
        XCTAssertEqual(next.pending?.value.effectiveDowntime, monday)
        XCTAssertEqual(next.pending?.effectiveAt, start.addingTimeInterval(4 * day))
        XCTAssertEqual(PeekDowntime.coverage(next.effective(at: start.addingTimeInterval(4 * day)).effectiveDowntime),
                       PeekDowntime.coverage(monday))
        // Downtime tightening does not carry a loosening of something else.
        let both = CloudPeekSettings(current: terms([])).setting(
            PeekTerms(minutes: 9, intervalHours: 8, bonusPenaltyDays: 4, downtime: friday), at: start)
        XCTAssertEqual(both.current.effectiveDowntime, friday)
        XCTAssertEqual(both.current.minutes, 5)
        XCTAssertEqual(both.pending?.value.minutes, 9)
    }

    // MARK: Stored and requested values

    func testStoredValuesAreReadTowardTheStricterSide() throws {
        func decode(_ json: String) throws -> PeekTerms { try JSONDecoder().decode(PeekTerms.self, from: Data(json.utf8)) }
        let old = try decode(#"{"minutes":5,"intervalHours":8,"bonusPenaltyDays":4}"#)
        XCTAssertNil(old.downtime, "A build before downtime says nothing about it")
        XCTAssertEqual(old, terms([]))
        XCTAssertEqual(try decode(#"{"minutes":5,"intervalHours":8,"downtime":"x"}"#).effectiveDowntime, [.wholeWeek])
        let damaged = try decode(#"{"minutes":5,"intervalHours":8,"downtime":[{"days":"x","start":60,"end":120},{"days":[2]}]}"#)
        XCTAssertEqual(damaged.effectiveDowntime, [PeekDowntimeWindow(days: Array(1...7), start: 60, end: 120),
                                                   PeekDowntimeWindow(days: [2], start: 0, end: 0)])
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(terms([]))) as? [String: Any]
        XCTAssertNotNil(written?["downtime"], "Always written, so none is said in so many words")
        XCTAssertEqual(try JSONDecoder().decode(PeekTerms.self, from: JSONEncoder().encode(terms(friday))).downtime, friday)
    }

    func testWhatAScreenSendsIsCheckedInFull() throws {
        XCTAssertEqual(try PeekDowntime.requested([["days": [6], "start": 1_320, "end": 420]]), friday)
        XCTAssertEqual(try PeekDowntime.requested([[String: Any]]()), [])
        let bad: [Any?] = [nil, "x", [["days": [], "start": 0, "end": 60]], [["days": [8], "start": 0, "end": 60]],
                           [["days": [2, 2], "start": 0, "end": 60]], [["days": [2], "start": -1, "end": 60]],
                           [["days": [2], "start": 0, "end": 1_440]], [["days": [2], "start": 0]],
                           Array(repeating: ["days": [2], "start": 0, "end": 60] as [String: Any], count: 17)]
        for value in bad {
            XCTAssertThrowsError(try PeekDowntime.requested(value), "\(String(describing: value))")
        }
    }

    // MARK: Peeks during downtime

    private let device = UUID()

    func testARegularPeekIsRefusedOnEveryGroupDuringDowntime() throws {
        let social = UUID(), until = start.addingTimeInterval(3_600)
        let candidates = [HallPassRequest.Candidate(id: social, name: "Social", verdict: .eligible)]
        XCTAssertNoThrow(try Peek.validate(groupID: social, terms: .standard, uses: [], active: [], candidates: candidates, startedAt: start))
        XCTAssertThrowsError(try Peek.validate(groupID: social, terms: .standard, uses: [], active: [], candidates: candidates,
                                               startedAt: start, downtimeUntil: until, format: { _ in "7:00 AM" })) {
            XCTAssertEqual(($0 as? HallPassRequest.Refusal)?.message, "Peek downtime until 7:00 AM.")
        }
    }

    func testABonusPeekIsOfferedDuringDowntimeEvenWithTheRegularOneUnusedAtItsUsualCost() throws {
        XCTAssertEqual(Peek.bonusVerdict(otherwise: .eligible, regularAvailableAt: nil, minutes: 8, inDowntime: true), .eligible)
        XCTAssertEqual(Peek.bonusVerdict(otherwise: .eligible, regularAvailableAt: nil, minutes: 8, inDowntime: false),
                       .init(ok: false, reason: "Your regular peek is available."), "Outside downtime: as before")
        XCTAssertEqual(Peek.bonusVerdict(otherwise: .eligible, regularAvailableAt: nil, minutes: 1, inDowntime: true),
                       .init(ok: false, reason: "Peeks are already at 1 minute."), "Its other rules still apply")
        let held = HallPassEligibility.Verdict(ok: false, reason: "Held by a lockdown.")
        XCTAssertEqual(Peek.bonusVerdict(otherwise: held, regularAvailableAt: nil, minutes: 8, inDowntime: true), held)
        let social = UUID()
        let terms = PeekTerms(minutes: 8, intervalHours: 8, bonusPenaltyDays: 4, downtime: friday)
        let bonus = try Peek.validateBonus(groupID: social, terms: terms, penaltyMinutes: 0, active: [],
            candidates: [.init(id: social, name: "Social", verdict: .eligible)], startedAt: start, deviceID: device)
        XCTAssertEqual(bonus.penalty.minutes, Peek.bonusCost(minutes: 8))
        XCTAssertEqual(bonus.penalty.minutes, 2, "ceil(8 / 5), downtime or not")
        XCTAssertEqual(bonus.penalty.expiresAt, start.addingTimeInterval(4 * day))
        XCTAssertEqual(bonus.pass.boundedEnd, start.addingTimeInterval(8 * 60))
    }

    func testARunningRegularPeekRunsToItsEnd() throws {
        let storage = InMemoryKeyValueLedger()
        let ledger = LocalPassLedger(storage: storage, kind: .peek)
        let social = UUID()
        let pass = try Peek.validate(groupID: social, terms: .standard, uses: [], active: [],
            candidates: [.init(id: social, name: "Social", verdict: .eligible)], startedAt: start)
        ledger.start(pass)
        // Downtime is asked only when a peek starts; nothing ends one.
        XCTAssertEqual(ledger.activePasses().map(\.id), [pass.id])
        XCTAssertEqual(ledger.activePasses().first?.boundedEnd, pass.boundedEnd)
    }
}
