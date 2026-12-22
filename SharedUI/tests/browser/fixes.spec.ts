import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { Snapshot } from "../../src/contract.ts";
import { isCompact, openSection } from "./helpers.ts";

/**
 * A fake host. Every command is recorded in `window.commands`; a test can
 * answer one itself by setting `window.respond(command, state)` (return
 * undefined to fall through, or `{ error }` to fail it).
 */
async function host(page: Page, state: Snapshot) {
  await page.addInitScript((initial) => {
    const w = window as any;
    w.state = initial;
    w.commands = [];
    const listeners = new Set<(event: { data: unknown }) => void>();
    w.chrome ??= {};
    w.chrome.webview = {
      addEventListener(_: string, fn: (event: { data: unknown }) => void) {
        listeners.add(fn);
      },
      removeEventListener(_: string, fn: (event: { data: unknown }) => void) {
        listeners.delete(fn);
      },
      postMessage(request: any) {
        const c = request.command;
        w.commands.push(c);
        const custom = w.respond?.(c, w.state);
        const reply =
          custom && "error" in custom
            ? { version: 1, id: request.id, ok: false, error: custom.error }
            : {
                version: 1,
                id: request.id,
                ok: true,
                result: custom ?? { snapshot: structuredClone(w.state) },
              };
        queueMicrotask(() => listeners.forEach((fn) => fn({ data: reply })));
      },
    };
  }, state);
}
const later = (m: number) => new Date(Date.now() + m * 60_000).toISOString();
const sent = (page: Page, type: string) =>
  page.evaluate(
    (t) => (window as any).commands.filter((c: any) => c.type === t),
    type,
  );

/** An enforcing iPhone with News blocking and Social's access open. */
function phone(): Snapshot {
  const s = previewSnapshot();
  s.platform = "ios";
  s.capabilities = [
    "editGroups",
    "temporaryAccess",
    "retreats",
    "retreatForm",
    "presets",
    "cancelUnlock",
  ];
  s.enforcementEnabled = true;
  s.enforcement = {
    state: "active",
    title: "Screen Time: Approved",
    detail: "Screen Time is on.",
  };
  delete s.schedule;
  delete s.summary;
  const [news, social] = s.groups;
  for (const g of s.groups) {
    delete g.accessOpensAt;
    delete g.lockdownUntil;
    g.temporaryPolicy = { ...g.temporaryPolicy, allowed: true };
  }
  news.status = "blocking";
  news.now = { state: "blocking", headline: "Blocking now" };
  delete news.suspendedUntil;
  social.status = "suspended";
  social.suspendedUntil = later(18);
  social.now = { state: "paused", changesAt: later(18), headline: "Paused" };
  return s;
}
const words = (n: number) =>
  Array.from({ length: n }, (_, i) => `word${i}`).join(" ");
async function askForAccess(page: Page, name: string) {
  await page.getByRole("button", { name: `Temporary access for ${name}` }).click();
  const dialog = page.getByRole("dialog", { name: /Temporary access/ });
  await dialog
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("read one thing then stop");
  await dialog.getByRole("radio", { name: "I planned this" }).check();
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
}

test("the page says when the first status has arrived, for host smoke tests", async ({
  page,
}) => {
  await host(page, phone());
  await page.goto("/");
  await expect(page.locator("[data-holdfast-ready='1']")).toHaveCount(1);
});

