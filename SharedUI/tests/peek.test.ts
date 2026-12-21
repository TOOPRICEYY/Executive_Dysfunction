import { test } from "node:test";
import assert from "node:assert/strict";
import {
  isPeek,
  isSnapshot,
  peekIntervalHoursRange,
  peekMinutesRange,
  readSnapshot,
} from "../src/contract.ts";
import type { Peek, Snapshot } from "../src/contract.ts";
import { createPreviewAdapter, previewSnapshot } from "../src/preview.ts";
import {
  accessOffer,
  devicePause,
  endMoment,
  groupNow,
  moment,
  reasonLabels,
} from "../src/presentation.ts";
import {
  activePeekEndText,
  activePeekText,
  bonusDaysPendingText,
  bonusPeekConfirmText,
  bonusPeekHint,
  bonusPeekRowLabel,
  bonusPenaltyDayChoices,
  effectiveLengthText,
  effectivePeekMinutes,
  peekDaysText,
  peekLengthText,
  peekPenaltiesText,
  peekPenaltySummaryText,
  peekTermsText,
  penaltyText,
  groupPeekState,
  nextPeekText,
  peekChoices,
  peekChooserGroups,
  peekHeaderText,
  peekHourChoices,
  peekMinuteChoices,
  peekMinutesLeft,
  peekLooseningDelayDays,
  peekPendingText,
  peekRowLabel,
  peekStricterConfirmation,
  peekRuleText,
  peekSummary,
  runningPeeks,
} from "../src/peek.ts";
import { downtimeUntilText } from "../src/downtime.ts";

const inMinutes = (m: number, from = Date.now()) =>
  new Date(from + m * 60_000).toISOString();
function peek(extra: Partial<Peek> = {}): Peek {
  return { minutes: 8, intervalHours: 8, availableCount: 1, ...extra };
}
function withPeek(s: Snapshot, p: Peek = peek()): Snapshot {
  s.capabilities = [...s.capabilities, "peek"];
  s.peek = p;
  return s;
}

test("the contract's peek ranges", () => {
  assert.deepEqual(peekMinutesRange, [1, 30]);
  assert.deepEqual(peekIntervalHoursRange, [1, 24]);
  assert.equal(peekMinuteChoices.length, 30);
  assert.equal(peekMinuteChoices[0], 1);
  assert.equal(peekMinuteChoices.at(-1), 30);
  assert.deepEqual([peekHourChoices[0], peekHourChoices.at(-1)], [1, 24]);
});

test("the header sums up every group's own peek and the next one back", () => {
  const now = new Date(2026, 11, 12, 14, 0);
  const later = new Date(2026, 11, 12, 21, 40).toISOString();
  assert.equal(peekHeaderText(peek({ availableCount: 2 }), now), "2 peeks available");
  assert.equal(peekHeaderText(peek({ availableCount: 1 }), now), "1 peek available");
  assert.equal(
    peekHeaderText(peek({ availableCount: 0, nextAvailableAt: later }), now),
    `Next peek ${moment(later, now, true)}`,
  );
  assert.match(
    peekHeaderText(peek({ availableCount: 0, nextAvailableAt: later }), now),
    /^Next peek at /,
  );
  // Some groups available beats a later one coming back.
  assert.equal(
    peekHeaderText(peek({ availableCount: 1, nextAvailableAt: later }), now),
    "1 peek available",
  );
  assert.equal(
    peekHeaderText(peek({ availableCount: 0, unavailableReason: "Storage." }), now),
    "Storage.",
  );
  assert.equal(peekHeaderText(peek({ availableCount: 0 }), now), "No peeks available");
  assert.equal(nextPeekText(peek(), now), null);
  assert.equal(
    peekRuleText(peek()),
    "Each group has its own peek: 8 minutes, once every 8 hours. Peeking one group never uses another's.",
  );
});

test("each group's state in the chooser: available, running, back later, or why not", () => {
  const now = new Date(2026, 11, 12, 18, 30);
  const [news, social, video] = previewSnapshot().groups;
  news.peekEligible = { ok: true };
  assert.deepEqual(groupPeekState(news, [], now), {
    kind: "available",
    text: "Peek available",
  });
  const active = [
    {
      groupID: social.id,
      startedAt: now.toISOString(),
      endsAt: inMinutes(6, now.getTime()),
    },
  ];
  social.peekEligible = { ok: false, reason: "A peek is running until 6:36 PM." };
  social.peekAvailableAt = inMinutes(8 * 60, now.getTime());
  assert.deepEqual(groupPeekState(social, active, now), {
    kind: "running",
    text: "Peeking · 6 min left",
  });
  // Its peek is used: it says when it comes back, whatever else is true.
  const back = inMinutes(3 * 60, now.getTime());
  video.peekEligible = { ok: false, reason: "Next peek at 9:30 PM." };
  video.peekAvailableAt = back;
  assert.deepEqual(groupPeekState(video, [], now), {
    kind: "waiting",
    text: `Next peek ${moment(back, now, true)}`,
  });
  video.peekEligible = { ok: false, reason: "Not blocking right now." };
  assert.equal(
    groupPeekState(video, [], now).text,
    `Not blocking right now. Next peek ${moment(back, now, true)}`,
  );
  delete video.peekAvailableAt;
  assert.deepEqual(groupPeekState(video, [], now), {
    kind: "unavailable",
    text: "Not blocking right now.",
  });
});

