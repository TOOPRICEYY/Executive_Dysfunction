import { test } from "node:test";
import assert from "node:assert/strict";
import {
  isChallenge,
  isPeekDowntime,
  isSnapshot,
  peekDowntimePassageWords,
} from "../src/contract.ts";
import type {
  Challenge,
  Group,
  PeekDowntimeWindow,
  Reply,
  Snapshot,
} from "../src/contract.ts";
import { createPreviewAdapter, previewSnapshot } from "../src/preview.ts";
import {
  bonusPassageText,
  downtimeChange,
  downtimeCoverage,
  downtimeCovers,
  downtimeDaysText,
  downtimeEnd,
  downtimePendingText,
  downtimeProblem,
  downtimeText,
  downtimeUntilText,
  downtimeWindowLength,
  downtimeWindowNote,
  downtimeWindowText,
  inDowntime,
} from "../src/downtime.ts";
import { bonusPeekHint, peekStricterConfirmation } from "../src/peek.ts";
import {
  addableChoices,
  alsoOpenChoices,
  challengeBatchText,
  combinedChallenge,
  combinedChallengeText,
  joinNames,
  openAccess,
  requirementText,
  sharedDurations,
} from "../src/batch-access.ts";

const weeknights: PeekDowntimeWindow = {
  days: [2, 3, 4, 5, 6],
  start: 22 * 60,
  end: 7 * 60,
};
const total = (windows: PeekDowntimeWindow[]) =>
  downtimeCoverage(windows).reduce((a, b) => a + b, 0);
// Times are written the way this machine's locale writes them.
const at = (minutes: number) =>
  new Date(2001, 0, 1, 0, minutes).toLocaleTimeString([], {
    hour: "numeric",
    minute: "2-digit",
  });

