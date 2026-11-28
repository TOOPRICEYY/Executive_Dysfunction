import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { Snapshot } from "../../src/contract.ts";

/**
 * A WebView2-shaped host. Every command is recorded in `window.commands`.
 * A test answers a command differently by defining `window.onHostCommand`
 * in its own init script: return `{ ok, result, error, ... }` to reply, or
 * nothing for the default (ok, with the current snapshot). Return
 * `{ silent: true }` to never reply.
 */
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
        if (custom?.silent) return;
        const reply = {
          version: 1,
          id: request.id,
          ok: custom?.ok ?? true,
          ...(custom?.error ? { error: custom.error } : {}),
          ...(custom && "challengeEnded" in custom
            ? { challengeEnded: custom.challengeEnded }
            : {}),
          result: custom?.result ?? { snapshot: structuredClone(host.state) },
        };
        if (reply.ok === false) delete (reply as any).result;
        queueMicrotask(() => listeners.forEach((fn) => fn({ data: reply })));
      },
    };
  }, state);
}
const later = (minutes: number) =>
  new Date(Date.now() + minutes * 60_000).toISOString();
/** An iPhone host that is enforcing, one group blocking now. */
function enforcingPhone(): Snapshot {
  const s = previewSnapshot();
  s.platform = "ios";
  s.capabilities = ["editGroups", "temporaryAccess"];
  s.enforcement = {
    state: "active",
    title: "Screen Time: Approved",
    headline: "Screen Time on",
    detail: "Screen Time is on.",
  };
  s.enforcementEnabled = true;
  s.retreatGroups = [];
  s.lockdown = null;
  delete s.schedule;
  for (const g of s.groups) {
    g.status = "allowed";
    g.now = { state: "idle", headline: "No blocks in the next week" };
    delete g.suspendedUntil;
    delete g.accessOpensAt;
    delete g.lockdownUntil;
  }
  s.groups[0].status = "blocking";
  s.groups[0].now = {
    state: "blocking",
    changesAt: later(120),
    headline: "Blocking now · until later",
  };
  s.summary = { headline: "1 group blocking now", next: null };
  return s;
}

test("when live status cannot be read, nothing still says it is blocking", async ({
  page,
}) => {
  const state = enforcingPhone();
  const name = state.groups[0].name;
  await fakeHost(page, state);
  await page.addInitScript(() => {
    (window as any).onHostCommand = (c: any) =>
      c.type === "snapshot" && (window as any).failReads
        ? { ok: false, error: "The device did not answer." }
        : undefined;
  });
  await page.goto("/");
  const row = page.getByRole("button", { name: `Edit ${name}` });
  await expect(row).toContainText("Blocking now");
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "1 group blocking now",
  );
  await page.evaluate(() => {
    (window as any).failReads = true;
    window.dispatchEvent(new Event("focus"));
  });
  await expect(page.locator("[data-status-stale]")).toBeVisible();
  await expect(row).not.toContainText("Blocking now");
  await expect(row).toContainText("not confirmed");
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Check device enforcement",
  );
  // A read that succeeds again restores the host's confirmed status.
  await page.evaluate(() => {
    (window as any).failReads = false;
    window.dispatchEvent(new Event("focus"));
  });
  await expect(page.locator("[data-status-stale]")).toHaveCount(0);
  await expect(row).toContainText("Blocking now");
});