test("row labels, choices and the chooser's list", () => {
  assert.equal(peekRowLabel("Social", 8), "Peek at Social for 8 minutes");
  assert.equal(peekRowLabel("Social", 1), "Peek at Social for 1 minute");
  const s = previewSnapshot();
  const [news, social, video] = s.groups;
  news.status = "blocking";
  news.now = { state: "blocking", changesAt: inMinutes(120), headline: "B" };
  news.peekEligible = { ok: true };
  social.status = "blocking";
  social.now = { state: "blocking", changesAt: inMinutes(60), headline: "B" };
  social.peekEligible = { ok: true };
  video.status = "allowed";
  video.now = { state: "idle", headline: "Idle" };
  video.peekEligible = { ok: false, reason: "Not blocking right now" };
  // Only what the host says yes to; not judged means not offered.
  delete s.groups[0].peekEligible;
  assert.deepEqual(
    peekChoices([video, news, social]).map((g) => g.id),
    ["social"],
  );
  news.peekEligible = { ok: true };
  assert.deepEqual(
    peekChoices([video, news, social]).map((g) => g.id),
    ["social", "news"],
  );
  // The chooser lists every judged group on this device, peekable first.
  assert.deepEqual(
    peekChooserGroups([video, news, social]).map((g) => g.id),
    ["social", "news", "video"],
  );
  video.onDevice = false;
  assert.deepEqual(
    peekChooserGroups([video, news, social]).map((g) => g.id),
    ["social", "news"],
  );
  const now = new Date(2026, 11, 12, 18, 30);
  assert.equal(
    peekSummary({
      name: "Social",
      minutes: 8,
      intervalHours: 8,
      platform: "ios",
      now,
    }),
    `Social stops blocking on this iPhone until ${moment(inMinutes(8, now.getTime()), now)}, then blocking comes back on its own. Its next peek is 8 hours after this one starts.`,
  );
  assert.match(
    peekSummary({
      name: "A",
      minutes: 5,
      intervalHours: 1,
      platform: "windows",
      now,
    }),
    /^A stops blocking on this PC .* next peek is 1 hour after/,
  );
});

test("running peeks count down in whole minutes, one or several at once", () => {
  const start = new Date(2026, 11, 12, 18, 30);
  const endsAt = new Date(start.getTime() + 8 * 60_000).toISOString();
  const social = { groupID: "social", startedAt: start.toISOString(), endsAt };
  const p = peek({ activePeeks: [social] });
  const groups = [
    { id: "social", name: "Social" },
    { id: "news", name: "News" },
  ];
  assert.equal(activePeekText(peek(), groups, start), null);
  assert.equal(activePeekText(p, groups, start), "Peek · Social · 8 min left");
  const at = (ms: number) => new Date(start.getTime() + ms);
  assert.equal(
    activePeekText(p, groups, at(2 * 60_000 + 1)),
    "Peek · Social · 6 min left",
  );
  assert.equal(peekMinutesLeft(endsAt, at(8 * 60_000 - 1)), 1);
  assert.equal(activePeekText(p, groups, at(8 * 60_000)), null, "Over is gone");
  assert.match(activePeekEndText(p, start)!, /^Ends on its own at /);
  // Several: each group with its own time left, most left first.
  const news = {
    groupID: "news",
    startedAt: at(5 * 60_000).toISOString(),
    endsAt: at(8 * 60_000 + 3 * 60_000).toISOString(),
  };
  const both = peek({ activePeeks: [news, social] });
  assert.equal(
    activePeekText(both, groups, at(2 * 60_000)),
    "Peeks · News 9 min, Social 6 min",
  );
  assert.deepEqual(
    runningPeeks(both, at(2 * 60_000)).map((a) => a.groupID),
    ["social", "news"],
  );
  assert.match(activePeekEndText(both, start)!, /^Each ends on its own, the last at /);
  assert.equal(
    activePeekText(both, groups, at(9 * 60_000)),
    "Peek · News · 2 min left",
    "One left after the other ends",
  );
  assert.equal(
    activePeekText(
      peek({ activePeeks: [{ ...social, groupID: "gone" }] }),
      groups,
      start,
    ),
    "Peek · A group · 8 min left",
  );
});

test("a waiting loosening reads as what it changes to and when", () => {
  const now = new Date(2026, 11, 12, 12, 0);
  const soon = new Date(2026, 11, 14, 15, 10).toISOString();
  assert.equal(peekPendingText(peek(), now), null);
  assert.equal(
    peekPendingText(
      peek({ pending: { minutes: 10, intervalHours: 6, effectiveAt: soon } }),
      now,
    ),
    `Changes to 10 min every 6 h on ${moment(soon, now)}`,
  );
});

