import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { Snapshot } from "../../src/contract.ts";
import { noHorizontalOverflow, openSection } from "./helpers.ts";

/**
 * A fake host with peeks (and hall passes); every command is recorded in
 * `window.commands`. It answers the peek commands the way a host would; the
 * UI decides nothing.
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
        const s = w.state;
        const bump = () => (s.revision = `r${w.commands.length}`);
        if (c.type === "usePeek") {
          const now = Date.now();
          const endsAt = new Date(now + s.peek.minutes * 60_000).toISOString();
          s.peek.active = {
            groupIDs: c.groupIDs,
            startedAt: new Date(now).toISOString(),
            endsAt,
          };
          s.peek.availableAt = new Date(
            now + s.peek.intervalHours * 3_600_000,
          ).toISOString();
          s.peek.unavailableReason = "A peek is running on this device.";
          for (const g of s.groups) {
            delete g.peekEligible;
            if (c.groupIDs.includes(g.id)) {
              g.peekUntil = endsAt;
              g.status = "suspended";
              g.now = {
                state: "paused",
                changesAt: endsAt,
                headline: "Paused",
              };
            }
          }
          bump();
        }
        if (c.type === "setPeekSettings") {
          if (
            c.minutes > s.peek.minutes ||
            c.intervalHours < s.peek.intervalHours
          )
            s.peek.pending = {
              minutes: c.minutes,
              intervalHours: c.intervalHours,
              effectiveAt: new Date(Date.now() + 7 * 86_400_000).toISOString(),
            };
          else {
            s.peek.minutes = c.minutes;
            s.peek.intervalHours = c.intervalHours;
            delete s.peek.pending;
          }
          bump();
        }
        if (c.type === "cancelPeekChange") {
          delete s.peek.pending;
          bump();
        }
        if (c.type === "saveGroup") {
          const i = s.groups.findIndex((g: any) => g.id === c.group.id);
          s.groups[i] = { ...c.group, status: s.groups[i].status };
          bump();
        }
        const reply = {
          version: 1,
          id: request.id,
          ok: true,
          result: { snapshot: structuredClone(s) },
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

/**
 * An enforcing iPhone with a peek available: Social and News blocking and
 * peekable, Video idle and not.
 */
function peekState(): Snapshot {
  const s = previewSnapshot();
  s.platform = "ios";
  s.capabilities = ["editGroups", "temporaryAccess", "hallPass", "peek"];
  s.enforcementEnabled = true;
  s.enforcement = {
    state: "active",
    title: "Screen Time: Approved",
    headline: "Screen Time on",
    detail: "Screen Time is on.",
  };
  delete s.schedule;
  delete s.summary;
  const [news, social, video] = s.groups;
  for (const g of s.groups) {
    delete g.accessOpensAt;
    delete g.lockdownUntil;
    delete g.suspendedUntil;
  }
  s.groups = [video, news, social];
  news.status = "blocking";
  news.now = {
    state: "blocking",
    changesAt: later(120),
    headline: "Blocking now · until later",
  };
  news.peekEligible = { ok: true };
  news.hallPassEligible = { ok: true };
  social.status = "blocking";
  social.now = {
    state: "blocking",
    changesAt: later(60),
    headline: "Blocking now · until soon",
  };
  social.peekEligible = { ok: true };
  social.hallPassEligible = { ok: true };
  video.status = "allowed";
  video.now = { state: "idle", headline: "No blocks in the next week" };
  video.peekEligible = { ok: false, reason: "Not blocking right now" };
  video.hallPassEligible = { ok: true };
  s.bypasses = [];
  s.retreats = [];
  s.hallPass = {
    perWeek: 2,
    left: 2,
    durations: [30, 60, 120, 240, 480],
    minimumReason: 20,
  };
  s.peek = { minutes: 8, intervalHours: 8 };
  return s;
}
/** A peek running on Social (6 minutes left) and a hall pass on News. */
function activeState(): Snapshot {
  const s = peekState();
  const peekEnds = later(6);
  const passEnds = later(90);
  const social = s.groups.find((g) => g.id === "social")!;
  const news = s.groups.find((g) => g.id === "news")!;
  social.peekUntil = peekEnds;
  social.status = "suspended";
  social.now = { state: "paused", changesAt: peekEnds, headline: "Paused" };
  social.peekEligible = { ok: false, reason: "Already peeking" };
  news.hallPassUntil = passEnds;
  news.status = "suspended";
  news.now = { state: "paused", changesAt: passEnds, headline: "Paused" };
  news.peekEligible = { ok: false, reason: "Already on a hall pass" };
  s.peek = {
    minutes: 8,
    intervalHours: 8,
    availableAt: later(8 * 60 - 2),
    unavailableReason: "A peek is running on this device.",
    active: {
      groupIDs: ["social"],
      startedAt: later(-2),
      endsAt: peekEnds,
    },
  };
  s.hallPass = {
    ...s.hallPass!,
    left: 1,
    unavailableReason: "A hall pass is already running on this device.",
    active: {
      groupIDs: ["news"],
      startedAt: later(-30),
      endsAt: passEnds,
      reason: "Reading the long article for the book club",
    },
  };
  return s;
}

