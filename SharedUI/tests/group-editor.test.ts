import { test } from "node:test";
import assert from "node:assert/strict";
import { isGroup } from "../src/contract.ts";
import { groupEditorProblem } from "../src/controls.ts";
import { previewSnapshot } from "../src/preview.ts";
import { offeredDurations } from "../src/temporary-passage.ts";

test("the access dialog offers exactly what the host accepts", () => {
  const policy = {
    allowed: true,
    words: 40,
    maximumMinutes: 60,
    resetDays: null,
  };
  // Windows accepts only 10, 30 and 60.
  assert.deepEqual(
    offeredDurations({ ...policy, durations: [10, 30, 60] }),
    [10, 30, 60],
  );
  // Present but empty: nothing can be requested now, never a fallback list.
  assert.deepEqual(offeredDurations({ ...policy, durations: [] }), []);
  // An older host: the old list within the maximum.
  assert.deepEqual(
    offeredDurations({ ...policy, maximumMinutes: 30 }),
    [1, 5, 10, 30],
  );
});

test("durations are validated as whole minutes 1–1440", () => {
  const ok = previewSnapshot().groups[0];
  ok.temporaryPolicy.durations = [1, 1440];
  ok.temporaryPolicy.unavailableReason = "Used up.";
  assert.equal(isGroup(ok), true);
  for (const bad of [[0], [1.5], [1441], ["10"], "10"]) {
    const g = previewSnapshot().groups[0];
    (g.temporaryPolicy as any).durations = bad;
    assert.equal(isGroup(g), false, JSON.stringify(bad));
  }
  const g = previewSnapshot().groups[0];
  (g.temporaryPolicy as any).unavailableReason = 3;
  assert.equal(isGroup(g), false);
});

test("the editor says what is wrong instead of leaving it to the browser", () => {
  const g = previewSnapshot().groups[0];
  g.name = "Evenings";
  g.schedule.slots = [];
  g.changePolicy = { kind: "passage", words: 40, delayDays: 0 };
  g.temporaryPolicy = {
    allowed: true,
    words: 40,
    maximumMinutes: 30,
    resetDays: null,
    waitMinutes: 0,
  };
  // A maximum that is not whole hours is fine (it used to block Save).
  assert.equal(groupEditorProblem(g), "");
  g.temporaryPolicy.maximumMinutes = 0;
  assert.match(groupEditorProblem(g), /1 to 480 minutes/);
  g.temporaryPolicy.maximumMinutes = NaN;
  assert.match(groupEditorProblem(g), /1 to 480 minutes/);
  g.temporaryPolicy.maximumMinutes = 90;
  // "Type a passage, then wait" with no wait cannot be saved.
  g.changePolicy = { kind: "delay", words: 40, delayDays: 0 };
  assert.match(groupEditorProblem(g), /unlock wait/);
  g.changePolicy.delayDays = 1;
  assert.equal(groupEditorProblem(g), "");
  g.temporaryPolicy.waitMinutes = 2000;
  assert.match(groupEditorProblem(g), /wait before access/);
  g.temporaryPolicy.waitMinutes = 0;
  assert.match(groupEditorProblem({ ...g, name: "  " }), /name/);
});
