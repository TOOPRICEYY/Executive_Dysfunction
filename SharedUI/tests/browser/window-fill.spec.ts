import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";

/**
 * The shell fills the window and never scrolls as a whole: only its panes do.
 * A long group list used to make the page itself scrollable (absolutely
 * positioned lane markers were laid out against the page, deep below the
 * window), so scrolling past the end of the list moved the whole shell up,
 * sidebar included, leaving empty window below it.
 */
async function installHost(page: Page, healthy: boolean) {
  const state: any = previewSnapshot();
  state.platform = "macos";
  state.enforcement = healthy
    ? { state: "active", title: "Web filter on", headline: "Web filter on", detail: "Enforcing revision 904." }
    : {
        state: "error",
        title: "Active",
        headline: "Needs attention",
        detail: "Filter is behind: enforcing revision 903, app published 904. New rules are not applied.",
      };
  const base = state.groups[0];
  state.groups = Array.from({ length: 30 }, (_, i) => ({
    ...structuredClone(base),
    id: `group-${i}`,
    name: `Group ${i}`,
  }));
  await page.addInitScript((initial) => {
    const listeners = new Set<(event: { data: unknown }) => void>();
    const host = window as any;
    host.chrome ??= {};
    host.chrome.webview = {
      addEventListener(_: string, fn: (event: { data: unknown }) => void) {
        listeners.add(fn);
      },
      removeEventListener(_: string, fn: (event: { data: unknown }) => void) {
        listeners.delete(fn);
      },
      postMessage(request: any) {
        const reply = { version: 1, id: request.id, ok: true, result: { snapshot: structuredClone(initial) } };
        queueMicrotask(() => listeners.forEach((fn) => fn({ data: reply })));
      },
    };
  }, state);
}

const pageScroll = (page: Page) =>
  page.evaluate(() => ({
    scrollHeight: document.scrollingElement!.scrollHeight,
    scrollTop: document.scrollingElement!.scrollTop,
    innerHeight,
  }));

/** The shell's and the main pane's bottoms sit on the window's bottom edge. */
const fillsWindow = (page: Page) =>
  page.evaluate(() => {
    const shell = document.querySelector(".app-shell")!.getBoundingClientRect();
    const main = document.querySelector("main")!.getBoundingClientRect();
    return Math.abs(shell.bottom - innerHeight) < 1 && shell.top <= 0 && main.bottom <= innerHeight + 1;
  });

for (const healthy of [true, false]) {
  const state = healthy ? "healthy" : "filter behind";
  for (const size of [
    { name: "tall Mac window", width: 1440, height: 1930 },
    { name: "short Mac window", width: 1100, height: 640 },
    { name: "phone", width: 390, height: 844 },
  ]) {
    test(`${size.name}, ${state}: the page never scrolls, only the main pane`, async ({ page, browserName, isMobile }) => {
      // Mobile WebKit has no wheel: scroll the pane and the page by script.
      const wheel = !(browserName === "webkit" && isMobile);
      await page.setViewportSize(size);
      await installHost(page, healthy);
      await page.goto("/");
      await expect(page.locator(".object-row").first()).toBeVisible();
      const before = await pageScroll(page);
      expect(before.scrollHeight).toBeLessThanOrEqual(before.innerHeight);
      expect(await page.evaluate(() => document.querySelector("main")!.scrollHeight > innerHeight)).toBe(true);
      // Past the end of the list, then on: the main pane stops, the page stays.
      if (wheel) {
        const main = await page.locator("main").boundingBox();
        await page.mouse.move(main!.x + main!.width / 2, main!.y + 200);
        await page.mouse.wheel(0, 20_000);
        await page.mouse.wheel(0, 2_000);
      } else {
        await page.evaluate(() => {
          document.querySelector("main")!.scrollTop = 1e6;
          window.scrollBy(0, 2_000);
        });
      }
      await expect.poll(() => page.evaluate(() => document.querySelector("main")!.scrollTop)).toBeGreaterThan(0);
      expect((await pageScroll(page)).scrollTop).toBe(0);
      expect(await fillsWindow(page)).toBe(true);
      const sidebar = page.locator(".sidebar");
      if (wheel && (await sidebar.isVisible())) {
        const box = await sidebar.boundingBox();
        await page.mouse.move(box!.x + box!.width / 2, box!.y + box!.height / 2);
        await page.mouse.wheel(0, 3_000);
        await page.waitForTimeout(200);
        expect((await pageScroll(page)).scrollTop).toBe(0);
        expect(await fillsWindow(page)).toBe(true);
      }
    });
  }
}

test("the shell follows the window when it grows taller after loading", async ({ page }) => {
  await page.setViewportSize({ width: 1200, height: 700 });
  await installHost(page, true);
  await page.goto("/");
  await expect(page.locator(".object-row").first()).toBeVisible();
  expect(await fillsWindow(page)).toBe(true);
  await page.setViewportSize({ width: 1200, height: 1900 });
  await expect.poll(() => fillsWindow(page)).toBe(true);
  const after = await pageScroll(page);
  expect(after.scrollHeight).toBeLessThanOrEqual(after.innerHeight);
});
