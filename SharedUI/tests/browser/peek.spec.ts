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
          // One group per peek, from that group's own peek.
          const now = Date.now();
          const endsAt = new Date(now + s.peek.minutes * 60_000).toISOString();
          const back = new Date(
            now + s.peek.intervalHours * 3_600_000,
          ).toISOString();
          s.peek.activePeeks = [
            ...(s.peek.activePeeks ?? []),
            {
              groupID: c.groupID,
              startedAt: new Date(now).toISOString(),
              endsAt,
            },
          ];
          for (const g of s.groups)
            if (g.id === c.groupID) {
              g.peekUntil = endsAt;
              g.peekAvailableAt = back;
              g.peekEligible = { ok: false, reason: "A peek is running." };
              g.status = "suspended";
              g.now = {
                state: "paused",
                changesAt: endsAt,
                headline: "Paused",
              };
            }
          s.peek.availableCount = s.groups.filter(
            (g: any) => g.peekEligible?.ok,
          ).length;
          s.peek.nextAvailableAt = s.groups
            .map((g: any) => g.peekAvailableAt)
            .filter(Boolean)
            .sort()[0];
          bump();
        }
        if (c.type === "useBonusPeek") {
          // A bonus peek: never touches the group's regular peek; its cost
          // comes off every peek for the cost duration.
          const now = Date.now();
          const minutes = s.peek.effectiveMinutes;
          const cost = Math.ceil(minutes / 5);
          const endsAt = new Date(now + minutes * 60_000).toISOString();
          s.peek.activePeeks = [
            ...(s.peek.activePeeks ?? []),
            {
              groupID: c.groupID,
              startedAt: new Date(now).toISOString(),
              endsAt,
              bonus: true,
            },
          ];
          s.peek.penalties = [
            ...(s.peek.penalties ?? []),
            {
              minutes: cost,
              expiresAt: new Date(
                now + s.peek.bonusPenaltyDays * 86_400_000,
              ).toISOString(),
            },
          ];
          s.peek.effectiveMinutes = Math.max(1, minutes - cost);
          const next = s.peek.effectiveMinutes;
          for (const g of s.groups) {
            if (!g.bonusPeek) continue;
            g.bonusPeek = {
              ...g.bonusPeek,
              minutes: next,
              cost: Math.ceil(next / 5),
            };
            if (g.id === c.groupID) {
              g.bonusPeek = { ...g.bonusPeek, ok: false, reason: "A peek is running." };
              g.peekUntil = endsAt;
              g.status = "suspended";
              g.now = { state: "paused", changesAt: endsAt, headline: "Paused" };
            }
          }
          bump();
        }
        if (c.type === "setPeekSettings" && c.bonusPenaltyDays !== undefined) {
          if (c.bonusPenaltyDays < s.peek.bonusPenaltyDays)
            s.peek.pendingBonusPenaltyDays = {
              value: c.bonusPenaltyDays,
              effectiveAt: new Date(Date.now() + 4 * 86_400_000).toISOString(),
            };
          else {
            s.peek.bonusPenaltyDays = c.bonusPenaltyDays;
            delete s.peek.pendingBonusPenaltyDays;
          }
        }
        if (c.type === "setPeekSettings") {
          // Like the host: each stricter part applies now, the rest waits 4 days.
          const looser =
            c.minutes > s.peek.minutes || c.intervalHours < s.peek.intervalHours;
          s.peek.minutes = Math.min(s.peek.minutes, c.minutes);
          s.peek.intervalHours = Math.max(s.peek.intervalHours, c.intervalHours);
          if (looser)
            s.peek.pending = {
              minutes: c.minutes,
              intervalHours: c.intervalHours,
              effectiveAt: new Date(Date.now() + 4 * 86_400_000).toISOString(),
            };
          else delete s.peek.pending;
          bump();
        }
        if (c.type === "cancelPeekChange") {
          delete s.peek.pending;
          delete s.peek.pendingBonusPenaltyDays;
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
  s.peek = { minutes: 8, intervalHours: 8, availableCount: 2 };
  return s;
}
/**
 * Peeks running on Social (6 minutes left) and News (3 minutes left), each
 * from its own peek, and a hall pass on Video.
 */
