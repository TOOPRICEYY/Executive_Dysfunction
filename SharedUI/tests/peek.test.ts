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
  activePeekText,
  nextPeekText,
  peekAvailability,
  peekButtonText,
  peekChoices,
  peekHourChoices,
  peekMinuteChoices,
  peekMinutesLeft,
  peekPendingText,
  peekRowLabel,
  peekSummary,
} from "../src/peek.ts";

const inMinutes = (m: number, from = Date.now()) =>
  new Date(from + m * 60_000).toISOString();
function peek(extra: Partial<Peek> = {}): Peek {
  return { minutes: 8, intervalHours: 8, ...extra };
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

test("availability, the header and the next-peek line come from the host", () => {
  assert.deepEqual(peekAvailability(peek()), { usable: true });
  assert.equal(peekButtonText(peek()), "Peek · 8 min");
  const later = new Date(2026, 11, 12, 21, 40);
  const now = new Date(2026, 11, 12, 14, 0);
  const waiting = peek({
    availableAt: later.toISOString(),
    unavailableReason: "One peek every 8 hours.",
  });
  assert.deepEqual(peekAvailability(waiting), {
    usable: false,
    reason: "One peek every 8 hours.",
  });
  assert.equal(
    nextPeekText(waiting, now),
    `Next peek ${moment(later.toISOString(), now, true)}`,
  );
  assert.match(nextPeekText(waiting, now)!, /^Next peek at /);
  assert.equal(nextPeekText(peek(), now), null);
  // availableAt alone still means "not now".
  assert.deepEqual(peekAvailability(peek({ availableAt: inMinutes(60) })), {
    usable: false,
    reason: undefined,
  });
  const active = {
    groupIDs: ["news"],
    startedAt: inMinutes(-1),
    endsAt: inMinutes(7),
  };
  assert.equal(
    peekAvailability(peek({ active })).reason,
    "A peek is running on this device.",
  );
});

test("row labels, choices and the chooser's summary", () => {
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
  const now = new Date(2026, 11, 12, 18, 30);
  assert.equal(
    peekSummary({
      names: ["Social"],
      minutes: 8,
      intervalHours: 8,
      platform: "ios",
      now,
    }),
    `Social stops blocking on this iPhone until ${moment(inMinutes(8, now.getTime()), now)}, then blocking comes back on its own. Your next peek is 8 hours after this one starts.`,
  );
  assert.match(
    peekSummary({
      names: ["A", "B"],
      minutes: 5,
      intervalHours: 1,
      platform: "windows",
      now,
    }),
    /^A and B stop blocking on this PC .* next peek is 1 hour after/,
  );
});

test("the running peek counts down in whole minutes, rounded up", () => {
  const start = new Date(2026, 11, 12, 18, 30);
  const endsAt = new Date(start.getTime() + 8 * 60_000).toISOString();
  const p = peek({
    active: { groupIDs: ["social"], startedAt: start.toISOString(), endsAt },
  });
  const groups = [{ id: "social", name: "Social" }];
  assert.equal(activePeekText(peek(), groups, start), null);
  assert.equal(activePeekText(p, groups, start), "Peek · Social · 8 min left");
  const at = (ms: number) => new Date(start.getTime() + ms);
  assert.equal(
    activePeekText(p, groups, at(2 * 60_000 + 1)),
    "Peek · Social · 6 min left",
  );
  assert.equal(peekMinutesLeft(endsAt, at(8 * 60_000 - 1)), 1);
  assert.equal(
    activePeekText(p, groups, at(9 * 60_000)),
    "Peek · Social · ending now",
  );
  assert.equal(
    activePeekText(
      peek({ active: { ...p.active!, groupIDs: ["social", "gone"] } }),
      groups,
      start,
    ),
    "Peek · Social, 1 more · 8 min left",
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
    groupIDs: ["news"],
    startedAt: inMinutes(0),
    endsAt: inMinutes(30),
  };
  assert.ok(
    isPeek(
      peek({
        minutes: 30,
        intervalHours: 1,
        availableAt: inMinutes(60),
        unavailableReason: "Running.",
        pending: { minutes: 10, intervalHours: 6, effectiveAt: inMinutes(1) },
        active,
      }),
    ),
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
    peek({ availableAt: "soon" }),
    peek({ unavailableReason: 1 as unknown as string }),
    peek({
      pending: { minutes: 31, intervalHours: 6, effectiveAt: inMinutes(1) },
    }),
    peek({
      pending: { minutes: 5, intervalHours: 0, effectiveAt: inMinutes(1) },
    }),
    peek({ pending: { minutes: 5, intervalHours: 6, effectiveAt: "x" } }),
    peek({ active: { ...active, groupIDs: [] } }),
    peek({ active: { ...active, endsAt: inMinutes(31) } }),
    peek({ active: { ...active, startedAt: "now" } }),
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
  ]) {
    const t = withPeek(previewSnapshot());
    change(t.groups[0]);
    assert.deepEqual(readSnapshot(t)!.dropped, [t.groups[0].name]);
  }
});

test("the preview host runs peeks: use, refuse, interval, delayed loosening and cancel", async () => {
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
  await assert.rejects(
    host.send({ type: "usePeek", revision: s.revision, groupIDs: ["video"] }),
    /Video/,
  );
  s = (
    await host.send({
      type: "usePeek",
      revision: s.revision,
      groupIDs: ["news"],
    })
  ).snapshot!;
  assert.ok(isSnapshot(s));
  assert.ok(s.peek?.active);
  assert.ok(s.peek?.availableAt);
  assert.ok(s.peek?.unavailableReason);
  const peeked = s.groups.find((g) => g.id === "news")!;
  assert.equal(peeked.status, "suspended");
  assert.match(peeked.now!.headline, /^Peek until /);
  assert.equal(peeked.peekEligible?.ok, false);
  assert.equal(s.bypasses.at(-1)?.reason, "peek");
  await assert.rejects(
    host.send({ type: "usePeek", revision: s.revision, groupIDs: ["news"] }),
    /running/,
  );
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