test("a peeked group reads as such, never as blocking, and offers no access step", () => {
  const g = previewSnapshot().groups[0];
  const until = inMinutes(6);
  g.status = "suspended";
  g.peekUntil = until;
  g.now = { state: "paused", changesAt: until, headline: "Paused" };
  assert.deepEqual(devicePause(g), { kind: "peek", until });
  assert.equal(groupNow(g).headline, `Peek until ${moment(until)}`);
  assert.equal(groupNow(g).state, "paused");
  assert.equal(accessOffer(g), null);
  // Both running: the later end is the one shown.
  g.hallPassUntil = inMinutes(60);
  assert.equal(devicePause(g)?.kind, "hallPass");
  g.hallPassUntil = inMinutes(2);
  assert.equal(devicePause(g)?.kind, "peek");
  // The host's blocking status wins.
  g.status = "blocking";
  g.now = { state: "blocking", headline: "Blocking now" };
  assert.equal(devicePause(g), null);
  assert.equal(groupNow(g).headline, "Blocking now");
  assert.equal(reasonLabels.peek, "Peek");
});

test("the contract accepts peeks and rejects malformed ones", () => {
  assert.ok(isPeek(peek()));
  const active = {
    groupID: "news",
    startedAt: inMinutes(0),
    endsAt: inMinutes(30),
  };
  assert.ok(
    isPeek(
      peek({
        minutes: 30,
        intervalHours: 1,
        availableCount: 0,
        nextAvailableAt: inMinutes(60),
        unavailableReason: "Storage.",
        pending: { minutes: 10, intervalHours: 6, effectiveAt: inMinutes(1) },
        activePeeks: [active, { ...active, groupID: "social" }],
      }),
    ),
  );
  // An older host's single `active` is ignored, not refused.
  assert.ok(
    isPeek({
      ...peek(),
      active: { groupIDs: ["a", "b"], startedAt: "x", endsAt: "y" },
    }),
  );
  for (const bad of [
    null,
    "peek",
    peek({ minutes: 0 }),
    peek({ minutes: 31 }),
    peek({ minutes: 7.5 }),
    peek({ intervalHours: 0 }),
    peek({ intervalHours: 25 }),
    { intervalHours: 8 },
    { minutes: 8, intervalHours: 8 },
    peek({ availableCount: -1 }),
    peek({ availableCount: 1.5 }),
    peek({ nextAvailableAt: "soon" }),
    peek({ unavailableReason: 1 as unknown as string }),
    peek({
      pending: { minutes: 31, intervalHours: 6, effectiveAt: inMinutes(1) },
    }),
    peek({
      pending: { minutes: 5, intervalHours: 0, effectiveAt: inMinutes(1) },
    }),
    peek({ pending: { minutes: 5, intervalHours: 6, effectiveAt: "x" } }),
    peek({ activePeeks: active as unknown as [] }),
    peek({ activePeeks: [{ ...active, groupID: 1 as unknown as string }] }),
    peek({ activePeeks: [{ ...active, endsAt: inMinutes(31) }] }),
    peek({ activePeeks: [{ ...active, startedAt: "now" }] }),
  ])
    assert.equal(isPeek(bad), false, JSON.stringify(bad));
  const s = withPeek(previewSnapshot());
  assert.ok(isSnapshot(s));
  s.peek = peek({ minutes: 45 });
  assert.equal(isSnapshot(s), false);
});

test("group peek fields and peek bypasses are validated", () => {
  const s = withPeek(previewSnapshot());
  s.groups[0].peekEligible = { ok: true };
  s.groups[1].peekEligible = { ok: false, reason: "Not blocking right now" };
  s.groups[2].peekUntil = inMinutes(5);
  s.groups[2].peekAvailableAt = inMinutes(8 * 60);
  s.bypasses.push({
    id: "pk",
    groupID: "news",
    groupName: "News & opinion",
    startedAt: inMinutes(-3),
    endsAt: inMinutes(5),
    reason: "peek",
  });
  const read = readSnapshot(s);
  assert.ok(read);
  assert.deepEqual(read.dropped, []);
  for (const change of [
    (g: any) => (g.peekEligible = { ok: 1 }),
    (g: any) => (g.peekEligible = { ok: true, reason: false }),
    (g: any) => (g.peekEligible = null),
    (g: any) => (g.peekUntil = "in a bit"),
    (g: any) => (g.peekAvailableAt = "later"),
  ]) {
    const t = withPeek(previewSnapshot());
    change(t.groups[0]);
    assert.deepEqual(readSnapshot(t)!.dropped, [t.groups[0].name]);
  }
});