function activeState(): Snapshot {
  const s = peekState();
  const socialEnds = later(6);
  const newsEnds = later(3);
  const passEnds = later(90);
  const social = s.groups.find((g) => g.id === "social")!;
  const news = s.groups.find((g) => g.id === "news")!;
  const video = s.groups.find((g) => g.id === "video")!;
  for (const [g, ends] of [
    [social, socialEnds],
    [news, newsEnds],
  ] as const) {
    g.peekUntil = ends;
    g.status = "suspended";
    g.now = { state: "paused", changesAt: ends, headline: "Paused" };
    g.peekEligible = { ok: false, reason: "A peek is running." };
    g.peekAvailableAt = later(8 * 60 - 5);
  }
  video.hallPassUntil = passEnds;
  video.peekEligible = { ok: false, reason: "Already paused by the hall pass." };
  s.peek = {
    minutes: 8,
    intervalHours: 8,
    availableCount: 0,
    nextAvailableAt: later(8 * 60 - 5),
    activePeeks: [
      { groupID: "news", startedAt: later(-5), endsAt: newsEnds },
      { groupID: "social", startedAt: later(-2), endsAt: socialEnds },
    ],
  };
  s.hallPass = {
    ...s.hallPass!,
    left: 1,
    unavailableReason: "A hall pass is already running on this device.",
    active: {
      groupIDs: ["video"],
      startedAt: later(-30),
      endsAt: passEnds,
      reason: "Reading the long article for the book club",
    },
  };
  return s;
}

test("each row's Peek button peeks at that group alone, and the others keep theirs", async ({
  page,
}) => {
  await host(page, peekState());
  await page.goto("/");
  // Only blocking groups the host says yes to offer it.
  await expect(
    page.getByRole("button", { name: "Peek at Video for 8 minutes" }),
  ).toHaveCount(0);
  const social = page.getByRole("button", {
    name: "Peek at Social feeds for 8 minutes",
  });
  const news = page.getByRole("button", {
    name: "Peek at News & opinion for 8 minutes",
  });
  await expect(social).toHaveText("Peek");
  await expect(news).toHaveText("Peek");
  // It sits beside the temporary-access button.
  await expect(
    page
      .locator('[data-group-access="social"]')
      .getByRole("button", { name: "Temporary access for Social feeds" }),
  ).toBeVisible();
  await social.click();
  expect(await sent(page, "usePeek")).toEqual([
    { type: "usePeek", revision: "preview-1", groupID: "social" },
  ]);
  await expect(page.locator("[data-peek-active]")).toContainText(
    "Peek · Social feeds · 8 min left",
  );
  // Social's peek is used; News still has its own.
  await expect(social).toHaveCount(0);
  await expect(news).toBeVisible();
  await expect(page.locator("[data-peek-summary]")).toHaveText(
    "1 peek available",
  );
  await news.click();
  expect((await sent(page, "usePeek"))[1]).toEqual(
    expect.objectContaining({ type: "usePeek", groupID: "news" }),
  );
  await expect(page.locator("[data-peek-countdown]")).toHaveText(
    /^Peeks · (News & opinion 8 min, Social feeds 8 min|Social feeds 8 min, News & opinion 8 min)$/,
  );
  await expect(page.locator(".peek-button")).toHaveCount(0);
  await expect(page.locator("[data-peek-summary]")).toHaveText(
    /^Next peek (at|tomorrow) /,
  );
});

