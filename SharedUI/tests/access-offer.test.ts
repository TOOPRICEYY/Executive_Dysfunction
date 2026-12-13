import { test } from "node:test";
import assert from "node:assert/strict";
import type { Group } from "../src/contract.ts";
import { previewSnapshot } from "../src/preview.ts";
import {
  accessOffer,
  reasonLabels,
  relativeMoment,
  shortMinutes,
  unlockRequirement,
} from "../src/presentation.ts";

const inMinutes = (m: number) =>
  new Date(Date.now() + m * 60_000).toISOString();
/** A group the host says is blocking now, allowing temporary access. */
function blocking(extra: Partial<Group> = {}): Group {
  const g = previewSnapshot().groups[0];
  delete g.suspendedUntil;
  delete g.accessOpensAt;
  delete g.lockdownUntil;
  g.status = "blocking";
  g.now = {
    state: "blocking",
    changesAt: inMinutes(90),
    headline: "Blocking now",
  };
  g.temporaryPolicy = {
    allowed: true,
    words: 40,
    maximumMinutes: 30,
    resetDays: null,
    waitMinutes: 5,
    durations: [5, 10, 30],
  };
  return { ...g, ...extra };
}

test("a blocking group offers temporary access and says what it takes", () => {
  const offer = accessOffer(blocking());
  assert.equal(offer?.kind, "request");
  assert.equal(
    offer?.text,
    "40-word passage · opens 5 min later · up to 30 min",
  );
  // The host's current requirement wins over the base, and no wait is not mentioned.
  const g = blocking({ temporaryPassageWords: 80 });
  g.temporaryPolicy.waitMinutes = 0;
  assert.equal(accessOffer(g)?.text, "80-word passage · up to 30 min");
  // A growing passage whose current length the host did not send.
  const growing = blocking();
  growing.temporaryPolicy.resetDays = 7;
  assert.match(accessOffer(growing)!.text, /^Passage of 40\+ words/);
});

test("a calm row stays calm: nothing is offered outside a block", () => {
  const g = blocking();
  g.now = { state: "upcoming", headline: "Next block · tomorrow" };
  g.status = "allowed";
  assert.equal(accessOffer(g), null);
  g.now = { state: "off", headline: "Off" };
  assert.equal(accessOffer(g), null);
  // Not confirmed here, but it may still block (a Windows filter applying).
  g.status = "unsupported";
  delete g.now;
  assert.equal(accessOffer(g)?.kind, "request");
});

test("where access cannot be asked for, the row says why instead of a dead button", () => {
  const off = blocking();
  off.temporaryPolicy.allowed = false;
  assert.deepEqual(accessOffer(off), {
    kind: "none",
    text: "Temporary access is off for this group",
  });
  const usedUp = blocking();
  usedUp.temporaryPolicy.durations = [];
  usedUp.temporaryPolicy.unavailableReason = "This session's time is used up.";
  assert.deepEqual(accessOffer(usedUp), {
    kind: "none",
    text: "No temporary access right now. This session's time is used up.",
  });
  const held = blocking({ lockdownUntil: inMinutes(600) });
  held.now = { state: "lockdown", headline: "Locked down" };
  assert.equal(
    accessOffer(held)?.text,
    "No temporary access during a lockdown",
  );
  // An older host without `durations`: its maximum decides.
  const older = blocking();
  delete older.temporaryPolicy.durations;
  older.temporaryPolicy.maximumMinutes = 10;
  assert.match(accessOffer(older)!.text, /up to 10 min$/);
  older.temporaryPolicy.maximumMinutes = 480;
  assert.match(accessOffer(older)!.text, /up to 8 h$/);
  const hours = blocking();
  hours.temporaryPolicy.durations = [30, 60, 120, 240];
  assert.match(accessOffer(hours)!.text, /up to 4 h$/);
});

test("pending and open access come first, so cancelling and resuming stay one tap", () => {
  const pending = blocking({ accessOpensAt: inMinutes(4) });
  pending.now = { state: "waiting", changesAt: inMinutes(4), headline: "x" };
  assert.equal(accessOffer(pending)?.kind, "pending");
  assert.match(accessOffer(pending)!.text, /^Access requested · opens /);
  // Pending even outside a block (access can be asked for ahead of one).
  const ahead = blocking({ accessOpensAt: inMinutes(4) });
  ahead.now = { state: "upcoming", headline: "Next block" };
  assert.equal(accessOffer(ahead)?.kind, "pending");
  const open = blocking({ suspendedUntil: inMinutes(20) });
  open.now = { state: "paused", headline: "Paused" };
  assert.equal(accessOffer(open)?.kind, "open");
});

test("plain words: reasons, durations, locks and far-off dates", () => {
  assert.equal(reasonLabels.conscious, "I planned this");
  assert.equal(reasonLabels.edulgence, "I'm giving in");
  assert.equal(shortMinutes(45), "45 min");
  assert.equal(shortMinutes(60), "1 h");
  assert.equal(shortMinutes(90), "1 h 30 min");
  assert.equal(
    unlockRequirement({ kind: "delay", words: 40, delayDays: 3 }),
    "Loosening it takes a 40-word passage, then a wait of 3 days.",
  );
  assert.equal(
    unlockRequirement({
      kind: "passage",
      words: 60,
      delayDays: 0,
      editWindowHours: 1,
    }),
    "Loosening it takes a 60-word passage. Changes then stay open for 1 hour.",
  );
  assert.match(
    unlockRequirement({ kind: "checkpoints", words: 40, delayDays: 7 }),
    /7 days of daily confirmations/,
  );
  assert.match(
    unlockRequirement({ kind: "none", words: 40, delayDays: 0 }),
    /^Not locked/,
  );
  const now = new Date(2030, 0, 10, 12, 0);
  assert.match(
    relativeMoment(new Date(2030, 1, 6, 9, 0).toISOString(), now),
    /\(in 27 days\)$/,
  );
  assert.match(
    relativeMoment(new Date(2030, 0, 1, 9, 0).toISOString(), now),
    /\(9 days ago\)$/,
  );
  assert.match(
    relativeMoment(new Date(2030, 0, 11, 9, 0).toISOString(), now),
    /^tomorrow /,
  );
});

test("a group with nothing to block on this device offers no temporary access", () => {
  const empty = blocking({
    status: "unsupported",
    domains: [],
    applications: [],
    detail: "No apps or websites are selected for this device.",
  });
  delete empty.selectionToken;
  delete empty.applicationSummary;
  assert.equal(accessOffer(empty), null);
  // An unconfirmed group that does have targets here still offers it.
  assert.equal(
    accessOffer(blocking({ status: "unsupported", domains: ["example.com"] }))
      ?.kind,
    "request",
  );
});