test("the preview host runs peeks: one per group, several at once, interval, delayed loosening and cancel", async () => {
  const host = createPreviewAdapter();
  let s = (await host.send({ type: "snapshot" })).snapshot!;
  assert.ok(s.capabilities.includes("peek"));
  assert.ok(isSnapshot(s));
  assert.deepEqual(
    { minutes: s.peek?.minutes, intervalHours: s.peek?.intervalHours },
    { minutes: 8, intervalHours: 8 },
  );
  // News is blocking now in the fixture; Video has the switch off.
  const news = s.groups.find((g) => g.id === "news")!;
  assert.deepEqual(news.peekEligible, { ok: true });
  assert.equal(s.groups.find((g) => g.id === "video")!.peekEligible?.ok, false);
  const before = s.peek!.availableCount;
  assert.ok(before >= 1);
  await assert.rejects(
    host.send({ type: "usePeek", revision: s.revision, groupID: "video" }),
    /Video/,
  );
  s = (
    await host.send({ type: "usePeek", revision: s.revision, groupID: "news" })
  ).snapshot!;
  assert.ok(isSnapshot(s));
  assert.deepEqual(
    s.peek?.activePeeks?.map((a) => a.groupID),
    ["news"],
  );
  assert.equal(s.peek?.availableCount, before - 1, "Only News's peek is used");
  assert.ok(s.peek?.nextAvailableAt);
  const peeked = s.groups.find((g) => g.id === "news")!;
  assert.equal(peeked.status, "suspended");
  assert.match(peeked.now!.headline, /^Peek until /);
  assert.equal(peeked.peekEligible?.ok, false);
  assert.ok(peeked.peekAvailableAt);
  assert.equal(s.bypasses.at(-1)?.reason, "peek");
  assert.equal(s.bypasses.at(-1)?.groupID, "news");
  await assert.rejects(
    host.send({ type: "usePeek", revision: s.revision, groupID: "news" }),
    /running/,
  );
  // Another blocking group still has its own peek, and runs beside News.
  const other = s.groups.find((g) => g.peekEligible?.ok);
  if (other) {
    s = (
      await host.send({ type: "usePeek", revision: s.revision, groupID: other.id })
    ).snapshot!;
    assert.deepEqual(
      s.peek?.activePeeks?.map((a) => a.groupID).sort(),
      ["news", other.id].sort(),
    );
    assert.equal(s.bypasses.filter((b) => b.reason === "peek").length, 2);
  }
  // Longer peeks wait 4 days; shorter ones apply now.
  const asked = Date.now();
  s = (
    await host.send({
      type: "setPeekSettings",
      revision: s.revision,
      minutes: 10,
      intervalHours: 6,
    })
  ).snapshot!;
  const waits = Date.parse(s.peek!.pending!.effectiveAt) - asked;
  assert.ok(Math.abs(waits - 4 * 86_400_000) < 60_000, `waits ${waits} ms`);
  assert.equal(s.peek?.minutes, 8);
  assert.equal(s.peek?.intervalHours, 8);
  assert.deepEqual(
    { m: s.peek?.pending?.minutes, h: s.peek?.pending?.intervalHours },
    { m: 10, h: 6 },
  );
  s = (await host.send({ type: "cancelPeekChange", revision: s.revision }))
    .snapshot!;
  assert.equal(s.peek?.pending, undefined);
  s = (
    await host.send({
      type: "setPeekSettings",
      revision: s.revision,
      minutes: 5,
      intervalHours: 12,
    })
  ).snapshot!;
  assert.equal(s.peek?.minutes, 5);
  assert.equal(s.peek?.intervalHours, 12);
  assert.equal(s.peek?.pending, undefined);
  assert.ok(isSnapshot(s));
});

// ---- Bonus peeks ----

test("bonus peek words: confirm, cost, row label and hint", () => {
  const now = new Date(2026, 11, 14, 9, 40); // Monday
  // Friday 9:40 AM, four days on.
  assert.equal(
    bonusPeekConfirmText({ minutes: 8, cost: 2 }, 4, now),
    `Lasts 8 min. Costs 2 min: your peeks become 6 min until ${moment(new Date(2026, 11, 18, 9, 40).toISOString(), now)}.`,
  );
  assert.match(
    bonusPeekConfirmText({ minutes: 8, cost: 2 }, 4, now),
    /^Lasts 8 min\. Costs 2 min: your peeks become 6 min until Fri 9:40\sAM\.$/,
  );
  assert.equal(
    bonusPeekConfirmText({ minutes: 5, cost: 1 }, 1, now),
    `Lasts 5 min. Costs 1 min: your peeks become 4 min until ${moment(new Date(2026, 11, 15, 9, 40).toISOString(), now)}.`,
  );
  assert.match(bonusPeekConfirmText({ minutes: 30, cost: 6 }, 14, now), /become 24 min until Dec 28/);
  assert.equal(
    bonusPeekRowLabel("Social", 8, 2),
    "Bonus peek at Social for 8 minutes, costs 2 minutes",
  );
  assert.equal(
    bonusPeekRowLabel("Social", 2, 1),
    "Bonus peek at Social for 2 minutes, costs 1 minute",
  );
  const back = new Date(2026, 11, 14, 17, 40).toISOString();
  const g = {
    ...previewSnapshot().groups[0],
    peekAvailableAt: back,
    bonusPeek: { ok: true, minutes: 8, cost: 2 },
  };
  assert.equal(
    bonusPeekHint(g, now),
    `Next peek ${moment(back, now, true)} · bonus costs 2 min`,
  );
  assert.equal(
    bonusPeekHint({ ...g, peekAvailableAt: undefined }, now),
    "Bonus peek costs 2 min",
  );
  assert.deepEqual(
    [peekDaysText(1), peekDaysText(4), bonusPenaltyDayChoices.length],
    ["1 day", "4 days", 14],
  );
});

