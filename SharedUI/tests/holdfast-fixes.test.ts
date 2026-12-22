import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { Slot, Snapshot } from "../src/contract.ts";
import { isSnapshot } from "../src/contract.ts";
import { previewSnapshot } from "../src/preview.ts";
import { mergeRanges, rangeText, weeklyMinutes } from "../src/schedule.ts";
import { groupUnlock, lockTitle } from "../src/controls.ts";
import {
  applicationSummaryText,
  canExtendAccess,
  nextLine,
  nowHeadline,
  retreatAccessOffer,
  targetSummary,
} from "../src/presentation.ts";

const slot = (
  weekdays: number[],
  startMinutes: number,
  endMinutes: number,
  id = `${weekdays.join("")}-${startMinutes}-${endMinutes}`,
): Slot => ({ id, weekdays, startMinutes, endMinutes });

test("weekly minutes count each minute once, so allowed time never goes negative", () => {
  // Two ranges sharing an hour, and an overnight tail over a morning range.
  const overlapping = [
    slot([2], 540, 720),
    slot([2], 660, 780),
    slot([2], 1320, 120),
    slot([3], 60, 180),
  ];
  assert.equal(weeklyMinutes(overlapping), 240 + 120 + 180);
  // Every day blocked twice over is still one week, not two.
  const all = [1, 2, 3, 4, 5, 6, 7];
  const twice = [slot(all, 0, 1440, "a"), slot(all, 0, 0, "b")];
  assert.equal(weeklyMinutes(twice), 7 * 1440);
  assert.ok(7 * 1440 - weeklyMinutes(twice) >= 0);
});

test("all-day ranges written 0–0 and 0–1440 merge into one", () => {
  const ranges = mergeRanges([slot([2], 0, 0, "a"), slot([3], 0, 1440, "b")]);
  assert.equal(ranges.length, 1);
  assert.deepEqual(ranges[0].weekdays, [2, 3]);
  assert.equal(ranges[0].endMinutes, 1440);
  assert.equal(rangeText(ranges[0]), "Mon, Tue all day");
});

test("a lock reads from the host's live unlock, not a stale editable copy", () => {
  const g = previewSnapshot().groups[0];
  const locked = {
    ...g,
    changePolicy: { ...g.changePolicy, kind: "passage" as const },
    canEdit: false,
    unlock: undefined,
  };
  assert.deepEqual(groupUnlock(locked), { phase: "idle" });
  assert.equal(lockTitle(locked, (s) => s), "Locked");
  const waiting = {
    ...locked,
    unlock: { phase: "waiting" as const, at: "2026-12-14T09:00:00Z" },
  };
  assert.equal(lockTitle(waiting, () => "Mon 9:00"), "Unlocking · opens Mon 9:00");
  assert.equal(
    lockTitle({ ...locked, canEdit: true }, (s) => s),
    "Unlocked",
  );
  assert.equal(
    lockTitle({ ...locked, changePolicy: { ...locked.changePolicy, kind: "none" } }, (s) => s),
    "Not locked",
  );
});

test("target summaries leave out zero counts, and websites where none can be blocked", () => {
  const g = { domains: ["a.com", "b.com"], applications: ["x"] };
  assert.equal(targetSummary(g), "2 websites · 1 app");
  assert.equal(targetSummary(g, false), "1 app");
  assert.equal(
    targetSummary({ domains: [], applications: [] }),
    "No apps or websites on this device",
  );
  assert.equal(
    targetSummary({ domains: ["a.com"], applications: [] }, false),
    "No apps on this device",
  );
});

test("an unreachable workspace never reads as nothing blocked", () => {
  const s: Snapshot = {
    ...previewSnapshot(),
    platform: "windows",
    groups: [],
    retreatGroups: [],
    workspaceUnavailable: true,
    enforcement: { state: "disabled", title: "Off", detail: "" },
  };
  assert.notEqual(nowHeadline(s), "Nothing is blocked right now");
  assert.equal(nowHeadline(s), "Blocking status unavailable");
  assert.match(nextLine(s), /Reconnecting/);
});

test("the new optional contract fields are validated", () => {
  const s = previewSnapshot();
  assert.ok(isSnapshot({ ...s, errorMessage: "x", workspaceUnavailable: true }));
  assert.ok(!isSnapshot({ ...s, errorMessage: 3 }));
  assert.ok(!isSnapshot({ ...s, workspaceUnavailable: "yes" }));
  const bypass = {
    id: "b",
    groupID: "g",
    groupName: "G",
    startedAt: "2026-12-01T10:00:00Z",
    endsAt: "2026-12-01T10:30:00Z",
    reason: "conscious",
  };
  assert.ok(isSnapshot({ ...s, bypasses: [{ ...bypass, reflection: "four words of it" }] }));
  assert.ok(!isSnapshot({ ...s, bypasses: [{ ...bypass, reflection: 4 }] }));
});

test("open access is extended only when the host lists what it accepts now", () => {
  const base = previewSnapshot().groups[0].temporaryPolicy;
  assert.equal(canExtendAccess({ ...base, durations: undefined }), false);
  assert.equal(canExtendAccess({ ...base, durations: [] }), false);
  assert.equal(canExtendAccess({ ...base, durations: [15] }), true);
});

test("a Retreat's copy offers temporary access from its own policy", () => {
  const policy = { ...previewSnapshot().groups[0].temporaryPolicy, allowed: true, durations: [15, 30] };
  const copy = {
    id: "r",
    name: "Feeds",
    now: { state: "blocking" as const, headline: "Blocking now" },
    lock: "passage" as const,
    delayDays: 0,
    targets: "",
    temporaryPolicy: policy,
  };
  assert.equal(retreatAccessOffer(copy)?.kind, "request");
  assert.equal(retreatAccessOffer({ ...copy, temporaryPolicy: undefined }), null);
  assert.equal(
    retreatAccessOffer({ ...copy, now: { state: "idle", headline: "" } }),
    null,
  );
});

test("the app bundle never imports the preview fixture; it is its own script", () => {
  const main = readFileSync(new URL("../src/main.tsx", import.meta.url), "utf8");
  assert.doesNotMatch(main, /^import[^;]*["']\.\/preview\.ts["']/m);
  assert.match(main, /preview\.js/);
});

test("a device's target count leaves out its empty parts", () => {
  assert.equal(
    applicationSummaryText("2 apps · 0 categories · 1 Screen Time websites"),
    "2 apps · 1 Screen Time websites",
  );
  assert.equal(
    targetSummary({
      domains: ["a.com"],
      applications: [],
      applicationSummary: "0 apps · 0 categories · 0 Screen Time websites",
    }),
    "1 website",
  );
  assert.equal(
    targetSummary({
      domains: [],
      applications: [],
      applicationSummary: "0 apps · 0 categories · 0 Screen Time websites",
    }),
    "No apps or websites on this device",
  );
});
