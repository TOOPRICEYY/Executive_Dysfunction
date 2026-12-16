import { test } from "node:test";
import assert from "node:assert/strict";
import { isHallPass, isSnapshot, readSnapshot } from "../src/contract.ts";
import type { Group, HallPass, Snapshot } from "../src/contract.ts";
import { previewSnapshot, createPreviewAdapter } from "../src/preview.ts";
import {
  accessOffer,
  groupNow,
  moment,
  reasonLabels,
} from "../src/presentation.ts";
import {
  activeHallPassText,
  dayPhrase,
  deviceWord,
  hallPassAvailability,
  hallPassButtonText,
  hallPassChoices,
  hallPassDurationText,
  hallPassSummary,
  joinNames,
  nextBackText,
  pendingPerWeekText,
  reasonCounter,
} from "../src/hall-pass.ts";

const inMinutes = (m: number, from = Date.now()) =>
  new Date(from + m * 60_000).toISOString();
function pass(extra: Partial<HallPass> = {}): HallPass {
  return {
    perWeek: 2,
    left: 2,
    durations: [30, 60, 120, 240, 480],
    minimumReason: 20,
    ...extra,
  };
}
function withPass(s: Snapshot, hp: HallPass = pass()): Snapshot {
  s.capabilities = [...s.capabilities, "hallPass"];
  s.hallPass = hp;
  return s;
}

test("names join naturally and devices are named by platform", () => {
  assert.equal(joinNames([]), "");
  assert.equal(joinNames(["Social"]), "Social");
  assert.equal(joinNames(["Social", "News"]), "Social and News");
  assert.equal(joinNames(["A", "B", "C"]), "A, B and C");
  assert.equal(deviceWord("ios"), "iPhone");
  assert.equal(deviceWord("macos"), "Mac");
  assert.equal(deviceWord("windows"), "PC");
  assert.equal(deviceWord("preview"), "device");
});

test("durations read as the dialog labels them", () => {
  assert.deepEqual([30, 60, 120, 240, 480].map(hallPassDurationText), [
    "30 min",
    "1 hour",
    "2 hours",
    "4 hours",
    "8 hours",
  ]);
  assert.equal(hallPassDurationText(90), "1 hour 30 min");
});

test("the counter counts trimmed characters, not words, and turns satisfied at 20", () => {
  assert.deepEqual(reasonCounter(""), {
    text: "0 / 20 characters minimum",
    ok: false,
  });
  assert.deepEqual(reasonCounter("   twelve chars   "), {
    text: "12 / 20 characters minimum",
    ok: false,
  });
  // One long word is enough; spaces at the ends do not count.
  assert.deepEqual(reasonCounter("  abcdefghijklmnopqrst  "), {
    text: "20 characters · long enough",
    ok: true,
  });
  assert.equal(reasonCounter("x".repeat(19)).ok, false);
  // An emoji with a skin tone is one character.
  assert.equal(reasonCounter("👍🏽".repeat(20)).ok, true);
  assert.equal(reasonCounter("abc", 3).ok, true);
});

test("the summary says what one pass spends, which groups stop, where and until when", () => {
  const now = new Date(2026, 11, 12, 16, 30);
  const until = moment(inMinutes(120, now.getTime()), now);
  assert.equal(
    hallPassSummary({
      hallPass: { left: 2, perWeek: 2 },
      names: ["Social", "News"],
      platform: "ios",
      minutes: 120,
      now,
    }),
    `Uses 1 of your 2 hall passes this week. Social and News stop blocking on this iPhone until ${until}. Your other devices keep blocking.`,
  );
  assert.match(
    hallPassSummary({
      hallPass: { left: 1, perWeek: 2 },
      names: ["Social"],
      platform: "macos",
      minutes: 30,
      now,
    }),
    /^Uses your last hall pass this week\. Social stops blocking on this Mac until /,
  );
  assert.match(
    hallPassSummary({
      hallPass: { left: 2, perWeek: 3 },
      names: ["A", "B", "C"],
      platform: "windows",
      minutes: 60,
      now,
    }),
    /^Uses 1 of the 2 hall passes you have left this week\. A, B and C stop blocking on this PC/,
  );
  // Ending after midnight says so.
  const late = new Date(2026, 11, 12, 22, 0);
  assert.match(
    hallPassSummary({
      hallPass: { left: 2, perWeek: 2 },
      names: ["Social"],
      platform: "preview",
      minutes: 240,
      now: late,
    }),
    /on this device until tomorrow /,
  );
});

