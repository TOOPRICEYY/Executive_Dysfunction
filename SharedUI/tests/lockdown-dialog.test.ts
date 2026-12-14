import { test } from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import { buildSync } from "esbuild";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { previewSnapshot } from "../src/preview.ts";
import { isSnapshot } from "../src/contract.ts";

// Compile the real component, keeping React shared with the server renderer.
const compiled = buildSync({
  entryPoints: [
    fileURLToPath(new URL("../src/LockdownDialog.tsx", import.meta.url)),
  ],
  bundle: true,
  write: false,
  platform: "node",
  format: "cjs",
  external: ["react", "react-dom", "react/jsx-runtime"],
  jsx: "automatic",
}).outputFiles[0].text;
const componentModule = { exports: {} as any };
new Function("require", "module", "exports", compiled)(
  createRequire(import.meta.url),
  componentModule,
  componentModule.exports,
);

const render = (snapshot: ReturnType<typeof previewSnapshot>) =>
  renderToStaticMarkup(
    createElement(componentModule.exports.LockdownDialog, {
      snapshot,
      busy: false,
      error: "",
      onClose() {},
      async onSubmit() {},
      onEnd() {},
    }),
  );

const options = (html: string) =>
  [...html.matchAll(/<option value="(\d+)"[^>]*>/g)].map((m) => Number(m[1]));

// What each host advertises: one rule set, the iPhone without 30 days.
const iosOptions = {
  hours: [1, 4, 12, 24, 72, 168],
  locks: ["passage", "delay", "checkpoints"] as const,
};
const macOptions = { ...iosOptions, hours: [...iosOptions.hours, 720] };

test("the lockdown dialog offers exactly the host's durations and exit locks", () => {
  for (const [platform, advertised] of [
    ["ios", iosOptions],
    ["macos", macOptions],
  ] as const) {
    const snapshot = previewSnapshot();
    snapshot.platform = platform;
    snapshot.capabilities.push("lockdown", "lockdownForm", "lockdownPolicy");
    snapshot.lockdownOptions = {
      hours: [...advertised.hours],
      locks: [...advertised.locks],
    };
    assert.ok(isSnapshot(snapshot), `${platform} snapshot is valid`);
    const html = render(snapshot);
    assert.deepEqual(options(html), advertised.hours, platform);
    assert.match(html, /Ending early/);
    assert.match(html, /Passage length \(words\)/);
    for (const kind of ["passage", "delay", "checkpoints"])
      assert.match(html, new RegExp(`<option value="${kind}"`), kind);
    assert.equal(/30 days/.test(html), platform === "macos", platform);
    // Both open on three days, the longest commitment either host would
    // pick for you, not the shortest.
    assert.match(html, /<option value="72" selected="">/);
  }
});

test("a host that offers only some locks gets only those", () => {
  const snapshot = previewSnapshot();
  snapshot.capabilities.push("lockdown", "lockdownForm", "lockdownPolicy");
  snapshot.lockdownOptions = { hours: [24], locks: ["delay"] };
  const html = render(snapshot);
  assert.deepEqual(options(html), [24]);
  assert.doesNotMatch(html, /<option value="passage"/);
  assert.doesNotMatch(html, /<option value="checkpoints"/);
});

test("without lockdownOptions there is no lock choice to send", () => {
  const snapshot = previewSnapshot();
  snapshot.capabilities.push("lockdown", "lockdownForm");
  delete snapshot.lockdownOptions;
  const html = render(snapshot);
  assert.doesNotMatch(html, /Ending early<\/legend>/);
  assert.deepEqual(options(html), [1, 4, 12, 24, 72, 168]);
});
