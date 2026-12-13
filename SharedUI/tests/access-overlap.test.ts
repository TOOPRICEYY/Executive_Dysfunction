import { test } from "node:test";
import assert from "node:assert/strict";
import { isGroup, readSnapshot, type AlsoBlockedBy } from "../src/contract.ts";
import { previewSnapshot } from "../src/preview.ts";
import {
  accessOffer,
  overlapDialogLines,
  overlapItemsText,
  overlapRowText,
} from "../src/presentation.ts";

const work: AlsoBlockedBy = {
  groupID: "w",
  groupName: "Work focus",
  items: 3,
  websites: 1,
  apps: 2,
  categories: 0,
  examples: ["gmail.com"],
};

test("isGroup accepts a well-formed alsoBlockedBy and rejects malformed ones", () => {
  const g = previewSnapshot().groups[0];
  assert.ok(isGroup(g));
  assert.ok(isGroup({ ...g, alsoBlockedBy: [work] }));
  for (const bad of [
    [],
    "Work",
    [{ ...work, groupName: 3 }],
    [{ ...work, items: 0, websites: 0, apps: 0, examples: [] }],
    [{ ...work, items: 4 }],
    [{ ...work, apps: -1, items: 0 }],
    [{ ...work, examples: ["a.com", "b.com"] }],
    [{ ...work, websites: 4, items: 6, examples: ["a", "b", "c", "d"] }],
    [{ ...work, groupID: undefined }],
  ])
    assert.equal(isGroup({ ...g, alsoBlockedBy: bad }), false, JSON.stringify(bad));
});

test("a retreat copy's alsoBlockedBy is validated with the snapshot", () => {
  const s = previewSnapshot();
  s.retreatGroups = [
    {
      id: "r",
      name: "Copy",
      now: { state: "blocking", headline: "Blocking now" },
      lock: "none",
      delayDays: 0,
      targets: "1 site",
      alsoBlockedBy: [work],
    },
  ];
  assert.ok(readSnapshot(s));
  (s.retreatGroups[0] as any).alsoBlockedBy = [{ ...work, items: 9 }];
  assert.equal(readSnapshot(s), null);
});

test("overlap copy names websites, then counts", () => {
  assert.equal(overlapItemsText(work), "gmail.com and 2 apps");
  assert.equal(
    overlapItemsText({ ...work, websites: 3, items: 6, categories: 1, examples: ["a.com"] }),
    "a.com, 2 other websites, 2 apps and 1 category",
  );
  assert.equal(
    overlapItemsText({ ...work, websites: 1, apps: 0, items: 1, examples: [] }),
    "1 website",
  );
  assert.deepEqual(overlapDialogLines([work]), [
    "Still blocked by Work focus: gmail.com and 2 apps.",
    "This access opens only this group.",
  ]);
  assert.deepEqual(overlapDialogLines(undefined), []);
  assert.equal(
    overlapRowText([{ ...work, items: 1, apps: 0 }]),
    "gmail.com still blocked by Work focus",
  );
  assert.equal(
    overlapRowText([work, { ...work, groupName: "Social" }]),
    "gmail.com and 2 more still blocked by Work focus and 1 other group",
  );
});

test("the open access row folds the overlap in; without one it reads as before", () => {
  const g = previewSnapshot().groups[0];
  g.suspendedUntil = new Date(Date.now() + 600_000).toISOString();
  assert.equal(accessOffer(g)?.text, "Temporary access is open");
  g.alsoBlockedBy = [{ ...work, items: 1, apps: 0 }];
  assert.equal(accessOffer(g)?.text, "Open · gmail.com still blocked by Work focus");
});