test("the header sums up the peeks and opens a chooser with each group's state", async ({
  page,
}) => {
  await host(page, peekState());
  await page.goto("/");
  const action = page.locator("[data-peek-action]");
  await expect(action.getByRole("button")).toHaveText("2 peeks available");
  await expect(action.locator("[data-peek-terms]")).toHaveText(
    "8 min each · every 8 h",
  );
  await action.getByRole("button").click();
  const dialog = page.getByRole("dialog", { name: "Peeks" });
  await expect(dialog.locator("[data-peek-rule]")).toHaveText(
    "Each group has its own peek: 8 minutes, once every 8 hours. Peeking one group never uses another's.",
  );
  // Every group with its own state, peekable ones first; no multi-select.
  const rows = dialog.locator("[data-peek-group]");
  expect(
    await rows.evaluateAll((els) =>
      els.map((e) => [
        e.querySelector("strong")!.textContent,
        e.getAttribute("data-peek-state"),
        e.querySelector("small")!.textContent,
      ]),
    ),
  ).toEqual([
    ["Social feeds", "available", "Peek available"],
    ["News & opinion", "available", "Peek available"],
    ["Video", "unavailable", "Not blocking right now"],
  ]);
  await expect(dialog.getByRole("checkbox")).toHaveCount(0);
  expect(await noHorizontalOverflow(page)).toBe(true);
  await dialog
    .getByRole("button", { name: "Peek at News & opinion for 8 minutes" })
    .click();
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "usePeek")).toEqual([
    { type: "usePeek", revision: "preview-1", groupID: "news" },
  ]);
  await expect(action.getByRole("button")).toHaveText("1 peek available");
  // Reopened, News says it is peeking and Social still has its peek.
  await action.getByRole("button").click();
  await expect(
    dialog.locator('[data-peek-group="news"] small'),
  ).toHaveText("Peeking · 8 min left");
  await expect(
    dialog.locator('[data-peek-group="social"]'),
  ).toHaveAttribute("data-peek-state", "available");
  await dialog.getByRole("button", { name: "Done" }).click();
  await expect(dialog).toHaveCount(0);
});

test("several running peeks count down together, with no end or extend button, beside a hall pass", async ({
  page,
}) => {
  await page.clock.install();
  await host(page, activeState());
  await page.goto("/");
  const banner = page.locator("[data-peek-active]");
  await expect(banner.locator("[data-peek-countdown]")).toHaveText(
    "Peeks · Social feeds 6 min, News & opinion 3 min",
  );
  await expect(banner).toContainText(/Each ends on its own, the last at /);
  await expect(banner.getByRole("button")).toHaveCount(0);
  await expect(page.locator("[data-hall-pass-active]")).toContainText(
    "Hall pass · Video · until",
  );
  // It ticks on its own, and News drops off when its peek ends.
  await page.clock.runFor(61_000);
  await expect(banner.locator("[data-peek-countdown]")).toHaveText(
    "Peeks · Social feeds 5 min, News & opinion 2 min",
  );
  await page.clock.runFor(2 * 60_000);
  await expect(banner.locator("[data-peek-countdown]")).toHaveText(
    "Peek · Social feeds · 3 min left",
  );
  // Rows say what is pausing them, and never offer to cancel it.
  for (const name of ["Social feeds", "News & opinion"])
    await expect(
      page.getByRole("button", { name: `Edit ${name}` }).locator(".row-headline"),
    ).toHaveText(/^Peek until /);
  await expect(
    page.getByRole("button", { name: "Resume blocking" }),
  ).toHaveCount(0);
  await expect(page.locator('[data-group-access="social"]')).toHaveCount(0);
  await expect(page.locator("[data-peek-summary]")).toHaveText(/^Next peek /);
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
    "Shorter peeks or longer gaps apply now; longer peeks or shorter gaps apply 4 days later.",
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
  const gap = section.getByRole("combobox", { name: "Time between a group's peeks" });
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
    "8 min per group every 8 h now",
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
  // Tightening applies at once, once confirmed.
  await length.selectOption("5");
  await page
    .getByRole("dialog", { name: "Make peeks stricter?" })
    .getByRole("button", { name: "Make stricter" })
    .click();
  await expect(section.locator("[data-peek-now]")).toContainText(
    "5 min per group every 8 h now",
  );
  expect(await noHorizontalOverflow(page)).toBe(true);
});