test("coverage: a window crossing midnight runs into the next day, and Saturday wraps to Sunday", () => {
  assert.equal(downtimeWindowLength(weeknights), 9 * 60);
  assert.equal(total([weeknights]), 5 * 9 * 60);
  const c = downtimeCoverage([weeknights]);
  // Monday (day 2) 22:00 is covered; Monday 21:59 is not.
  assert.equal(c[1440 + 22 * 60], 1);
  assert.equal(c[1440 + 22 * 60 - 1], 0);
  // Saturday 06:59 is Friday's night; Saturday 07:00 is open.
  assert.equal(c[6 * 1440 + 7 * 60 - 1], 1);
  assert.equal(c[6 * 1440 + 7 * 60], 0);
  // Saturday night wraps to Sunday morning.
  const sat = downtimeCoverage([{ days: [7], start: 23 * 60, end: 60 }]);
  assert.equal(sat[6 * 1440 + 23 * 60], 1);
  assert.equal(sat[30], 1);
  assert.equal(sat[60], 0);
});
test("coverage: equal start and end is 24 hours; overlapping windows count once", () => {
  assert.equal(downtimeWindowLength({ start: 600, end: 600 }), 1440);
  assert.equal(total([{ days: [1], start: 600, end: 600 }]), 1440);
  assert.equal(
    total([
      { days: [2], start: 60, end: 180 },
      { days: [2], start: 120, end: 240 },
    ]),
    180,
  );
  assert.equal(total([]), 0);
});
test("superset: the same hours written differently cover each other", () => {
  const split: PeekDowntimeWindow[] = [
    { days: [2, 3, 4, 5, 6], start: 22 * 60, end: 0 },
    { days: [3, 4, 5, 6, 7], start: 0, end: 7 * 60 },
  ];
  assert.ok(downtimeCovers(split, [weeknights]));
  assert.ok(downtimeCovers([weeknights], split));
  assert.ok(downtimeCovers([weeknights], []));
  assert.ok(!downtimeCovers([], [weeknights]));
  const wider = [{ ...weeknights, start: 21 * 60 }];
  assert.ok(downtimeCovers(wider, [weeknights]));
  assert.ok(!downtimeCovers([weeknights], wider));
});
test("change: adding, removing and a mixed change are told apart", () => {
  const weekend: PeekDowntimeWindow = { days: [1, 7], start: 600, end: 720 };
  assert.deepEqual(downtimeChange([weeknights], [weeknights]), {
    adds: false,
    removes: false,
    added: [],
  });
  const add = downtimeChange([weeknights], [weeknights, weekend]);
  assert.deepEqual([add.adds, add.removes, add.added], [true, false, [weekend]]);
  const remove = downtimeChange([weeknights, weekend], [weeknights]);
  assert.deepEqual([remove.adds, remove.removes], [false, true]);
  const shrink = downtimeChange([weeknights], [{ ...weeknights, end: 6 * 60 }]);
  assert.deepEqual([shrink.adds, shrink.removes], [false, true]);
  const mixed = downtimeChange([weeknights], [weekend]);
  assert.deepEqual([mixed.adds, mixed.removes, mixed.added], [true, true, [weekend]]);
});
test("window text: days, times, next day, all day, and none", () => {
  assert.equal(downtimeDaysText([1, 2, 3, 4, 5, 6, 7]), "Every day");
  assert.equal(downtimeDaysText([6, 2, 4, 3, 5]), "Mon–Fri");
  assert.equal(downtimeDaysText([7, 1]), "Sat, Sun");
  assert.equal(downtimeDaysText([2, 4, 6]), "Mon, Wed, Fri");
  assert.equal(downtimeDaysText([]), "No days");
  assert.equal(
    downtimeWindowText(weeknights),
    `Mon–Fri ${at(22 * 60)}–${at(7 * 60)} (next day)`,
  );
  assert.equal(
    downtimeWindowText({ days: [1], start: 540, end: 600 }),
    `Sun ${at(540)}–${at(600)}`,
  );
  assert.equal(
    downtimeWindowText({ days: [1, 2, 3, 4, 5, 6, 7], start: 0, end: 0 }),
    "Every day, all day",
  );
  assert.equal(downtimeText([]), "none");
  assert.equal(downtimeWindowNote(weeknights), "Ends the next day.");
  assert.equal(downtimeWindowNote({ days: [1], start: 5, end: 5 }), "24 hours.");
  assert.equal(downtimeWindowNote({ days: [1], start: 5, end: 9 }), "");
  assert.equal(downtimeProblem([{ days: [], start: 0, end: 1 }]) !== "", true);
  assert.equal(downtimeProblem([weeknights]), "");
});
test("the fixture's clock reading: inside, outside, and when it ends", () => {
  // Monday 2026-12-14 23:30 local.
  const night = new Date(2026, 11, 14, 23, 30);
  assert.ok(inDowntime([weeknights], night));
  assert.equal(
    downtimeEnd([weeknights], night)!.getTime(),
    new Date(2026, 11, 15, 7, 0).getTime(),
  );
  const noon = new Date(2026, 11, 14, 12, 0);
  assert.ok(!inDowntime([weeknights], noon));
  assert.equal(downtimeEnd([weeknights], noon), null);
});
test("the dashboard note and the pending line come from the host's fields only", () => {
  const now = new Date(2026, 11, 14, 23, 30);
  const until = new Date(2026, 11, 15, 7, 0).toISOString();
  assert.equal(
    downtimeUntilText({ inDowntimeUntil: until }, now),
    `Peek downtime until tomorrow ${at(7 * 60)}`.replace(
      "tomorrow ",
      downtimeUntilText({ inDowntimeUntil: until }, now)!.includes("tomorrow")
        ? "tomorrow "
        : "",
    ),
  );
  assert.match(downtimeUntilText({ inDowntimeUntil: until }, now)!, /^Peek downtime until /);
  assert.equal(downtimeUntilText({}, now), null);
  // A time already past is not shown.
  assert.equal(
    downtimeUntilText({ inDowntimeUntil: new Date(2026, 11, 14, 7).toISOString() }, now),
    null,
  );
  assert.equal(downtimePendingText({}, now), null);
  assert.match(
    downtimePendingText(
      {
        pendingDowntime: {
          windows: [],
          effectiveAt: new Date(2026, 11, 18, 23, 30).toISOString(),
        },
      },
      now,
    )!,
    /^Peek downtime changes to none /,
  );
  assert.equal(
    bonusPassageText(peekDowntimePassageWords),
    "Peek downtime: you will type a 20-word passage first.",
  );
});
test("stricter confirm: added downtime is confirmed in plain words; less downtime only waits", () => {
  const peek = { minutes: 8, intervalHours: 8, downtime: [] as PeekDowntimeWindow[] };
  const adding = peekStricterConfirmation(peek, {
    minutes: 8,
    intervalHours: 8,
    downtime: [weeknights],
  })!;
  assert.equal(adding.title, "Make peeks stricter?");
  assert.deepEqual(adding.stricter, [
    `Peek downtime adds ${downtimeWindowText(weeknights)}.`,
  ]);
  assert.deepEqual(adding.waiting, []);
  // Pure loosening: nothing to confirm.
  assert.equal(
    peekStricterConfirmation(
      { ...peek, downtime: [weeknights] },
      { minutes: 8, intervalHours: 8, downtime: [] },
    ),
    null,
  );
  // Mixed: the added window is confirmed, the removal is said to wait.
  const weekend: PeekDowntimeWindow = { days: [1, 7], start: 600, end: 720 };
  const mixed = peekStricterConfirmation(
    { ...peek, downtime: [weeknights] },
    { minutes: 8, intervalHours: 8, downtime: [weekend] },
  )!;
  assert.deepEqual(mixed.stricter, [
    `Peek downtime adds ${downtimeWindowText(weekend)}.`,
  ]);
  assert.deepEqual(mixed.waiting, ["The downtime this removes waits 4 days."]);
  // A length-only change with the same downtime says nothing about downtime.
  const shorter = peekStricterConfirmation(
    { ...peek, downtime: [weeknights] },
    { minutes: 5, intervalHours: 8 },
  )!;
  assert.ok(shorter.stricter.every((line) => !line.includes("downtime")));
  assert.deepEqual(shorter.waiting, []);
  // A host without downtime never mentions it.
  assert.equal(
    peekStricterConfirmation(
      { minutes: 8, intervalHours: 8 },
      { minutes: 8, intervalHours: 8, downtime: [weeknights] },
    ),
    null,
  );
});