test("an unreachable workspace keeps the last groups, marked unconfirmed, and never says nothing is blocked", async ({
  page,
}) => {
  const state = phone();
  state.platform = "windows";
  await host(page, state);
  await page.goto("/");
  await expect(page.getByRole("button", { name: "Edit News & opinion" })).toBeVisible();
  await page.evaluate(() => {
    const w = window as any;
    w.state.workspaceUnavailable = true;
    w.state.groups = [];
    w.state.errorMessage = "The Holdfast service is not running.";
  });
  await page.getByRole("button", { name: "Edit News & opinion" }).focus();
  await page.evaluate(() => window.dispatchEvent(new Event("focus")));
  await expect(page.locator("[data-workspace-unavailable]")).toBeVisible();
  await expect(page.locator("[data-host-error]")).toContainText(
    "service is not running",
  );
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Blocking status unavailable",
  );
  await expect(page.getByText("Nothing is blocked right now")).toHaveCount(0);
  // The last groups seen, never as confirmed blocking.
  const row = page.getByRole("button", { name: "Edit News & opinion" });
  await expect(row).toBeVisible();
  await expect(row).not.toContainText("Blocking now");
});

test("with no workspace and no groups seen yet, the empty state does not invite starting over", async ({
  page,
}) => {
  const state = phone();
  state.groups = [];
  state.retreatGroups = [];
  state.workspaceUnavailable = true;
  await host(page, state);
  await page.goto("/");
  await expect(page.locator("[data-workspace-empty]")).toBeVisible();
  await expect(page.locator("[data-preset]")).toHaveCount(0);
});

test("a locked preset asks first; one tap never adds a locked group", async ({
  page,
}) => {
  const state = phone();
  state.groups = [];
  state.retreatGroups = [];
  await host(page, state);
  await page.goto("/");
  await page.locator('[data-preset="hard-block"]').click();
  const ask = page.getByRole("dialog", { name: "Add “Hard block”?" });
  await expect(ask).toContainText("daily confirmations");
  expect(await sent(page, "installPreset")).toHaveLength(0);
  await ask.getByRole("button", { name: "Cancel" }).click();
  expect(await sent(page, "installPreset")).toHaveLength(0);
  await page.locator('[data-preset="hard-block"]').click();
  await page.getByRole("button", { name: "Add it" }).click();
  expect(await sent(page, "installPreset")).toMatchObject([
    { presetID: "hard-block" },
  ]);
});

test("bypass history shows what the person wrote, for the period the panel showed", async ({
  page,
}) => {
  const state = phone();
  state.bypasses[0].reflection = "answer the one message from school";
  await host(page, state);
  await page.goto("/");
  const toggle = page.getByRole("button", { name: /^Bypasses/ });
  if ((await toggle.getAttribute("aria-expanded")) === "false") await toggle.click();
  await page.getByLabel("Bypass period").selectOption("90");
  await page.getByRole("button", { name: "Bypass history" }).click();
  const history = page.getByRole("dialog", { name: "Bypass history" });
  await expect(history.getByLabel("Time range")).toHaveValue("90");
  await expect(history.locator("[data-bypass-reflection]")).toContainText(
    "answer the one message from school",
  );
});

test("open temporary access can be extended while the host still offers time", async ({
  page,
}) => {
  const state = phone();
  state.groups[1].temporaryPolicy.durations = [15, 30];
  await host(page, state);
  await page.goto("/");
  await page
    .getByRole("button", { name: "More temporary access for Social feeds" })
    .click();
  await expect(page.getByRole("dialog", { name: /Temporary access · Social/ })).toBeVisible();
});

test("an older host that lists no durations is not asked for an extension", async ({
  page,
}) => {
  await host(page, phone());
  await page.goto("/");
  await expect(page.getByRole("button", { name: "Resume blocking" })).toBeVisible();
  await expect(
    page.getByRole("button", { name: /More temporary access/ }),
  ).toHaveCount(0);
});

test("a running retreat's unlock progress shows on its card", async ({ page }) => {
  const state = phone();
  state.retreats[0].unlock = { phase: "waiting", at: later(60 * 24) };
  await host(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: "Retreats", exact: true }).first().click();
  await expect(page.locator("[data-retreat-unlock]")).toContainText("Unlocking");
});