test("effective length and penalties: what is taken off and when it comes back", () => {
  const now = new Date(2026, 11, 14, 9, 40);
  const fri = new Date(2026, 11, 18, 9, 40).toISOString();
  const tonight = new Date(2026, 11, 14, 21, 0).toISOString();
  const gone = new Date(2026, 11, 14, 9, 0).toISOString();
  assert.equal(penaltyText({ minutes: 2, expiresAt: fri }, now), `2 min back ${moment(fri, now, true)}`);
  assert.match(penaltyText({ minutes: 2, expiresAt: fri }, now), /^2 min back Fri 9:40\sAM$/);
  assert.match(penaltyText({ minutes: 1, expiresAt: tonight }, now), /^1 min back at 9:00\sPM$/);
  // An older host: the set length, nothing taken off.
  assert.equal(effectivePeekMinutes(peek()), 8);
  assert.equal(peekLengthText(peek()), "8 min");
  assert.equal(effectiveLengthText(peek(), now), "8 min now");
  assert.equal(peekPenaltiesText(peek(), now), null);
  const p = peek({
    effectiveMinutes: 5,
    bonusPenaltyDays: 4,
    // Out of order and one expired: shown soonest first, expired dropped.
    penalties: [
      { minutes: 2, expiresAt: fri },
      { minutes: 1, expiresAt: tonight },
      { minutes: 3, expiresAt: gone },
    ],
  });
  assert.equal(effectivePeekMinutes(p), 5);
  assert.equal(peekLengthText(p), "5 min (8 set)");
  assert.equal(
    peekPenaltiesText(p, now),
    `${penaltyText({ minutes: 1, expiresAt: tonight }, now)}, ${penaltyText({ minutes: 2, expiresAt: fri }, now)}`,
  );
  assert.equal(
    effectiveLengthText(p, now),
    `5 min now (8 set) · ${peekPenaltiesText(p, now)}`,
  );
  // Regular peeks last the effective length too.
  assert.equal(
    peekRuleText(p),
    "Each group has its own peek: 5 minutes (8 set), once every 8 hours. Peeking one group never uses another's.",
  );
  const sat = new Date(2026, 11, 19, 15, 10).toISOString();
  assert.equal(bonusDaysPendingText(p, now), null);
  assert.equal(
    bonusDaysPendingText(
      { ...p, pendingBonusPenaltyDays: { value: 2, effectiveAt: sat } },
      now,
    ),
    `Bonus peek cost changes to 2 days on ${moment(sat, now, true)}`,
  );
});

test("running bonus peeks say so in the banner and the chooser", () => {
  // Every instant is measured from the same `now`: a second clock read a
  // millisecond later would round "6 min left" up to 7.
  const now = new Date();
  const at = (m: number) => inMinutes(m, now.getTime());
  const groups = [
    { id: "social", name: "Social" },
    { id: "news", name: "News" },
  ];
  const bonus = {
    groupID: "social",
    startedAt: at(-2),
    endsAt: at(6),
    bonus: true,
  };
  assert.equal(
    activePeekText(peek({ activePeeks: [bonus] }), groups, now),
    "Bonus peek · Social · 6 min left",
  );
  assert.equal(
    activePeekText(
      peek({
        activePeeks: [
          bonus,
          { groupID: "news", startedAt: at(-5), endsAt: at(3) },
        ],
      }),
      groups,
      now,
    ),
    "Peeks · Social 6 min (bonus), News 3 min",
  );
  const g = previewSnapshot().groups.find((x) => x.id === "social")!;
  assert.equal(
    groupPeekState(g, [bonus], now).text,
    "Bonus peek · 6 min left",
  );
});