test("a row's Peek button starts a peek for that group in one tap", async ({
  page,
}) => {
  await host(page, peekState());
  await page.goto("/");
  // Only blocking groups the host says yes to offer it.
  await expect(
    page.getByRole("button", { name: "Peek at Video for 8 minutes" }),
  ).toHaveCount(0);
  const button = page.getByRole("button", {
    name: "Peek at Social feeds for 8 minutes",
  });
  await expect(button).toHaveText("Peek");
  // It sits beside the temporary-access button.
  await expect(
    page
      .locator('[data-group-access="social"]')
      .getByRole("button", { name: "Temporary access for Social feeds" }),
  ).toBeVisible();
  await button.click();
  expect(await sent(page, "usePeek")).toEqual([
    { type: "usePeek", revision: "preview-1", groupIDs: ["social"] },
  ]);
  await expect(page.locator("[data-peek-active]")).toContainText(
    "Peek · Social feeds · 8 min left",
  );
  // No row offers another peek while one runs.
  await expect(page.locator(".peek-button")).toHaveCount(0);
});

test("the header says a peek is available, and the chooser peeks at chosen groups", async ({
  page,
}) => {
  await host(page, peekState());
  await page.goto("/");
  const action = page.locator("[data-peek-action]");
  await expect(action.getByRole("button")).toHaveText("Peek · 8 min");
  await expect(action.locator("[data-peek-available]")).toHaveText(
    "Peek available",
  );
  await action.getByRole("button").click();
  const dialog = page.getByRole("dialog", { name: "Peek" });
  // Only blocking groups the host allows, blocking-first order.
  const names = await dialog
    .locator("[data-peek-group] > span")
    .evaluateAll((spans) => spans.map((s) => s.firstChild?.textContent));
  expect(names).toEqual(["Social feeds", "News & opinion"]);
  const confirm = dialog.getByRole("button", { name: "Peek for 8 min" });
  await expect(confirm).toBeDisabled();
  await dialog.getByRole("checkbox", { name: /^News & opinion/ }).check();
  await dialog.getByRole("checkbox", { name: /^Social feeds/ }).check();
  await expect(dialog.locator("[data-peek-summary]")).toHaveText(
    /^Social feeds and News & opinion stop blocking on this iPhone until .*, then blocking comes back on its own\. Your next peek is 8 hours after this one starts\.$/,
  );
  expect(await noHorizontalOverflow(page)).toBe(true);
  await confirm.click();
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "usePeek")).toEqual([
    {
      type: "usePeek",
      revision: "preview-1",
      groupIDs: ["social", "news"],
    },
  ]);
  await expect(page.locator("[data-peek-active]")).toContainText(
    "Peek · Social feeds, News & opinion · 8 min left",
  );
  // The header now says when the next one is, with the host's reason.
  await expect(action.getByRole("button")).toBeDisabled();
  await expect(action.locator("[data-peek-next]")).toHaveText(
    /^Next peek (at|tomorrow) /,
  );
  await expect(action.locator("[data-peek-unavailable]")).toHaveText(
    "A peek is running on this device.",
  );
});

test("a running peek counts down with no end or extend button, beside a running hall pass", async ({
  page,
}) => {
  await page.clock.install();
  await host(page, activeState());
  await page.goto("/");
  const banner = page.locator("[data-peek-active]");
  await expect(banner).toContainText("Peek · Social feeds · 6 min left");
  await expect(banner.getByRole("button")).toHaveCount(0);
  // Both banners show.
  await expect(page.locator("[data-hall-pass-active]")).toContainText(
    "Hall pass · News & opinion · until",
  );
  // It ticks on its own.
  await page.clock.runFor(61_000);
  await expect(banner).toContainText("Peek · Social feeds · 5 min left");
  // Rows say what is pausing them, and never offer to cancel it.
  await expect(
    page
      .getByRole("button", { name: "Edit Social feeds" })
      .locator(".row-headline"),
  ).toHaveText(/^Peek until /);
  await expect(
    page
      .getByRole("button", { name: "Edit News & opinion" })
      .locator(".row-headline"),
  ).toHaveText(/^Hall pass until /);
  await expect(
    page.getByRole("button", { name: "Resume blocking" }),
  ).toHaveCount(0);
  await expect(page.locator('[data-group-access="social"]')).toHaveCount(0);
  await expect(
    page.locator("[data-peek-action]").locator("[data-peek-next]"),
  ).toHaveText(/^Next peek /);
});