function groups(): Group[] {
  const s = previewSnapshot();
  const [news, social, video] = s.groups;
  for (const g of s.groups) {
    delete g.suspendedUntil;
    delete g.accessOpensAt;
    delete g.lockdownUntil;
    g.status = "blocking";
    g.now = { state: "blocking", headline: "Blocking now" };
  }
  news.name = "News";
  news.temporaryPolicy = {
    allowed: true,
    words: 40,
    maximumMinutes: 60,
    resetDays: 7,
    durations: [5, 15, 30, 45, 60],
    waitMinutes: 5,
  };
  news.temporaryPassageWords = 40;
  social.name = "Twitter";
  social.temporaryPolicy = {
    allowed: true,
    words: 80,
    maximumMinutes: 120,
    resetDays: 7,
    durations: [5, 15, 30, 45, 60, 120],
    waitMinutes: 6,
  };
  social.temporaryPassageWords = 80;
  video.name = "Video";
  video.temporaryPolicy = {
    allowed: true,
    words: 20,
    maximumMinutes: 30,
    resetDays: null,
    durations: [5, 15, 30],
  };
  video.temporaryPassageWords = 20;
  return [news, social, video];
}
test("each group's own requirement, and the combined one with who sets it", () => {
  const [news, twitter, video] = groups();
  assert.equal(
    requirementText(news, 60),
    "40-word passage · opens 5 min later · up to 1 h",
  );
  assert.equal(
    requirementText(video, 30),
    "20-word passage · opens at once · up to 30 min",
  );
  // Doubled over an hour.
  assert.equal(
    requirementText(twitter, 120),
    "160-word passage · opens 6 min later · up to 2 h",
  );
  const c = combinedChallenge([news, twitter], 60)!;
  assert.deepEqual(c, {
    words: 80,
    waitMinutes: 6,
    minutes: 60,
    wordsSetBy: "Twitter",
    waitSetBy: "Twitter",
  });
  assert.equal(
    combinedChallengeText(c),
    "80-word passage · opens 6 min later · 1 h — set by Twitter",
  );
  // The passage from one group and the wait from another: both are named.
  news.temporaryPolicy.waitMinutes = 10;
  assert.equal(
    combinedChallengeText(combinedChallenge([news, twitter], 30)!),
    "80-word passage · opens 10 min later · 30 min — passage set by Twitter, wait set by News",
  );
  assert.equal(
    combinedChallengeText(combinedChallenge([video], 15)!),
    "20-word passage · opens at once · 15 min — set by Video",
  );
  assert.equal(combinedChallenge([], 15), null);
  assert.equal(joinNames(["A", "B", "C"]), "A, B and C");
});
test("durations are the ones every chosen group offers; a group that cannot take the time is disabled with why", () => {
  const [news, twitter, video] = groups();
  assert.deepEqual(sharedDurations([twitter, news]), [5, 15, 30, 45, 60]);
  assert.deepEqual(sharedDurations([twitter, news, video]), [5, 15, 30]);
  const all = [news, twitter, video];
  const choices = alsoOpenChoices("social", all, 60);
  assert.deepEqual(
    choices.map((c) => [c.group.name, c.disabled]),
    [
      ["News", false],
      ["Video", true],
    ],
  );
  assert.equal(choices[1].reason, "Cannot take 1 hour right now (up to 30 min).");
  // Groups that are open, off, or have nothing to offer are not listed.
  news.suspendedUntil = new Date(Date.now() + 600_000).toISOString();
  video.temporaryPolicy.allowed = false;
  assert.deepEqual(alsoOpenChoices("social", all, 15), []);
});
test("the host's batch challenge is shown in the same words, with the groups it opens", () => {
  const [news, twitter] = groups();
  const batch: NonNullable<Challenge["batch"]> = {
    groupIDs: ["social", "news"],
    minutes: 60,
    words: 80,
    waitMinutes: 6,
    wordsSetBy: "social",
    waitSetBy: "social",
  };
  assert.deepEqual(challengeBatchText(batch, [news, twitter]), {
    opens: "Opens Twitter and News together.",
    challenge: "80-word passage · opens 6 min later · 1 h — set by Twitter",
  });
  const challenge: Challenge = {
    id: "c",
    title: "Temporary access",
    passage: "a b",
    detail: "",
    expiresAt: new Date().toISOString(),
    batch,
  };
  assert.ok(isChallenge(challenge));
  assert.ok(!isChallenge({ ...challenge, batch: { ...batch, groupIDs: ["social"] } }));
});
test("the add dialog and the banner list what the host sent", () => {
  const all = groups();
  const [news, twitter, video] = all;
  const until = new Date(Date.now() + 40 * 60_000).toISOString();
  twitter.suspendedUntil = until;
  news.batchAddable = { ok: true, anchorGroupID: "social", untilAt: until };
  video.batchAddable = {
    ok: false,
    reason: "Its requirement is the same as Twitter's, not weaker.",
    anchorGroupID: "social",
    untilAt: until,
  };
  const s: Pick<Snapshot, "groups" | "accessBatches"> = {
    groups: [video, news, twitter],
    accessBatches: [{ anchorGroupID: "social", untilAt: until, groupIDs: [] }],
  };
  const choices = addableChoices(s, "social");
  assert.deepEqual(
    choices.map((c) => [c.group.name, c.ok]),
    [
      ["News", true],
      ["Video", false],
    ],
  );
  assert.match(choices[0].text, /^until /);
  assert.equal(choices[1].text, "Its requirement is the same as Twitter's, not weaker.");
  assert.deepEqual(addableChoices(s, "news"), []);
  const open = openAccess(s)!;
  assert.match(open.text, /^Temporary access open · Twitter until /);
  assert.deepEqual(open.anchors, [{ id: "social", name: "Twitter", addable: 2 }]);
  assert.deepEqual(open.notes, []);
  // After News is added, it is listed and explained.
  news.suspendedUntil = until;
  delete news.batchAddable;
  s.accessBatches = [{ anchorGroupID: "social", untilAt: until, groupIDs: ["news"] }];
  const after = openAccess(s)!;
  assert.match(after.text, /Twitter until .*, News until /);
  assert.deepEqual(after.notes, ["News was added to Twitter and ends with it."]);
  // No batches from the host: no banner.
  assert.equal(openAccess({ groups: s.groups }), null);
});
test("validators accept the new fields and refuse malformed ones", () => {
  assert.ok(isPeekDowntime([weeknights]));
  assert.ok(isPeekDowntime([]));
  assert.ok(!isPeekDowntime([{ days: [], start: 0, end: 1 }]));
  assert.ok(!isPeekDowntime([{ days: [8], start: 0, end: 1 }]));
  assert.ok(!isPeekDowntime([{ days: [1, 1], start: 0, end: 1 }]));
  assert.ok(!isPeekDowntime([{ days: [1], start: 1440, end: 1 }]));
  // A snapshot may briefly hold more than the 16 a request may name.
  assert.ok(isPeekDowntime(Array.from({ length: 17 }, () => weeknights)));
  assert.ok(!isPeekDowntime(Array.from({ length: 65 }, () => weeknights)));
});