test("a shorter new passage starts on its first page, and a failed request says why", async ({
  page,
}) => {
  await host(page, phone());
  await page.goto("/");
  await page.evaluate(
    (long) => {
      const w = window as any;
      w.respond = (c: any) => {
        if (c.type !== "requestTemporaryAccess") return undefined;
        w.asked = (w.asked ?? 0) + 1;
        if (w.asked === 1)
          return {
            challenge: {
              id: "long",
              title: "Temporary access",
              passage: long,
              detail: "Type it.",
              expiresAt: new Date(Date.now() + 1500).toISOString(),
            },
          };
        if (w.asked === 2) return { error: "The device is busy; try again." };
        return {
          challenge: {
            id: "short",
            title: "Temporary access",
            passage: "keep the plan",
            detail: "Type it.",
            expiresAt: new Date(Date.now() + 600_000).toISOString(),
          },
        };
      };
    },
    words(200),
  );
  await askForAccess(page, "News & opinion");
  const dialog = page.getByRole("dialog", { name: "Temporary access" });
  await dialog.getByRole("button", { name: "Next passage page" }).click();
  await dialog.getByRole("button", { name: "Next passage page" }).click();
  await expect(dialog.locator("canvas")).toHaveAttribute("aria-label", /page 3:/);
  // Expired: asking again fails, and the reason is not hidden behind "expired".
  await expect(dialog.locator("[data-challenge-over]")).toBeVisible();
  await dialog.getByRole("button", { name: "Request a new passage" }).click();
  await expect(dialog.locator("[data-challenge-over]")).toContainText(
    "The device is busy; try again.",
  );
  await expect(dialog.locator("[data-challenge-over]")).toContainText("expired");
  await dialog.getByRole("button", { name: "Request a new passage" }).click();
  await expect(dialog.locator("canvas")).toHaveAttribute(
    "aria-label",
    "Confirmation passage, page 1: keep the plan",
  );
  await expect(dialog.getByRole("button", { name: "Next passage page" })).toHaveCount(0);
});

test("a host message shows inside the open editor, not hidden behind it", async ({
  page,
}) => {
  const state = phone();
  const news = state.groups[0];
  news.changePolicy = { kind: "passage", words: 40, delayDays: 0 };
  news.canEdit = false;
  delete news.unlock;
  await host(page, state);
  await page.goto("/");
  await page.evaluate(() => {
    const w = window as any;
    w.respond = (c: any, s: any) =>
      c.type === "requestGroupUnlock"
        ? { snapshot: structuredClone(s), message: "Unlock requested on this iPhone." }
        : undefined;
  });
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  const editor = page.getByRole("dialog", { name: "Edit blocking group" });
  await openSection(page, "Lock");
  await editor.getByRole("button", { name: "Start unlock…" }).click();
  await expect(editor.locator("[data-dialog-notice]")).toHaveText(
    "Unlock requested on this iPhone.",
  );
});

test("closing the schedule section on a phone never leaves Save stuck", async ({
  page,
}) => {
  test.skip(!isCompact(page), "The range list is the phone's schedule editor");
  await host(page, phone());
  await page.goto("/");
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  const editor = page.getByRole("dialog", { name: "Edit blocking group" });
  await openSection(page, "When");
  await editor.getByRole("button", { name: "Add time range" }).click();
  await expect(editor.locator("[data-editor-problem]")).toBeVisible();
  await expect(editor.getByRole("button", { name: "Save group" })).toBeDisabled();
  await editor.locator(".section-toggle").filter({ hasText: /^When/ }).click();
  await expect(editor.locator("[data-editor-problem]")).toHaveCount(0);
  await expect(editor.getByRole("button", { name: "Save group" })).toBeEnabled();
});

test("the phone's + menu works from the keyboard", async ({ page }) => {
  test.skip(!isCompact(page), "Phone title bar only");
  await host(page, phone());
  await page.goto("/");
  const add = page.getByRole("button", { name: "Add" });
  await expect(add).toHaveAttribute("aria-haspopup", "menu");
  await add.focus();
  await page.keyboard.press("ArrowDown");
  const items = page.getByRole("menuitem");
  await expect(items.first()).toBeFocused();
  await page.keyboard.press("ArrowDown");
  await expect(items.nth(1)).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(items).toHaveCount(0);
  await expect(add).toBeFocused();
});