test("the contract accepts bonus peek fields, and older hosts without them", () => {
  const full = peek({
    effectiveMinutes: 6,
    bonusPenaltyDays: 4,
    penalties: [{ minutes: 2, expiresAt: inMinutes(60) }],
    pendingBonusPenaltyDays: { value: 2, effectiveAt: inMinutes(7 * 1440) },
    activePeeks: [
      {
        groupID: "news",
        startedAt: inMinutes(0),
        endsAt: inMinutes(6),
        bonus: true,
      },
    ],
  });
  assert.ok(isPeek(full));
  assert.ok(isPeek(full, true));
  // Without the capability the new fields may be absent...
  assert.ok(isPeek(peek()));
  // ...but with it, the length now and the cost duration must be sent.
  assert.equal(isPeek(peek(), true), false);
  assert.equal(isPeek(peek({ effectiveMinutes: 6 }), true), false);
  assert.equal(isPeek(peek({ bonusPenaltyDays: 4 }), true), false);
  assert.ok(isPeek(peek({ effectiveMinutes: 6, bonusPenaltyDays: 4 }), true));
  for (const bad of [
    peek({ effectiveMinutes: 0 }),
    peek({ effectiveMinutes: 31 }),
    peek({ effectiveMinutes: 2.5 }),
    peek({ bonusPenaltyDays: 0 }),
    peek({ bonusPenaltyDays: 15 }),
    peek({ penalties: {} as unknown as [] }),
    peek({ penalties: [{ minutes: 0, expiresAt: inMinutes(60) }] }),
    peek({ penalties: [{ minutes: 31, expiresAt: inMinutes(60) }] }),
    peek({ penalties: [{ minutes: 2, expiresAt: "Friday" }] }),
    peek({ pendingBonusPenaltyDays: { value: 0, effectiveAt: inMinutes(1) } }),
    peek({ pendingBonusPenaltyDays: { value: 3, effectiveAt: "soon" } }),
    peek({
      activePeeks: [
        {
          groupID: "news",
          startedAt: inMinutes(0),
          endsAt: inMinutes(6),
          bonus: "yes" as unknown as boolean,
        },
      ],
    }),
  ])
    assert.equal(isPeek(bad), false, JSON.stringify(bad));
  // A snapshot: the capability decides whether the fields are required.
  const s = withPeek(previewSnapshot());
  assert.ok(isSnapshot(s));
  s.capabilities = [...s.capabilities, "bonusPeek"];
  assert.equal(isSnapshot(s), false);
  s.peek = full;
  assert.ok(isSnapshot(s));
});

test("group bonus offers and bonus-peek bypasses are validated", () => {
  const s = withPeek(previewSnapshot());
  s.capabilities = [...s.capabilities, "bonusPeek"];
  s.peek = peek({ effectiveMinutes: 8, bonusPenaltyDays: 4 });
  s.groups[0].peekEligible = { ok: false, reason: "Next peek later" };
  s.groups[0].bonusPeek = { ok: true, minutes: 8, cost: 2 };
  s.groups[1].peekEligible = { ok: true };
  s.groups[1].bonusPeek = {
    ok: false,
    reason: "Your regular peek is available.",
    minutes: 8,
    cost: 2,
  };
  s.bypasses.push({
    id: "bp",
    groupID: "news",
    groupName: "News & opinion",
    startedAt: inMinutes(-3),
    endsAt: inMinutes(5),
    reason: "bonusPeek",
    bonusCostMinutes: 2,
  });
  const read = readSnapshot(s);
  assert.ok(read);
  assert.deepEqual(read.dropped, []);
  assert.equal(reasonLabels.bonusPeek, "Bonus peek");
  for (const change of [
    (g: any) => (g.bonusPeek = { ok: "yes", minutes: 8, cost: 2 }),
    (g: any) => (g.bonusPeek = { ok: true, minutes: 0, cost: 1 }),
    (g: any) => (g.bonusPeek = { ok: true, minutes: 8, cost: 7 }),
    (g: any) => (g.bonusPeek = { ok: true, minutes: 8 }),
    (g: any) => (g.bonusPeek = { ok: false, reason: 3, minutes: 8, cost: 2 }),
    (g: any) => (g.bonusPeek = null),
  ]) {
    const t = withPeek(previewSnapshot());
    change(t.groups[0]);
    assert.deepEqual(readSnapshot(t)!.dropped, [t.groups[0].name]);
  }
  for (const cost of [0, 31, 1.5, "2"]) {
    const t = withPeek(previewSnapshot());
    t.bypasses = [
      { ...s.bypasses.at(-1)!, bonusCostMinutes: cost as number },
    ];
    assert.equal(isSnapshot(t), false, String(cost));
  }
});