test("making peeks stricter asks first; loosening does not", async ({
  page,
  browserName,
}) => {
  await host(page, peekState());
  await page.goto("/");
  await page
    .getByRole("button", { name: "Settings", exact: true })
    .first()
    .click();
  const section = page.locator("[data-peek-settings]");
  const length = section.getByRole("combobox", { name: "Peek length" });
  const gap = section.getByRole("combobox", { name: "Time between a group's peeks" });
  const dialog = page.getByRole("dialog", { name: "Make peeks stricter?" });

  // Stricter: the dialog names the change, and Cancel sends nothing.
  await length.selectOption("6");
  await expect(dialog).toBeVisible();
  await expect(dialog.locator("p")).toHaveText([
    "Peeks become 6 min (from 8).",
    "This applies now. Making it less strict again takes 4 days.",
  ]);
  const cancel = dialog.getByRole("button", { name: "Cancel", exact: true });
  const make = dialog.getByRole("button", { name: "Make stricter" });
  for (const b of [cancel, make])
    expect((await b.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  expect(await noHorizontalOverflow(page)).toBe(true);
  // A modal dialog: the page behind is inert, and Tab moves through the
  // dialog's own controls (Close, Cancel, Make stricter).
  expect(await dialog.evaluate((d) => d.matches(":modal"))).toBe(true);
  // (WebKit, like Safari, does not Tab to buttons by default.)
  for (let i = 0; i < (browserName === "webkit" ? 0 : 3); i++) {
    await page.keyboard.press("Tab");
    expect(
      await page.evaluate(() =>
        Boolean(document.activeElement?.closest("dialog[open]")),
      ),
    ).toBe(true);
  }
  await cancel.click();
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "setPeekSettings")).toEqual([]);
  await expect(length).toHaveValue("8");

  // Escape is a cancel too.
  await gap.selectOption("12");
  await expect(dialog).toContainText("Time between peeks becomes 12 h (from 8 h).");
  await page.keyboard.press("Escape");
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "setPeekSettings")).toEqual([]);

  // Looser: sent straight away, no dialog, shown as waiting.
  await length.selectOption("10");
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "setPeekSettings")).toEqual([
    expect.objectContaining({ minutes: 10, intervalHours: 8 }),
  ]);
  await expect(section.locator("[data-peek-pending]")).toContainText(
    /^Changes to 10 min every 8 h /,
  );

  // Mixed: a longer gap with the longer peek still asked for. The stricter
  // part is confirmed and the waiting part named.
  await gap.selectOption("12");
  await expect(dialog.locator("p")).toHaveText([
    "Time between peeks becomes 12 h (from 8 h).",
    "Longer peeks (10 min) wait 4 days.",
    "This applies now. Making it less strict again takes 4 days.",
  ]);
  await dialog.getByRole("button", { name: "Make stricter" }).click();
  await expect(dialog).toHaveCount(0);
  expect((await sent(page, "setPeekSettings"))[1]).toEqual({
    type: "setPeekSettings",
    revision: expect.any(String),
    minutes: 10,
    intervalHours: 12,
  });
  await expect(section.locator("[data-peek-now]")).toContainText(
    "8 min per group every 12 h now",
  );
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

