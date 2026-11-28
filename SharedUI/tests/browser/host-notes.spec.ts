import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { Snapshot } from "../../src/contract.ts";

/** A WebView2-shaped host; `window.onHostCommand` may answer a command. */
async function fakeHost(page: Page, state: Snapshot) {
  await page.addInitScript((initial) => {
    const host = window as any;
    host.state = initial;
    host.commands = [];
    const listeners = new Set<(event: { data: unknown }) => void>();
    host.chrome ??= {};
    host.chrome.webview = {
      addEventListener(_: string, fn: (event: { data: unknown }) => void) {
        listeners.add(fn);
      },
      removeEventListener(_: string, fn: (event: { data: unknown }) => void) {
        listeners.delete(fn);
      },
      postMessage(request: any) {
        host.commands.push(request.command);
        const custom = host.onHostCommand?.(request.command, host.state);
        const reply = {
          version: 1,
          id: request.id,
          ok: true,
          result: custom?.result ?? { snapshot: structuredClone(host.state) },
        };
        queueMicrotask(() => listeners.forEach((fn) => fn({ data: reply })));
      },
    };
  }, state);
}

const held =
  "Still held: this device's clock is ahead of the time Holdfast can prove (after a restart, before network time confirmed it), so this ends later than the time shown, never earlier.";

test("a retreat's host-written detail is shown where retreats are listed", async ({ page }) => {
  const s = previewSnapshot();
  s.capabilities = [...s.capabilities, "retreats"];
  s.retreats[0].detail = held;
  await fakeHost(page, s);
  await page.goto("/");
  await expect(page.getByLabel("Running retreats").getByText(held)).toBeVisible();
  await page.getByRole("button", { name: "Retreats", exact: true }).first().click();
  await expect(page.locator("[data-retreat-detail]").filter({ hasText: held }).first()).toBeVisible();
});

test("the device setup answer shows the host's message", async ({ page }) => {
  const s = previewSnapshot();
  s.capabilities = [...s.capabilities, "deviceRules"];
  s.deviceRules = {
    deviceName: "Mac",
    addsNewGroups: true,
    setupPending: true,
    groups: s.groups.map((g) => ({ id: g.id, name: g.name, onDevice: true, canRemove: false })),
  };
  await fakeHost(page, s);
  await page.addInitScript(() => {
    (window as any).onHostCommand = (command: any, state: any) => {
      if (command.type !== "completeDeviceSetup") return undefined;
      const next = structuredClone(state);
      next.deviceRules.setupPending = false;
      return { result: { snapshot: next, message: "News stays on this Mac because it is locked. Unlock it first, then remove it in Settings." } };
    };
  });
  await page.goto("/");
  const dialog = page.getByRole("dialog");
  await expect(dialog).toBeVisible();
  await dialog.getByRole("button", { name: "Use these groups" }).click();
  await expect(page.getByText("News stays on this Mac because it is locked.", { exact: false })).toBeVisible();
  await expect(page.getByRole("dialog")).toHaveCount(0);
});
