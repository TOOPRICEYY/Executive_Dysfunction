import { test } from "node:test";
import assert from "node:assert/strict";
import { isSnapshot } from "../src/contract.ts";
import { previewSnapshot } from "../src/preview.ts";

const rules = () => ({
  deviceName: "Mac",
  addsNewGroups: true,
  setupPending: false,
  groups: [{ id: "a", name: "Social", onDevice: true, canRemove: false }],
});

test("a snapshot carrying device rules is accepted", () => {
  const s = previewSnapshot();
  s.deviceRules = rules();
  s.groups[0].onDevice = false;
  assert.equal(isSnapshot(s), true);
});

test("older hosts without device rules are still valid", () => {
  const s = previewSnapshot();
  delete s.deviceRules;
  assert.equal(isSnapshot(s), true);
});

test("malformed device rules are rejected instead of shown", () => {
  for (const broken of [
    { ...rules(), addsNewGroups: "yes" },
    { ...rules(), setupPending: undefined },
    { ...rules(), groups: [{ id: "a", name: "Social", onDevice: true }] },
    { ...rules(), deviceName: 3 },
  ]) {
    const s = previewSnapshot() as unknown as Record<string, unknown>;
    s.deviceRules = broken;
    assert.equal(isSnapshot(s), false);
  }
  const s = previewSnapshot();
  (s.groups[0] as unknown as Record<string, unknown>).onDevice = "no";
  assert.equal(isSnapshot(s), false);
});
