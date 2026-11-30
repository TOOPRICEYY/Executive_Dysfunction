import { test } from "node:test";
import assert from "node:assert/strict";
import { readSnapshot } from "../src/contract.ts";
import { createBridge } from "../src/bridge.ts";
import { previewSnapshot } from "../src/preview.ts";

test("one invalid group is left out and named; the rest of the snapshot stands", () => {
  const s = previewSnapshot();
  const count = s.groups.length;
  (s.groups[1].changePolicy as any).words = 500;
  const read = readSnapshot(s);
  assert.ok(read);
  assert.equal(read.snapshot.groups.length, count - 1);
  assert.deepEqual(read.dropped, [s.groups[1].name]);
  (s.groups[0] as any).name = 7;
  (s.groups[0] as any).enabled = "yes";
  assert.deepEqual(readSnapshot(s)!.dropped, [
    "A group without a readable name",
    s.groups[1].name,
  ]);
  assert.deepEqual(readSnapshot(previewSnapshot())!.dropped, []);
});

test("a snapshot whose top-level shape is wrong is still rejected whole", () => {
  for (const change of [
    (s: any) => (s.groups = "none"),
    (s: any) => delete s.enforcement,
    (s: any) => (s.schema = 2),
    (s: any) => (s.retreats = [{ id: 1 }]),
  ]) {
    const s = previewSnapshot();
    change(s);
    assert.equal(readSnapshot(s), null);
  }
});

test("the bridge passes the readable groups on and says which were dropped", async () => {
  const s = previewSnapshot();
  (s.groups[0].temporaryPolicy as any).maximumMinutes = 0;
  let receive: (v: unknown) => void = () => {};
  const bridge = createBridge({
    post: (request) =>
      queueMicrotask(() =>
        receive({
          version: 1,
          id: request.id,
          ok: true,
          result: { snapshot: s },
        }),
      ),
    subscribe(fn) {
      receive = fn;
      return () => {};
    },
  });
  const reply = await bridge.send({ type: "snapshot" });
  assert.equal(reply.snapshot!.groups.length, s.groups.length - 1);
  assert.deepEqual(reply.droppedGroups, [s.groups[0].name]);
  bridge.dispose();
});

test("a retreat's detail must be text when present", async () => {
  const { isSnapshot } = await import("../src/contract.ts");
  const s = previewSnapshot();
  assert.ok(isSnapshot(s));
  s.retreats[0].detail = "Still held past its shown end.";
  assert.ok(isSnapshot(s));
  (s.retreats[0] as any).detail = 7;
  assert.equal(isSnapshot(s), false);
});