test("the checklist puts blocking groups first and disables only what the host refuses", () => {
  const s = previewSnapshot();
  const [news, social, video] = s.groups;
  video.status = "allowed";
  video.now = { state: "idle", headline: "No blocks in the next week" };
  news.status = "blocking";
  news.now = { state: "blocking", headline: "Blocking now" };
  news.hallPassEligible = { ok: true };
  social.status = "lockdown";
  social.now = { state: "lockdown", headline: "Locked down" };
  social.hallPassEligible = { ok: false, reason: "Held by a lockdown" };
  delete video.hallPassEligible;
  const choices = hallPassChoices([video, social, news]);
  assert.deepEqual(
    choices.map((c) => [c.group.id, c.disabled, c.reason]),
    [
      ["social", true, "Held by a lockdown"],
      ["news", false, undefined],
      // Not judged by the host: left choosable; the host checks on use.
      ["video", false, undefined],
    ],
  );
  video.hallPassEligible = { ok: false };
  assert.equal(
    hallPassChoices([video])[0].reason,
    "A hall pass cannot pause this group.",
  );
});

test("availability, the header text and the next-back line come from the host's numbers", () => {
  assert.deepEqual(hallPassAvailability(pass()), { usable: true });
  assert.equal(hallPassButtonText(pass({ left: 1 })), "Hall pass · 1 left");
  assert.deepEqual(
    hallPassAvailability(
      pass({ left: 0, unavailableReason: "No hall passes left until Sat." }),
    ),
    { usable: false, reason: "No hall passes left until Sat." },
  );
  assert.equal(
    hallPassAvailability(pass({ left: 0 })).reason,
    "No hall passes left right now.",
  );
  assert.equal(
    hallPassAvailability(pass({ perWeek: 0, left: 0 })).reason,
    "Hall passes are set to 0 a week.",
  );
  const active = {
    groupIDs: ["news"],
    startedAt: inMinutes(-5),
    endsAt: inMinutes(55),
    reason: "Reading the long article for work",
  };
  assert.equal(hallPassAvailability(pass({ active })).usable, false);
  // The host's own words win over the fallback.
  assert.equal(
    hallPassAvailability(pass({ active, unavailableReason: "One at a time." }))
      .reason,
    "One at a time.",
  );
  const now = new Date(2026, 11, 12, 12, 0);
  const back = new Date(2026, 11, 14, 15, 10).toISOString();
  assert.equal(nextBackText(pass(), now), null);
  assert.equal(
    nextBackText(pass({ left: 1, nextBackAt: back }), now),
    `Next back ${moment(back, now)}`,
  );
});

test("a pending raise reads as when it goes up", () => {
  const now = new Date(2026, 11, 12, 12, 0);
  assert.equal(pendingPerWeekText(pass(), now), null);
  const soon = new Date(2026, 11, 14, 15, 10).toISOString();
  assert.equal(
    pendingPerWeekText(
      pass({ pendingPerWeek: { value: 3, effectiveAt: soon } }),
      now,
    ),
    `Goes up to 3 on ${moment(soon, now)}`,
  );
  assert.match(
    dayPhrase(new Date(2026, 11, 19, 12, 0).toISOString(), now),
    /^on Dec 19, /,
  );
  assert.match(
    dayPhrase(new Date(2026, 11, 12, 18, 0).toISOString(), now),
    /^at /,
  );
  assert.match(
    dayPhrase(new Date(2026, 11, 13, 9, 0).toISOString(), now),
    /^tomorrow /,
  );
});