test("at 390px rows, header, chooser and banners fit without scrolling sideways", async ({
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
  const header = page.locator("[data-peek-action]").getByRole("button");
  expect((await header.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  await header.click();
  const dialog = page.getByRole("dialog", { name: "Peeks" });
  await expect(dialog.locator("[data-peek-group]")).toHaveCount(3);
  for (const button of await dialog.locator(".peek-button").all())
    expect((await button.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  expect(await noHorizontalOverflow(page)).toBe(true);
  await dialog.getByRole("button", { name: "Done" }).click();
  await peek.click();
  await page
    .getByRole("button", { name: /^Peek at News & opinion/ })
    .click();
  await expect(page.locator("[data-peek-countdown]")).toHaveText(/^Peeks · /);
  expect(await noHorizontalOverflow(page)).toBe(true);
  const banner = (await page.locator("[data-peek-active]").boundingBox())!;
  expect(banner.x + banner.width).toBeLessThanOrEqual(390);
});

// ---- Bonus peeks ----

/**
 * A host with bonus peeks: Social's regular peek is used (so it offers a
 * bonus peek, 8 minutes for 2), News still has its regular one, Video is idle.
 */
function bonusState(): Snapshot {
  const s = peekState();
  s.capabilities = [...s.capabilities, "bonusPeek"];
  s.peek = {
    minutes: 8,
    intervalHours: 8,
    availableCount: 1,
    nextAvailableAt: later(300),
    effectiveMinutes: 8,
    bonusPenaltyDays: 4,
  };
  for (const g of s.groups) {
    if (g.id === "social") {
      g.peekEligible = { ok: false, reason: "Next peek later" };
      g.peekAvailableAt = later(300);
      g.bonusPeek = { ok: true, minutes: 8, cost: 2 };
    } else
      g.bonusPeek = {
        ok: false,
        reason:
          g.id === "news"
            ? "Your regular peek is available."
            : "Not blocking right now",
        minutes: 8,
        cost: 2,
      };
  }
  return s;
}
const confirmText =
  /^Lasts 8 min\. Costs 2 min: your peeks become 6 min until (Mon|Tue|Wed|Thu|Fri|Sat|Sun) \d{1,2}:\d{2}\s(AM|PM)\.$/;

test("a row offers a bonus peek only when the host says so, and confirms its cost before sending", async ({
  page,
}) => {
  await host(page, bonusState());
  await page.goto("/");
  const bonus = page.getByRole("button", {
    name: "Bonus peek at Social feeds for 8 minutes, costs 2 minutes",
  });
  await expect(bonus).toHaveText("Bonus peek");
  // News has its regular peek; Video none; neither offers a bonus one.
  await expect(page.locator(".bonus-peek-button")).toHaveCount(1);
  await expect(
    page.getByRole("button", { name: "Peek at News & opinion for 8 minutes" }),
  ).toBeVisible();
  await expect(
    page.getByRole("button", {
      name: "Peek at Social feeds for 8 minutes",
      exact: true,
    }),
  ).toHaveCount(0);
  // Not one tap: a confirm step first, and Cancel sends nothing.
  await bonus.click();
  const dialog = page.getByRole("dialog", { name: "Bonus peek" });
  await expect(dialog.locator("[data-bonus-confirm-text]")).toHaveText(
    confirmText,
  );
  await dialog.getByRole("button", { name: "Cancel" }).click();
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "useBonusPeek")).toEqual([]);
  await bonus.click();
  await dialog.getByRole("button", { name: "Take bonus peek" }).click();
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "useBonusPeek")).toEqual([
    { type: "useBonusPeek", revision: "preview-1", groupID: "social" },
  ]);
  expect(await sent(page, "usePeek")).toEqual([]);
  await expect(page.locator("[data-peek-countdown]")).toHaveText(
    "Bonus peek · Social feeds · 8 min left",
  );
  await expect(page.locator(".bonus-peek-button")).toHaveCount(0);
  // The header shows the shorter length and when the minutes come back.
  await expect(page.locator("[data-peek-terms]")).toHaveText(
    "6 min each (8 set) · every 8 h",
  );
  await expect(page.locator("[data-peek-penalties]")).toHaveText(
    /^Bonus cost: 2 min, back (Mon|Tue|Wed|Thu|Fri|Sat|Sun) /,
  );
  await expect(page.locator("[data-peek-penalties]")).toHaveAttribute(
    "title",
    /^Bonus cost: 2 min back (Mon|Tue|Wed|Thu|Fri|Sat|Sun) /,
  );
  // A regular peek now lasts the shorter length.
  await expect(
    page.getByRole("button", { name: "Peek at News & opinion for 6 minutes" }),
  ).toBeVisible();
});

test("the chooser offers a bonus peek for a group whose peek is used, with the same confirm step", async ({
  page,
}) => {
  await host(page, bonusState());
  await page.goto("/");
  await page.locator("[data-peek-action]").getByRole("button").click();
  const dialog = page.getByRole("dialog", { name: "Peeks" });
  const social = dialog.locator('[data-peek-group="social"]');
  await expect(social).toHaveAttribute("data-peek-state", "waiting");
  await expect(
    dialog.locator('[data-peek-group="news"] .bonus-peek-button'),
  ).toHaveCount(0);
  await social
    .getByRole("button", {
      name: "Bonus peek at Social feeds for 8 minutes, costs 2 minutes",
    })
    .click();
  await expect(social.locator("[data-bonus-confirm-text]")).toHaveText(
    confirmText,
  );
  expect(await noHorizontalOverflow(page)).toBe(true);
  await social.getByRole("button", { name: "Back" }).click();
  await expect(social.locator("[data-bonus-confirm]")).toHaveCount(0);
  expect(await sent(page, "useBonusPeek")).toEqual([]);
  await social.getByRole("button", { name: /^Bonus peek at Social feeds/ }).click();
  await social.getByRole("button", { name: "Take bonus peek" }).click();
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "useBonusPeek")).toEqual([
    { type: "useBonusPeek", revision: "preview-1", groupID: "social" },
  ]);
});

