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
  groupNow,
  moment,
  reasonLabels,
} from "../src/presentation.ts";
import {
  activePeekEndText,
  activePeekText,
  groupPeekState,
  nextPeekText,
  peekChoices,
  peekChooserGroups,
  peekHeaderText,
  peekHourChoices,
  peekMinuteChoices,
  peekMinutesLeft,
  peekPendingText,
  peekRowLabel,
  peekRuleText,
  peekSummary,
  runningPeeks,
} from "../src/peek.ts";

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
  // Longer peeks wait 7 days; shorter ones apply now.
  s = (
    await host.send({
      type: "setPeekSettings",
      revision: s.revision,
      minutes: 10,
      intervalHours: 6,
    })
  ).snapshot!;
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