test("the running pass's banner names its groups and its end", () => {
  const now = new Date(2026, 11, 12, 16, 0);
  const endsAt = new Date(2026, 11, 12, 18, 30).toISOString();
  const groups = [
    { id: "social", name: "Social" },
    { id: "news", name: "News" },
  ];
  const active = {
    groupIDs: ["social", "news"],
    startedAt: now.toISOString(),
    endsAt,
    reason: "Posting the event photos for the club",
  };
  assert.equal(activeHallPassText(pass(), groups, now), null);
  assert.equal(
    activeHallPassText(pass({ active }), groups, now),
    `Hall pass · Social, News · until ${moment(endsAt, now)}`,
  );
  assert.match(
    activeHallPassText(
      pass({ active: { ...active, groupIDs: ["social", "gone"] } }),
      groups,
      now,
    )!,
    /^Hall pass · Social, 1 more · until /,
  );
});

test("a hall-passed group reads as such, is not blocking and offers no access step", () => {
  const s = previewSnapshot();
  const g: Group = s.groups[0];
  const until = inMinutes(90);
  g.status = "suspended";
  g.hallPassUntil = until;
  g.now = { state: "paused", changesAt: until, headline: "Paused" };
  g.suspendedUntil = until;
  const now = groupNow(g);
  assert.equal(now.state, "paused");
  assert.equal(now.headline, `Hall pass until ${moment(until)}`);
  // Not temporary access: no "Resume blocking" or "Cancel request".
  assert.equal(accessOffer(g), null);
  // The host's status stays the authority: blocking again reads as blocking.
  g.status = "blocking";
  g.now = { state: "blocking", headline: "Blocking now" };
  assert.equal(groupNow(g).headline, "Blocking now");
  assert.equal(reasonLabels.hallPass, "Hall pass");
});

test("the contract accepts hall passes and rejects malformed ones", () => {
  assert.ok(isHallPass(pass()));
  const active = {
    groupIDs: ["news"],
    startedAt: inMinutes(0),
    endsAt: inMinutes(480),
    reason: "Twenty characters or so",
  };
  assert.ok(
    isHallPass(
      pass({
        left: 1,
        nextBackAt: inMinutes(60),
        pendingPerWeek: { value: 3, effectiveAt: inMinutes(7 * 1440) },
        unavailableReason: "One running.",
        active,
      }),
    ),
  );
  for (const bad of [
    null,
    "pass",
    pass({ perWeek: 8 }),
    pass({ left: 3 }),
    pass({ left: -1 }),
    pass({ perWeek: 1.5 }),
    pass({ durations: [45] }),
    pass({ durations: [30, 30, 60, 120, 240, 480] }),
    pass({ minimumReason: 0 }),
    pass({ nextBackAt: "soon" }),
    pass({ pendingPerWeek: { value: 9, effectiveAt: inMinutes(1) } }),
    pass({ unavailableReason: 3 as unknown as string }),
    pass({ active: { ...active, groupIDs: [] } }),
    pass({ active: { ...active, endsAt: inMinutes(481) } }),
    pass({ active: { ...active, reason: 5 as unknown as string } }),
    { ...pass(), durations: undefined },
  ])
    assert.equal(isHallPass(bad), false, JSON.stringify(bad));
  const s = withPass(previewSnapshot());
  assert.ok(isSnapshot(s));
  s.hallPass = pass({ left: 9 });
  assert.equal(isSnapshot(s), false);
});

test("group hall-pass fields and hall-pass bypasses are validated", () => {
  const s = withPass(previewSnapshot());
  s.groups[0].hallPassAllowed = false;
  s.groups[0].hallPassEligible = { ok: false, reason: "Held by a lockdown" };
  s.groups[1].hallPassEligible = { ok: true };
  s.groups[1].hallPassUntil = inMinutes(30);
  s.bypasses.push({
    id: "hp",
    groupID: "news",
    groupName: "News & opinion",
    startedAt: inMinutes(-30),
    endsAt: inMinutes(30),
    reason: "hallPass",
    explanation: "Checking the train strike news",
  });
  const read = readSnapshot(s);
  assert.ok(read);
  assert.deepEqual(read.dropped, []);
  for (const change of [
    (g: any) => (g.hallPassAllowed = "yes"),
    (g: any) => (g.hallPassEligible = { ok: "no" }),
    (g: any) => (g.hallPassEligible = { ok: false, reason: 4 }),
    (g: any) => (g.hallPassEligible = null),
    (g: any) => (g.hallPassUntil = "later"),
  ]) {
    const t = withPass(previewSnapshot());
    change(t.groups[0]);
    assert.deepEqual(readSnapshot(t)!.dropped, [t.groups[0].name]);
  }
  const bad = structuredClone(s);
  (bad.bypasses.at(-1) as any).explanation = 7;
  assert.equal(isSnapshot(bad), false);
  const unknown = structuredClone(s);
  (unknown.bypasses.at(-1) as any).reason = "freePass";
  assert.equal(isSnapshot(unknown), false);
});

