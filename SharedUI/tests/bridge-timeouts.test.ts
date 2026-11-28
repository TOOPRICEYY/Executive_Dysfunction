import { test } from "node:test";
import assert from "node:assert/strict";
import { createBridge, timeoutFor } from "../src/bridge.ts";

test("a command waiting on a system sheet is not timed out like a status read", async () => {
  const bridge = createBridge(
    { post() {}, subscribe: () => () => {} },
    20,
  );
  let settled = "";
  // The iPhone Screen Time prompt stays open as long as the person needs.
  const enabling = bridge
    .send({ type: "setEnforcement", revision: "1", enabled: true })
    .then(
      () => (settled = "resolved"),
      (e: Error) => (settled = e.message),
    );
  await assert.rejects(bridge.send({ type: "snapshot" }), /did not acknowledge/);
  await new Promise((r) => setTimeout(r, 60));
  assert.equal(settled, "", "the Screen Time request was dropped while its sheet was open");
  bridge.dispose();
  await enabling;
  assert.match(settled, /closed/);
});

test("every command that opens a system surface gets the long timeout", () => {
  for (const type of [
    "pickApplications",
    "setEnforcement",
    "exportDiagnostics",
    "exportDebugTrace",
    "resetScreenTime",
  ] as const)
    assert.equal(timeoutFor(type, 15_000), 600_000, type);
  for (const type of ["classifyWebsites", "submitChallenge"] as const)
    assert.equal(timeoutFor(type, 15_000), 120_000, type);
  assert.equal(timeoutFor("snapshot", 15_000), 15_000);
  assert.equal(timeoutFor("saveGroup", 15_000), 15_000);
});