test("settings: the effective length, when costs come back, and how long a cost lasts", async ({
  page,
}) => {
  const s = bonusState();
  s.peek = {
    ...s.peek!,
    effectiveMinutes: 6,
    penalties: [{ minutes: 2, expiresAt: later(3 * 1440) }],
  };
  await host(page, s);
  await page.goto("/");
  await page
    .getByRole("button", { name: "Settings", exact: true })
    .first()
    .click();
  const section = page.locator("[data-peek-settings]");
  await expect(section.locator("[data-peek-now]")).toContainText(
    "6 min per group (8 set) every 8 h now",
  );
  await expect(section.locator("[data-peek-penalties]")).toHaveText(
    /^Bonus peek cost: 2 min back (Mon|Tue|Wed|Thu|Fri|Sat|Sun) /,
  );
  const days = section.getByRole("combobox", { name: "Bonus peek cost lasts" });
  await expect(days).toHaveValue("4");
  expect(await days.locator("option").count()).toBe(14);
  expect((await days.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  // Longer applies at once, once confirmed.
  await days.selectOption("6");
  const confirm = page.getByRole("dialog", { name: "Make peeks stricter?" });
  await expect(confirm).toContainText("Bonus peek costs last 6 days (from 4).");
  await confirm.getByRole("button", { name: "Make stricter" }).click();
  expect(await sent(page, "setPeekSettings")).toEqual([
    {
      type: "setPeekSettings",
      revision: "preview-1",
      minutes: 8,
      intervalHours: 8,
      bonusPenaltyDays: 6,
    },
  ]);
  await expect(days).toHaveValue("6");
  await expect(section.locator("[data-peek-pending]")).toHaveCount(0);
  // Shorter waits 4 days and shows with the existing Cancel; no dialog.
  // (Shorter-lasting costs loosen, so nothing is confirmed.)
  await days.selectOption("2");
  const pending = section.locator("[data-peek-pending]");
  await expect(pending).toContainText(
    /^Bonus peek cost changes to 2 days (on|at|tomorrow) /,
  );
  await expect(days).toHaveValue("2");
  await expect(page.getByRole("dialog")).toHaveCount(0);
  // Changing the length leaves the days out (kept as asked). A shorter peek
  // is stricter; the waiting shorter cost is named as still waiting.
  await section.getByRole("combobox", { name: "Peek length" }).selectOption("7");
  await expect(confirm.locator("p")).toHaveText([
    "Peeks become 7 min (from 8).",
    "Shorter-lasting bonus peek costs (2 days) wait 4 days.",
    "This applies now. Making it less strict again takes 4 days.",
  ]);
  await confirm.getByRole("button", { name: "Make stricter" }).click();
  expect((await sent(page, "setPeekSettings"))[2]).toEqual({
    type: "setPeekSettings",
    revision: expect.any(String),
    minutes: 7,
    intervalHours: 8,
  });
  await pending.getByRole("button", { name: "Cancel change" }).click();
  await expect(pending).toHaveCount(0);
  await expect(days).toHaveValue("6");
  expect(await noHorizontalOverflow(page)).toBe(true);
});

test("history lists a bonus peek with its cost", async ({ page }) => {
  const s = bonusState();
  s.bypasses = [
    {
      id: "bp",
      groupID: "social",
      groupName: "Social feeds",
      startedAt: later(-30),
      endsAt: later(-22),
      reason: "bonusPeek",
      bonusCostMinutes: 2,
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
  await expect(row.locator("[data-bypass-reason]")).toHaveText(
    "Bonus peek · cost 2 min",
  );
});

test("no bonus peek without the capability, even if a group carries one", async ({
  page,
}) => {
  const s = bonusState();
  s.capabilities = s.capabilities.filter((c) => c !== "bonusPeek");
  delete s.peek!.effectiveMinutes;
  delete s.peek!.bonusPenaltyDays;
  await host(page, s);
  await page.goto("/");
  await expect(page.locator("[data-peek-action]")).toBeVisible();
  await expect(page.locator(".bonus-peek-button")).toHaveCount(0);
  await page.locator("[data-peek-action]").getByRole("button").click();
  await expect(
    page.getByRole("dialog", { name: "Peeks" }).locator(".bonus-peek-button"),
  ).toHaveCount(0);
});

test("at 390px the bonus button, confirm steps and costs fit without scrolling sideways", async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await host(page, bonusState());
  await page.goto("/");
  const row = page.locator('[data-group-access="social"]');
  const bonus = row.getByRole("button", { name: /^Bonus peek at Social feeds/ });
  await expect(bonus).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
  const rowBox = (await row.boundingBox())!;
  const box = (await bonus.boundingBox())!;
  expect(box.height).toBeGreaterThanOrEqual(44);
  expect(box.x + box.width).toBeLessThanOrEqual(rowBox.x + rowBox.width);
  await bonus.click();
  const confirm = page.getByRole("dialog", { name: "Bonus peek" });
  await expect(confirm.locator("[data-bonus-confirm-text]")).toHaveText(
    confirmText,
  );
  for (const b of await confirm.getByRole("button").all())
    if (await b.isVisible())
      expect((await b.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  expect(await noHorizontalOverflow(page)).toBe(true);
  await confirm.getByRole("button", { name: "Cancel" }).click();
  await page.locator("[data-peek-action]").getByRole("button").click();
  const dialog = page.getByRole("dialog", { name: "Peeks" });
  await dialog.getByRole("button", { name: /^Bonus peek at Social feeds/ }).click();
  await expect(dialog.locator("[data-bonus-confirm-text]")).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
  await dialog.getByRole("button", { name: "Take bonus peek" }).click();
  await expect(dialog).toHaveCount(0);
  await expect(page.locator("[data-peek-penalties]")).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
  const header = (await page.locator("[data-peek-action]").boundingBox())!;
  expect(header.x + header.width).toBeLessThanOrEqual(390);
});