test("the preview host runs hall passes: use, refuse, end, delayed raise and cancel", async () => {
  const host = createPreviewAdapter();
  let s = (await host.send({ type: "snapshot" })).snapshot!;
  assert.ok(s.capabilities.includes("hallPass"));
  assert.ok(isSnapshot(s));
  assert.equal(s.hallPass?.left, 2);
  const video = s.groups.find((g) => g.id === "video")!;
  assert.deepEqual(video.hallPassEligible, {
    ok: false,
    reason: "Hall passes are off for this group",
  });
  await assert.rejects(
    host.send({
      type: "useHallPass",
      revision: s.revision,
      groupIDs: ["news"],
      minutes: 60,
      reason: "too short",
    }),
    /at least 20 characters/,
  );
  await assert.rejects(
    host.send({
      type: "useHallPass",
      revision: s.revision,
      groupIDs: ["video"],
      minutes: 60,
      reason: "Watching the conference talk replay",
    }),
    /off for this group/,
  );
  const used = await host.send({
    type: "useHallPass",
    revision: s.revision,
    groupIDs: ["news"],
    minutes: 60,
    reason: "  Reading the election results tonight  ",
  });
  s = used.snapshot!;
  assert.ok(isSnapshot(s));
  assert.equal(s.hallPass?.left, 1);
  assert.equal(
    s.hallPass?.active?.reason,
    "Reading the election results tonight",
  );
  assert.ok(s.hallPass?.unavailableReason);
  assert.ok(s.hallPass?.nextBackAt);
  const news = s.groups.find((g) => g.id === "news")!;
  assert.equal(news.status, "suspended");
  assert.match(news.now!.headline, /^Hall pass until /);
  assert.equal(s.bypasses.at(-1)?.reason, "hallPass");
  assert.equal(
    s.bypasses.at(-1)?.explanation,
    "Reading the election results tonight",
  );
  s = (await host.send({ type: "endHallPass", revision: s.revision }))
    .snapshot!;
  assert.equal(s.hallPass?.active, undefined);
  assert.equal(s.hallPass?.left, 1, "ending early does not give it back");
  assert.equal(s.groups.find((g) => g.id === "news")!.hallPassUntil, undefined);
  // Raising waits 7 days; lowering applies now.
  s = (
    await host.send({
      type: "setHallPassesPerWeek",
      revision: s.revision,
      value: 3,
    })
  ).snapshot!;
  assert.equal(s.hallPass?.perWeek, 2);
  assert.equal(s.hallPass?.pendingPerWeek?.value, 3);
  s = (await host.send({ type: "cancelHallPassChange", revision: s.revision }))
    .snapshot!;
  assert.equal(s.hallPass?.pendingPerWeek, undefined);
  s = (
    await host.send({
      type: "setHallPassesPerWeek",
      revision: s.revision,
      value: 1,
    })
  ).snapshot!;
  assert.equal(s.hallPass?.perWeek, 1);
  assert.equal(s.hallPass?.left, 0);
  assert.ok(isSnapshot(s));
});

test("a hall pass that is not open yet shows no end time", () => {
  const now = new Date();
  const active = {
    groupIDs: ["social"],
    startedAt: now.toISOString(),
    endsAt: inMinutes(60),
    reason: "Posting the event photos for the club",
    opening: true,
  };
  assert.ok(isHallPass(pass({ active })));
  assert.equal(
    activeHallPassText(
      pass({ active }),
      [{ id: "social", name: "Social" }],
      now,
    ),
    "Hall pass · Opening Social…",
  );
});