test("the preview host runs bonus peeks: only once the regular one is used, with a cost that comes back", async () => {
  const host = createPreviewAdapter();
  let s = (await host.send({ type: "snapshot" })).snapshot!;
  assert.ok(s.capabilities.includes("bonusPeek"));
  assert.ok(isSnapshot(s));
  assert.equal(s.peek?.effectiveMinutes, 8);
  assert.equal(s.peek?.bonusPenaltyDays, 4);
  assert.equal(s.peek?.penalties, undefined);
  let news = s.groups.find((g) => g.id === "news")!;
  // The regular peek is available, so no bonus one.
  assert.deepEqual(news.bonusPeek, {
    ok: false,
    reason: "Your regular peek is available.",
    minutes: 8,
    cost: 2,
  });
  await assert.rejects(
    host.send({ type: "useBonusPeek", revision: s.revision, groupID: "news" }),
    /regular peek/,
  );
  s = (
    await host.send({ type: "usePeek", revision: s.revision, groupID: "news" })
  ).snapshot!;
  // While its regular peek runs: no bonus either.
  assert.equal(s.groups.find((g) => g.id === "news")!.bonusPeek?.ok, false);
  // Nine minutes on the peek has ended and the regular one is used: now a
  // bonus peek is offered. (The fixture reads the clock from Date.now.)
  const realNow = Date.now;
  let t = s;
  const host2 = host;
  try {
    const later = realNow() + 9 * 60_000;
    Date.now = () => later;
    t = (await host2.send({ type: "snapshot" })).snapshot!;
    news = t.groups.find((g) => g.id === "news")!;
    assert.equal(news.peekEligible?.ok, false);
    {
      assert.deepEqual(news.bonusPeek, { ok: true, minutes: 8, cost: 2 });
      t = (
        await host2.send({
          type: "useBonusPeek",
          revision: t.revision,
          groupID: "news",
        })
      ).snapshot!;
      assert.ok(isSnapshot(t));
      const running = t.peek?.activePeeks?.find((a) => a.groupID === "news");
      assert.equal(running?.bonus, true);
      assert.equal(t.peek?.effectiveMinutes, 6);
      assert.equal(t.peek?.minutes, 8);
      assert.equal(t.peek?.penalties?.length, 1);
      assert.equal(t.peek?.penalties?.[0].minutes, 2);
      assert.equal(
        Date.parse(t.peek!.penalties![0].expiresAt),
        later + 4 * 86_400_000,
      );
      const bypass = t.bypasses.at(-1)!;
      assert.equal(bypass.reason, "bonusPeek");
      assert.equal(bypass.bonusCostMinutes, 2);
      // The regular peek's timer was not reset by the bonus one.
      assert.equal(
        t.groups.find((g) => g.id === "news")!.peekAvailableAt,
        news.peekAvailableAt,
      );
    }
    // A longer cost duration applies now; a shorter one waits and can be cancelled.
    t = (
      await host2.send({
        type: "setPeekSettings",
        revision: t.revision,
        minutes: 8,
        intervalHours: 8,
        bonusPenaltyDays: 6,
      })
    ).snapshot!;
    assert.equal(t.peek?.bonusPenaltyDays, 6);
    assert.equal(t.peek?.pendingBonusPenaltyDays, undefined);
    t = (
      await host2.send({
        type: "setPeekSettings",
        revision: t.revision,
        minutes: 8,
        intervalHours: 8,
        bonusPenaltyDays: 2,
      })
    ).snapshot!;
    assert.equal(t.peek?.bonusPenaltyDays, 6);
    assert.equal(t.peek?.pendingBonusPenaltyDays?.value, 2);
    assert.equal(t.peek?.pending, undefined, "Only the days are waiting");
    // Absent keeps it.
    t = (
      await host2.send({
        type: "setPeekSettings",
        revision: t.revision,
        minutes: 7,
        intervalHours: 8,
      })
    ).snapshot!;
    assert.equal(t.peek?.pendingBonusPenaltyDays?.value, 2);
    t = (await host2.send({ type: "cancelPeekChange", revision: t.revision }))
      .snapshot!;
    assert.equal(t.peek?.pendingBonusPenaltyDays, undefined);
    assert.ok(isSnapshot(t));
  } finally {
    Date.now = realNow;
  }
});

// ---- Confirming a stricter peek setting ----

test("peek settings loosen after 4 days", () => {
  assert.equal(peekLooseningDelayDays, 4);
});

test("stricter peek settings are confirmed; looser ones are not", () => {
  const now = { minutes: 8, intervalHours: 8, bonusPenaltyDays: 4 };
  // Each stricter part names its change.
  assert.deepEqual(peekStricterConfirmation(now, { minutes: 6, intervalHours: 8 }), {
    title: "Make peeks stricter?",
    stricter: ["Peeks become 6 min (from 8)."],
    waiting: [],
    note: "This applies now. Making it less strict again takes 4 days.",
  });
  assert.deepEqual(
    peekStricterConfirmation(now, { minutes: 8, intervalHours: 12 })?.stricter,
    ["Time between peeks becomes 12 h (from 8 h)."],
  );
  assert.deepEqual(
    peekStricterConfirmation(now, { minutes: 8, intervalHours: 8, bonusPenaltyDays: 6 })
      ?.stricter,
    ["Bonus peek costs last 6 days (from 4)."],
  );
  // Looser, or the same as in force: no dialog.
  assert.equal(peekStricterConfirmation(now, { minutes: 10, intervalHours: 8 }), null);
  assert.equal(peekStricterConfirmation(now, { minutes: 8, intervalHours: 6 }), null);
  assert.equal(
    peekStricterConfirmation(now, { minutes: 8, intervalHours: 8, bonusPenaltyDays: 2 }),
    null,
  );
  assert.equal(peekStricterConfirmation(now, { minutes: 8, intervalHours: 8 }), null);
  // Mixed: the stricter parts are confirmed and the looser ones named as waiting.
  const mixed = peekStricterConfirmation(now, {
    minutes: 15,
    intervalHours: 12,
    bonusPenaltyDays: 2,
  });
  assert.deepEqual(mixed?.stricter, ["Time between peeks becomes 12 h (from 8 h)."]);
  assert.deepEqual(mixed?.waiting, [
    "Longer peeks (15 min) wait 4 days.",
    "Shorter-lasting bonus peek costs (2 days) wait 4 days.",
  ]);
  assert.deepEqual(
    peekStricterConfirmation(now, { minutes: 5, intervalHours: 6 })?.waiting,
    ["A shorter time between peeks (6 h) waits 4 days."],
  );
  // Without bonusPenaltyDays the request keeps the waiting value, as the host does.
  const waitingDays = {
    ...now,
    bonusPenaltyDays: 6,
    pendingBonusPenaltyDays: { value: 2, effectiveAt: inMinutes(60) },
  };
  assert.deepEqual(
    peekStricterConfirmation(waitingDays, { minutes: 7, intervalHours: 8 }),
    {
      title: "Make peeks stricter?",
      stricter: ["Peeks become 7 min (from 8)."],
      waiting: ["Shorter-lasting bonus peek costs (2 days) wait 4 days."],
      note: "This applies now. Making it less strict again takes 4 days.",
    },
  );
  // A host without bonus peeks: days are never compared.
  assert.equal(
    peekStricterConfirmation({ minutes: 8, intervalHours: 8 }, {
      minutes: 8,
      intervalHours: 8,
      bonusPenaltyDays: 9,
    }),
    null,
  );
  // Several stricter parts at once.
  assert.deepEqual(
    peekStricterConfirmation(now, { minutes: 6, intervalHours: 12, bonusPenaltyDays: 6 })
      ?.stricter,
    [
      "Peeks become 6 min (from 8).",
      "Time between peeks becomes 12 h (from 8 h).",
      "Bonus peek costs last 6 days (from 4).",
    ],
  );
});