test("the bottom tab bar has one column per tab", async ({ page }) => {
  test.skip(!isCompact(page), "Phone tab bar only");
  const state = phone();
  state.capabilities = state.capabilities.filter((c) => c !== "retreats");
  await host(page, state);
  await page.goto("/");
  const tabs = page.locator(".tab-bar nav button");
  await expect(tabs).toHaveCount(3);
  const widths = await tabs.evaluateAll((b) =>
    b.map((v) => v.getBoundingClientRect().width),
  );
  const bar = await page.locator(".tab-bar nav").evaluate((v) => v.clientWidth);
  expect(Math.abs(widths[0] * 3 - bar)).toBeLessThan(3);
});

// Found by hand on an iPhone simulator, where the keyboard halves the page.
test("the passage stays in view, at the typed line, with a phone keyboard up", async ({
  page,
}) => {
  test.skip(!isCompact(page));
  await host(page, phone());
  await page.goto("/");
  const passage = Array.from({ length: 70 }, (_, i) => `word${i}`).join(" ");
  await page.evaluate((text) => {
    (window as any).respond = (c: any) =>
      c.type === "requestTemporaryAccess"
        ? {
            challenge: {
              id: "long",
              title: "Temporary access",
              passage: text,
              detail: "Type it.",
              expiresAt: new Date(Date.now() + 600_000).toISOString(),
            },
          }
        : undefined;
  }, passage);
  await askForAccess(page, "News & opinion");
  const dialog = page.getByRole("dialog", { name: "Temporary access" });
  const width = page.viewportSize()!.width;
  await page.setViewportSize({ width, height: 505 });
  const field = dialog.locator("textarea");
  const view = dialog.locator(".passage-view");
  await field.fill(passage.split(" ").slice(0, 45).join(" "));
  await dialog.evaluate((d) => (d.scrollTop = d.scrollHeight));
  await expect
    .poll(() =>
      dialog.evaluate((d) => {
        const strip = d.querySelector(".passage-view")!.getBoundingClientRect();
        const top = d.querySelector(".dialog-top")!.getBoundingClientRect();
        return strip.top >= top.bottom - 1 && strip.height > 60;
      }),
    )
    .toBe(true);
  expect(await view.evaluate((v) => v.scrollTop)).toBeGreaterThan(0);
  await field.fill("");
  await expect.poll(() => view.evaluate((v) => v.scrollTop)).toBe(0);
});

test("a refused save scrolls up to its reason", async ({ page }) => {
  await host(page, phone());
  await page.goto("/");
  await page.evaluate(() => {
    (window as any).respond = (c: any) =>
      c.type === "saveGroup" ? { error: "Invalid website: not" } : undefined;
  });
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  const dialog = page.getByRole("dialog");
  await page.setViewportSize({
    width: page.viewportSize()!.width,
    height: 505,
  });
  while (await dialog.locator('.section-toggle[aria-expanded="false"]').count())
    await dialog.locator('.section-toggle[aria-expanded="false"]').first().click();
  for (let attempt = 0; attempt < 2; attempt++) {
    await dialog.evaluate((d) => (d.scrollTop = d.scrollHeight));
    await dialog.getByRole("button", { name: "Save group" }).click();
    await expect(dialog.getByText("Invalid website: not")).toBeInViewport({
      ratio: 1,
    });
    await expect
      .poll(() =>
        dialog.evaluate(
          (d) =>
            d.querySelector(".banner.error")!.getBoundingClientRect().top >=
            d.querySelector(".dialog-top")!.getBoundingClientRect().bottom - 1,
        ),
      )
      .toBe(true);
  }
});