const ok = async (reply: Promise<Reply>) => {
  const r = await reply;
  assert.ok(r.snapshot, "a snapshot came back");
  assert.ok(isSnapshot(r.snapshot), "the snapshot is valid");
  return r.snapshot!;
};
const allDay: PeekDowntimeWindow = { days: [1, 2, 3, 4, 5, 6, 7], start: 0, end: 0 };

test("preview: downtime applies at once when it only adds, and waits 4 days when it removes", async () => {
  const host = createPreviewAdapter();
  let s = await ok(host.send({ type: "snapshot" }));
  assert.ok(s.capabilities.includes("peekDowntime"));
  assert.deepEqual(s.peek!.downtime, []);
  assert.equal(s.peek!.inDowntimeUntil, undefined);
  s = await ok(
    host.send({
      type: "setPeekSettings",
      revision: s.revision,
      minutes: s.peek!.minutes,
      intervalHours: s.peek!.intervalHours,
      downtime: [allDay],
    }),
  );
  assert.deepEqual(s.peek!.downtime, [allDay]);
  assert.equal(s.peek!.pendingDowntime, undefined);
  assert.ok(s.peek!.inDowntimeUntil);
  // No regular peek anywhere; bonus peeks ask for the 20-word passage.
  assert.ok(s.groups.every((g) => !g.peekEligible?.ok));
  const news = s.groups.find((g) => g.id === "news")!;
  assert.match(news.peekEligible!.reason!, /^Peek downtime until /);
  assert.equal(news.bonusPeek!.ok, true);
  assert.equal(news.bonusPeek!.passageWords, 20);
  assert.match(bonusPeekHint(news), /^Peek downtime · bonus costs \d+ min after a 20-word passage$/);
  // Removing it waits; the downtime in force stays.
  s = await ok(
    host.send({
      type: "setPeekSettings",
      revision: s.revision,
      minutes: s.peek!.minutes,
      intervalHours: s.peek!.intervalHours,
      downtime: [],
    }),
  );
  assert.deepEqual(s.peek!.downtime, [allDay]);
  assert.deepEqual(s.peek!.pendingDowntime!.windows, []);
  const days =
    (Date.parse(s.peek!.pendingDowntime!.effectiveAt) - Date.now()) / 86_400_000;
  assert.ok(days > 3.99 && days <= 4);
  s = await ok(host.send({ type: "cancelPeekChange", revision: s.revision }));
  assert.equal(s.peek!.pendingDowntime, undefined);
  assert.deepEqual(s.peek!.downtime, [allDay]);
  await assert.rejects(
    host.send({
      type: "setPeekSettings",
      revision: s.revision,
      minutes: s.peek!.minutes,
      intervalHours: s.peek!.intervalHours,
      downtime: [{ days: [], start: 0, end: 0 }],
    }),
  );
});
test("preview: a bonus peek during downtime starts only after its passage", async () => {
  const host = createPreviewAdapter();
  let s = await ok(host.send({ type: "snapshot" }));
  s = await ok(
    host.send({
      type: "setPeekSettings",
      revision: s.revision,
      minutes: s.peek!.minutes,
      intervalHours: s.peek!.intervalHours,
      downtime: [allDay],
    }),
  );
  const asked = await host.send({
    type: "useBonusPeek",
    revision: s.revision,
    groupID: "news",
  });
  assert.equal(asked.snapshot, undefined);
  assert.ok(isChallenge(asked.challenge));
  assert.equal(asked.challenge!.passage.split(" ").length, 20);
  // Nothing started yet.
  s = await ok(host.send({ type: "snapshot" }));
  assert.equal(s.peek!.activePeeks, undefined);
  await assert.rejects(
    host.send({
      type: "submitChallenge",
      revision: s.revision,
      challengeID: asked.challenge!.id,
      typed: "not the passage",
    }),
  );
  s = await ok(
    host.send({
      type: "submitChallenge",
      revision: s.revision,
      challengeID: asked.challenge!.id,
      typed: asked.challenge!.passage,
    }),
  );
  assert.deepEqual(
    s.peek!.activePeeks!.map((p) => [p.groupID, p.bonus]),
    [["news", true]],
  );
  assert.equal(s.peek!.penalties!.length, 1);
});
test("preview: one passage opens several groups, the strongest is the anchor, and only weaker groups can be added", async () => {
  const host = createPreviewAdapter();
  let s = await ok(host.send({ type: "snapshot" }));
  assert.ok(s.capabilities.includes("batchAccess"));
  assert.ok(s.capabilities.includes("temporaryAccess"));
  assert.equal(s.accessBatches, undefined);
  const news = s.groups.find((g) => g.id === "news")!;
  assert.equal(news.now?.state, "blocking");
  assert.ok(news.temporaryPolicy.durations!.includes(30));
  // A single request: a challenge without `batch`, and News becomes an anchor.
  const asked = await host.send({
    type: "requestTemporaryAccess",
    revision: s.revision,
    groupID: "news",
    minutes: 30,
    reason: "conscious",
    reflection: "read the long article now",
  });
  assert.ok(isChallenge(asked.challenge));
  assert.equal(asked.challenge!.batch, undefined);
  assert.equal(
    asked.challenge!.passage.split(" ").length,
    news.temporaryPassageWords,
  );
  s = await ok(
    host.send({
      type: "submitChallenge",
      revision: s.revision,
      challengeID: asked.challenge!.id,
      typed: asked.challenge!.passage,
    }),
  );
  assert.ok(s.groups.find((g) => g.id === "news")!.suspendedUntil);
  assert.deepEqual(
    s.accessBatches!.map((b) => [b.anchorGroupID, b.groupIDs]),
    [["news", []]],
  );
  // Every other group not already open is judged against the anchor.
  for (const g of s.groups) {
    if (g.id === "news" || g.suspendedUntil) assert.equal(g.batchAddable, undefined);
    else {
      assert.equal(g.batchAddable!.anchorGroupID, "news");
      if (!g.batchAddable!.ok) assert.ok(g.batchAddable!.reason);
    }
  }
  // Ending the anchor ends the batch.
  s = await ok(
    host.send({ type: "cancelTemporaryAccess", revision: s.revision, groupID: "news" }),
  );
  assert.equal(s.accessBatches, undefined);
  assert.ok(s.groups.every((g) => g.batchAddable === undefined));
  // A batch needs the whole set, with the primary group in it.
  await assert.rejects(
    host.send({
      type: "requestTemporaryAccess",
      revision: s.revision,
      groupID: "news",
      groupIDs: ["news"],
      minutes: 15,
      reason: "conscious",
      reflection: "read the long article now",
    }),
  );
});
test("nothing new is offered without the capabilities", () => {
  const s = previewSnapshot();
  assert.ok(!s.capabilities.includes("peekDowntime"));
  assert.ok(!s.capabilities.includes("batchAccess"));
  assert.equal(s.peek, undefined);
  assert.equal(s.accessBatches, undefined);
  assert.equal(openAccess(s), null);
  assert.equal(downtimeUntilText({}), null);
  assert.ok(s.groups.every((g) => g.batchAddable === undefined));
});
test("preview: a batch request, then adding a weaker group that ends with its anchor", async (t) => {
  // Social blocks 9:00-17:00 on weekdays, so the clock has to be inside that.
  t.mock.timers.enable({ apis: ["Date"], now: new Date(2026, 11, 16, 14, 0) });
  const host = createPreviewAdapter();
  let s = await ok(host.send({ type: "snapshot" }));
  // Social starts open; end that so it blocks again, then make it weaker.
  s = await ok(
    host.send({ type: "cancelTemporaryAccess", revision: s.revision, groupID: "social" }),
  );
  const social = s.groups.find((g) => g.id === "social")!;
  assert.equal(social.now?.state, "blocking");
  // Both together: one challenge, the longest passage, with `batch`.
  const both = await host.send({
    type: "requestTemporaryAccess",
    revision: s.revision,
    groupID: "social",
    groupIDs: ["social", "news"],
    minutes: 30,
    reason: "conscious",
    reflection: "check two things and stop",
  });
  assert.ok(isChallenge(both.challenge));
  assert.deepEqual(both.challenge!.batch, {
    groupIDs: ["social", "news"],
    minutes: 30,
    words: 40,
    waitMinutes: 0,
    wordsSetBy: "social",
  });
  // Not typed: nothing opened. Make Social weaker and open News alone.
  s = await ok(
    host.send({
      type: "saveGroup",
      revision: s.revision,
      group: {
        ...social,
        temporaryPolicy: { ...social.temporaryPolicy, words: 20 },
      },
    }),
  );
  const asked = await host.send({
    type: "requestTemporaryAccess",
    revision: s.revision,
    groupID: "news",
    minutes: 30,
    reason: "conscious",
    reflection: "read the long article now",
  });
  s = await ok(
    host.send({
      type: "submitChallenge",
      revision: s.revision,
      challengeID: asked.challenge!.id,
      typed: asked.challenge!.passage,
    }),
  );
  const addable = s.groups.find((g) => g.id === "social")!.batchAddable!;
  assert.equal(addable.ok, true);
  assert.equal(addable.anchorGroupID, "news");
  s = await ok(
    host.send({
      type: "addToTemporaryAccess",
      revision: s.revision,
      anchorGroupID: "news",
      groupIDs: ["social"],
    }),
  );
  assert.deepEqual(s.accessBatches![0].groupIDs, ["social"]);
  const added = s.groups.find((g) => g.id === "social")!;
  assert.ok(added.suspendedUntil);
  assert.ok(
    Date.parse(added.suspendedUntil!) <= Date.parse(s.accessBatches![0].untilAt),
  );
  // An added group is not an anchor: nothing chains off it.
  assert.ok(s.groups.every((g) => g.batchAddable?.anchorGroupID !== "social"));
  // Ending the anchor ends what was added to it.
  s = await ok(
    host.send({ type: "cancelTemporaryAccess", revision: s.revision, groupID: "news" }),
  );
  assert.equal(s.groups.find((g) => g.id === "social")!.suspendedUntil, undefined);
  assert.equal(s.accessBatches, undefined);
});
