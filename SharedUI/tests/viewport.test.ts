import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

// Pinch zoom must stay available (no maximum-scale or user-scalable=no).
// iOS WebKit zooms the page when a form field under 16px gains focus; the
// shared screens use 13px type, so the stylesheet makes every field 16px on
// touch screens instead of capping the scale.
test("viewport allows pinch zoom", () => {
  const html = readFileSync(new URL("../index.html", import.meta.url), "utf8");
  const meta = html.match(/<meta\s+name="viewport"\s+content="([^"]*)"/);
  assert.ok(meta, "index.html declares a viewport meta tag");
  const content = meta[1].split(",").map((part) => part.trim());
  assert.ok(content.includes("width=device-width"));
  assert.ok(content.includes("initial-scale=1"));
  assert.ok(!content.some((part) => part.startsWith("maximum-scale")));
  assert.ok(!content.some((part) => part.startsWith("user-scalable")));
});
test("every form field is at least 16px on touch screens, so focus never zooms", () => {
  const css = readFileSync(
    new URL("../src/style.css", import.meta.url),
    "utf8",
  );
  // The rule must be unlayered (it beats every layered font size) and cover
  // all text inputs, selects and textareas.
  const tail = css.slice(css.lastIndexOf("@media (pointer: coarse)"));
  assert.ok(tail.length < css.length, "a touch-screen block exists");
  const block = tail.slice(0, tail.indexOf("font-size: 16px"));
  for (const selector of ['input:not([type="checkbox"])', "select", "textarea"])
    assert.ok(block.includes(selector), selector);
  // Unlayered: no @layer opens after the block's start.
  assert.ok(
    !tail.includes("@layer"),
    "the touch-screen block is outside every @layer",
  );
});