test("settings: peek length and gap, a delayed loosening that can be cancelled", async ({
  page,
}) => {
  await host(page, peekState());
  await page.goto("/");
  await page
    .getByRole("button", { name: "Settings", exact: true })
    .first()
    .click();
  const section = page.locator("[data-peek-settings]");
  await expect(section).toContainText(
    "Shorter peeks or longer gaps apply now; longer peeks or shorter gaps apply 7 days later.",
  );
  // Under the hall passes panel.
  const order = await page
    .locator("main")
    .evaluate((m) =>
      [
        ...m.querySelectorAll(
          "[data-hall-pass-settings], [data-peek-settings]",
        ),
      ].map((e) => (e.matches("[data-peek-settings]") ? "peek" : "hall")),
    );
  expect(order).toEqual(["hall", "peek"]);
  const length = section.getByRole("combobox", { name: "Peek length" });
  const gap = section.getByRole("combobox", { name: "Time between peeks" });
  await expect(length).toHaveValue("8");
  await expect(gap).toHaveValue("8");
  for (const control of [length, gap])
    expect((await control.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  await length.selectOption("10");
  expect(await sent(page, "setPeekSettings")).toEqual([
    {
      type: "setPeekSettings",
      revision: "preview-1",
      minutes: 10,
      intervalHours: 8,
    },
  ]);
  const pending = section.locator("[data-peek-pending]");
  await expect(pending).toContainText(
    /^Changes to 10 min every 8 h (on|at|tomorrow) /,
  );
  await expect(section.locator("[data-peek-now]")).toContainText(
    "8 min every 8 h now",
  );
  // The second control sends both values, starting from the waiting change.
  await gap.selectOption("6");
  expect((await sent(page, "setPeekSettings"))[1]).toEqual(
    expect.objectContaining({ minutes: 10, intervalHours: 6 }),
  );
  await expect(pending).toContainText(/^Changes to 10 min every 6 h /);
  const cancel = pending.getByRole("button", { name: "Cancel change" });
  expect((await cancel.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  await cancel.click();
  expect(await sent(page, "cancelPeekChange")).toEqual([
    expect.objectContaining({ type: "cancelPeekChange" }),
  ]);
  await expect(pending).toHaveCount(0);
  // Tightening applies at once.
  await length.selectOption("5");
  await expect(section.locator("[data-peek-now]")).toContainText(
    "5 min every 8 h now",
  );
  expect(await noHorizontalOverflow(page)).toBe(true);
});

test("the group editor's switch names hall passes and peeks", async ({
  page,
}) => {
  await host(page, peekState());
  await page.goto("/");
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  await openSection(page, "Temporary access");
  const editor = page.getByRole("dialog", { name: "Edit blocking group" });
  const box = editor.getByRole("checkbox", {
    name: /^Hall passes and peeks can pause this group/,
  });
  await expect(box).toBeChecked();
  await box.uncheck();
  await editor.getByRole("button", { name: "Save group" }).click();
  await expect(editor).toHaveCount(0);
  const [save] = await sent(page, "saveGroup");
  expect(save.group.hallPassAllowed).toBe(false);
});

test("history lists a peek as Peek", async ({ page }) => {
  const s = peekState();
  s.bypasses = [
    {
      id: "pk",
      groupID: "social",
      groupName: "Social feeds",
      startedAt: later(-30),
      endsAt: later(-22),
      reason: "peek",
    },
  ];
  await host(page, s);
  await page.goto("/");
  const toggle = page.getByRole("button", { name: /^Bypasses/ });
  if ((await toggle.getAttribute("aria-expanded")) === "false")
    await toggle.click();
  await page.getByRole("button", { name: "Bypass history" }).click();
  const row = page
    .getByRole("dialog", { name: "Bypass history" })
    .locator("article")
    .first();
  await expect(row).toContainText("Social feeds");
  await expect(row).toContainText("Peek");
});

test("nothing about peeks shows without the capability", async ({ page }) => {
  const s = peekState();
  s.capabilities = ["editGroups", "temporaryAccess", "hallPass"];
  await host(page, s);
  await page.goto("/");
  await expect(page.locator("[data-hall-pass-action]")).toBeVisible();
  await expect(page.locator("[data-peek-action]")).toHaveCount(0);
  await expect(page.locator(".peek-button")).toHaveCount(0);
});

test("at 390px rows, header and banners fit without scrolling sideways", async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await host(page, peekState());
  await page.goto("/");
  const row = page.locator('[data-group-access="social"]');
  const peek = row.getByRole("button", { name: /^Peek at Social feeds/ });
  const access = row.getByRole("button", {
    name: "Temporary access for Social feeds",
  });
  await expect(peek).toBeVisible();
  await expect(access).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
  // Both buttons stay inside the row, tall enough to tap.
  const rowBox = (await row.boundingBox())!;
  for (const button of [peek, access]) {
    const box = (await button.boundingBox())!;
    expect(box.height).toBeGreaterThanOrEqual(44);
    expect(box.x + box.width).toBeLessThanOrEqual(rowBox.x + rowBox.width);
  }
  expect(
    (await page
      .locator("[data-peek-action]")
      .getByRole("button")
      .boundingBox())!.height,
  ).toBeGreaterThanOrEqual(44);
  await peek.click();
  await expect(page.locator("[data-peek-active]")).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
});