test("the header's peek note stays two short lines, however many costs", () => {
  // Wednesday night; the costs come back on Friday.
  const now = new Date(2026, 11, 16, 22, 0);
  const at = (h: number, m: number) => new Date(2026, 11, 18, h, m).toISOString();
  const p = peek({
    minutes: 5,
    effectiveMinutes: 2,
    intervalHours: 23,
    penalties: [
      { minutes: 1, expiresAt: at(12, 15) },
      { minutes: 1, expiresAt: at(17, 8) },
      { minutes: 1, expiresAt: at(14, 24) },
      { minutes: 4, expiresAt: new Date(2026, 11, 16, 21, 0).toISOString() },
    ],
  });
  assert.equal(peekTermsText(p), "2 min each (5 set) · every 23 h");
  assert.equal(peekTermsText(peek()), "8 min each · every 8 h");
  assert.equal(peekPenaltySummaryText(p, now), `3 min, last back ${moment(at(17, 8), now, true)}`);
  assert.match(peekPenaltySummaryText(p, now)!, /^3 min, last back Fri 5:08\sPM$/);
  assert.equal(
    peekPenaltySummaryText(peek({ penalties: [{ minutes: 2, expiresAt: at(12, 15) }] }), now),
    `2 min, back ${moment(at(12, 15), now, true)}`,
  );
  assert.equal(peekPenaltySummaryText(peek(), now), null);
});

test("a peek that is not open yet says so and shows no countdown", () => {
  const now = new Date();
  const at = (m: number) => inMinutes(m, now.getTime());
  const groups = [
    { id: "social", name: "Social" },
    { id: "news", name: "News" },
  ];
  const opening = {
    groupID: "social",
    startedAt: at(0),
    endsAt: at(5),
    opening: true,
  };
  const one = peek({ activePeeks: [opening] });
  assert.ok(isPeek(one));
  assert.equal(activePeekText(one, groups, now), "Opening Social…");
  assert.equal(activePeekEndText(one, now), "Not open yet on this device.");
  const g = previewSnapshot().groups.find((x) => x.id === "social")!;
  assert.deepEqual(groupPeekState(g, [opening], now), {
    kind: "running",
    text: "Opening…",
  });
  const both = peek({
    activePeeks: [
      opening,
      { groupID: "news", startedAt: at(-2), endsAt: at(3) },
    ],
  });
  assert.equal(
    activePeekText(both, groups, now),
    "Peeks · Social opening…, News 3 min",
  );
  assert.equal(
    isPeek(
      peek({
        activePeeks: [{ ...opening, opening: "yes" as unknown as boolean }],
      }),
    ),
    false,
  );
});

test("during downtime no next peek time is promised, and endless downtime says so", () => {
  const now = new Date(2026, 6, 8, 23, 0);
  const p = peek({
    availableCount: 0,
    nextPeekAt: inMinutes(30, now.getTime()),
    inDowntimeUntil: inMinutes(480, now.getTime()),
  });
  assert.equal(peekHeaderText(p, now), "No peeks in downtime");
  assert.equal(
    downtimeUntilText({ inDowntimeUntil: inMinutes(7 * 1440, now.getTime()) }, now),
    "Peek downtime all week",
  );
});

test("an end on another day than its start never reads as a bare or relative time", () => {
  const now = new Date(2026, 6, 8, 12, 0);
  const at = (d: number, h: number) => new Date(2026, 6, d, h).toISOString();
  assert.equal(endMoment(at(20, 17), at(20, 9), now), moment(at(20, 17), new Date(2026, 6, 20, 9)));
  assert.equal(endMoment(at(21, 9), at(20, 9), now), moment(at(21, 9), now));
  assert.doesNotMatch(endMoment(at(21, 9), at(20, 9), now), /tomorrow/);
});
