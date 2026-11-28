import { test } from "node:test";
import assert from "node:assert/strict";
import { previewSnapshot } from "../src/preview.ts";
import type { Group, Snapshot } from "../src/contract.ts";
import {
  changePolicyText,
  groupEnforced,
  groupNow,
  laneLabel,
  lanesFor,
  moment,
  nextLine,
  nowHeadline,
  pendingAccessText,
  retreatStateText,
  shownNow,
  summaryTrusted,
  unconfirmedView,
  unenforcedNote,
} from "../src/presentation.ts";

const inHours = (h: number, from = Date.now()) =>
  new Date(from + h * 3_600_000).toISOString();
/** An iPhone host that is enforcing, with its own summary. */
function enforcing(): Snapshot {
  const s = previewSnapshot();
  s.platform = "ios";
  s.enforcement.state = "active";
  s.enforcementEnabled = true;
  s.retreatGroups = [];
  for (const g of s.groups) {
    g.status = "allowed";
    g.now = { state: "idle", headline: "No blocks in the next week" };
  }
  return s;
}

test("the headline never counts a group the host does not enforce here", () => {
  const s = enforcing();
  // A group with only Mac app ids, inside its window, on an iPhone: the host
  // says "unsupported", but an older host's summary still counted it.
  s.groups[0].status = "unsupported";
  s.groups[0].now = {
    state: "blocking",
    changesAt: inHours(2),
    headline: "Blocking now · until 5:00 PM",
  };
  s.summary = {
    headline: "1 group blocking now",
    next: `Next: ${s.groups[0].name} ends at 5:00 PM`,
  };
  assert.equal(summaryTrusted(s), false);
  assert.equal(nowHeadline(s), "Nothing is blocked right now");
  assert.doesNotMatch(nextLine(s), new RegExp(s.groups[0].name));
  // A confirmed blocking group still counts, and still names its change.
  s.groups[1].status = "blocking";
  s.groups[1].now = {
    state: "blocking",
    changesAt: inHours(1),
    headline: "Blocking now · until 4:00 PM",
  };
  assert.equal(nowHeadline(s), "1 group is blocking now");
  assert.match(nextLine(s), new RegExp(`^Next: ${s.groups[1].name} ends `));
  // When nothing unconfirmed could have been counted, the host's words stand.
  s.groups[0].now = { state: "idle", headline: "No blocks in the next week" };
  assert.equal(summaryTrusted(s), true);
  assert.equal(nowHeadline(s), "1 group blocking now");
});

test("a retreat copy the host does not confirm is not counted either", () => {
  const s = enforcing();
  s.retreatGroups = [
    {
      id: "copy",
      name: "Retreat copy",
      now: { state: "blocking", headline: "Blocking now · always on" },
      enforced: false,
      lock: "passage",
      delayDays: 0,
      targets: "1 website",
    },
  ];
  s.summary = { headline: "1 group blocking now", next: null };
  assert.equal(nowHeadline(s), "Nothing is blocked right now");
});

test("an instant on another day is never shown as a bare clock time", () => {
  const now = new Date(2026, 9, 5, 12, 0);
  const time = (d: Date) =>
    d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
  const later = new Date(now.getTime() + 2 * 3_600_000);
  assert.equal(moment(later.toISOString(), now), time(later));
  // A lockdown ending in 72 hours names its weekday.
  const threeDays = new Date(now.getTime() + 72 * 3_600_000);
  const shown = moment(threeDays.toISOString(), now);
  assert.notEqual(shown, time(threeDays));
  assert.match(
    shown,
    new RegExp(threeDays.toLocaleDateString([], { weekday: "short" })),
  );
  // Ten days out, a weekday would read as this week: the date is named.
  const tenDays = new Date(now.getTime() + 240 * 3_600_000);
  assert.match(
    moment(tenDays.toISOString(), now),
    new RegExp(
      tenDays.toLocaleDateString([], { month: "short", day: "numeric" }),
    ),
  );
});

test("while live status cannot be read, nothing reads as confirmed blocking", () => {
  const s = enforcing();
  s.groups[0].status = "blocking";
  s.groups[0].now = {
    state: "blocking",
    changesAt: inHours(2),
    headline: "Blocking now · until 5:00 PM",
  };
  s.groups[1].status = "lockdown";
  s.groups[1].now = { state: "lockdown", headline: "Locked down · until Fri" };
  s.retreatGroups = [
    {
      id: "copy",
      name: "Retreat copy",
      now: { state: "blocking", headline: "Blocking now · always on" },
      enforced: true,
      lock: "passage",
      delayDays: 0,
      targets: "1 website",
    },
  ];
  s.summary = { headline: "3 groups blocking now", next: null };
  const v = unconfirmedView(s);
  assert.equal(nowHeadline(v), "Check device enforcement");
  assert.equal(unenforcedNote(v), "not confirmed");
  for (const g of v.groups) {
    const row = shownNow(
      groupNow(g),
      groupEnforced(g),
      new Date(),
      "not confirmed",
    );
    assert.doesNotMatch(row.headline, /^Blocking now|^Locked down/);
  }
  for (const lane of lanesFor(v)) {
    const label = laneLabel(
      lane.now,
      60,
      true,
      new Date(),
      lane.enforced,
      "not confirmed",
    );
    assert.notEqual(label, "Blocking");
    assert.notEqual(label, "Locked down");
  }
  // The snapshot itself is untouched; only the display changes.
  assert.equal(s.groups[0].status, "blocking");
});

test("pending access names when it opens and leaves blocking to the headline", () => {
  const opens = inHours(1);
  assert.match(pendingAccessText(opens), /^Access requested · opens /);
  // Whether the group blocks meanwhile is the row headline's to say, once.
  assert.doesNotMatch(pendingAccessText(opens), /[Bb]locking/);
});

test("waiting rows never show a raw timestamp from the host", () => {
  const g: Group = { ...previewSnapshot().groups[0] };
  const at = inHours(1);
  // The Windows host embeds its ISO time in the sentence.
  g.now = {
    state: "waiting",
    changesAt: at,
    headline: `Access opens at ${at} · blocking until then`,
  };
  const now = groupNow(g);
  assert.doesNotMatch(now.headline, /\d{4}-\d{2}-\d{2}T/);
  assert.match(now.headline, /^Access opens .+ · blocking until then$/);
});

test("retreat policy ids and states are shown in words", () => {
  assert.equal(
    changePolicyText("repeatedConfirmations"),
    "Repeated confirmations",
  );
  assert.equal(changePolicyText("appDefault"), "App default");
  assert.equal(changePolicyText("delayed"), "Type a passage, then wait");
  assert.equal(changePolicyText("Daily confirm"), "Daily confirm");
  assert.equal(retreatStateText.cancelled, "Ended early");
});
