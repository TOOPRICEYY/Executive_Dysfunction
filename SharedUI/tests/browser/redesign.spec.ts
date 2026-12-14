import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { Group, Snapshot } from "../../src/contract.ts";
import {
  isCompact,
  noHorizontalOverflow,
  openAllSections,
  openSection,
} from "./helpers.ts";

/** A fake host; every command is recorded in `window.commands`. */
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
        let result: any = { snapshot: structuredClone(w.state) };
        if (c.type === "cancelTemporaryAccess") {
          const g = w.state.groups.find((v: any) => v.id === c.groupID);
          delete g.suspendedUntil;
          delete g.accessOpensAt;
          g.status = "blocking";
          g.now = { state: "blocking", headline: "Blocking now" };
          result = { snapshot: structuredClone(w.state) };
        }
        if (c.type === "diagnostics")
          result = { diagnostics: { text: "== HOST ==", findings: [] } };
        if (c.type === "requestTemporaryAccess")
          result = {
            challenge: {
              id: "c1",
              title: "Temporary access",
              passage: "stay with the plan",
              detail: "Type it.",
              expiresAt: new Date(Date.now() + 600_000).toISOString(),
            },
          };
        const reply = { version: 1, id: request.id, ok: true, result };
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

/** An enforcing iPhone: one group blocking, one with open access, one idle. */
function phoneState(): Snapshot {
  const s = previewSnapshot();
  s.platform = "ios";
  s.capabilities = [
    "editGroups",
    "temporaryAccess",
    "retreats",
    "retreatForm",
    "lockdown",
    "lockdownForm",
    "presets",
    "enforcementControl",
    "diagnostics",
    "diagnosticsReport",
  ];
  s.enforcementEnabled = true;
  s.enforcement = {
    state: "active",
    title: "Screen Time: Approved",
    headline: "Screen Time on",
    detail: "Screen Time is on.",
  };
  delete s.schedule;
  const [news, social, video] = s.groups;
  for (const g of s.groups) {
    delete g.accessOpensAt;
    delete g.lockdownUntil;
  }
  // The idle group is listed first by the host; the dashboard puts it last.
  s.groups = [video, social, news];
  video.status = "allowed";
  video.now = { state: "idle", headline: "No blocks in the next week" };
  news.status = "blocking";
  news.now = {
    state: "blocking",
    changesAt: later(120),
    headline: "Blocking now · until later",
  };
  social.status = "suspended";
  social.suspendedUntil = later(18);
  social.now = {
    state: "paused",
    changesAt: later(18),
    headline: "Paused · blocks again soon",
  };
  s.summary = { headline: "1 group blocking now", next: null };
  return s;
}

test("the phone dashboard reads: now, then the groups with their action, then the rest collapsed", async ({
  page,
}) => {
  test.skip(!isCompact(page), "The phone layout");
  await host(page, phoneState());
  await page.goto("/");
  const main = page.locator("main");
  await expect(main.getByRole("heading", { level: 1 })).toHaveText(
    "1 group blocking now",
  );
  // Device enforcement is fine: no banner restating it at the top.
  await expect(page.locator(".status-banner")).toHaveCount(0);
  const order = await main.evaluate((m) =>
    [
      ...m.querySelectorAll(
        ".now-header, .status-banner, [aria-label='Blocking Groups'], .schedule-panel, .bypass-panel, .device-panel",
      ),
    ].map((e) => e.className.split(" ").find((c) => c) ?? ""),
  );
  expect(order).toEqual([
    "now-header",
    "object-panel",
    "panel",
    "panel",
    "panel",
  ]);
  // Blocking first, open access next, the idle group last.
  const rows = await main
    .getByRole("region", { name: "Blocking Groups" })
    .locator(".object-row strong")
    .allTextContents();
  expect(rows).toEqual(["News & opinion", "Social feeds", "Video"]);
  // Secondary sections start collapsed on a phone.
  for (const name of ["Schedule", "Screen Time"])
    await expect(page.getByRole("button", { name, exact: true })).toHaveAttribute(
      "aria-expanded",
      "false",
    );
  await expect(page.getByRole("button", { name: /^Bypasses/ })).toHaveAttribute(
    "aria-expanded",
    "false",
  );
  // The device's controls are one tap away, and say its sync state.
  await page.getByRole("button", { name: "Screen Time", exact: true }).click();
  await expect(page.locator(".device-panel")).toContainText("iCloud ·");
  // Holdfast never switches Screen Time off itself: no button that only
  // answers with a note, but where iOS keeps that switch.
  await expect(page.getByRole("button", { name: /Screen Time off/ })).toHaveCount(
    0,
  );
  await expect(page.locator("[data-screen-time-off]")).toContainText(
    "Settings › Screen Time",
  );
  expect(await noHorizontalOverflow(page)).toBe(true);
});

test("device enforcement moves to the top only when there is something to do", async ({
  page,
}) => {
  const state = phoneState();
  state.enforcementEnabled = false;
  state.enforcement = {
    state: "disabled",
    title: "Screen Time: Not approved",
    headline: "Screen Time off",
    detail: "Allow access to start blocking.",
  };
  await host(page, state);
  await page.goto("/");
  const banner = page.locator(".status-banner");
  await expect(banner).toBeVisible();
  await expect(
    banner.getByRole("button", { name: "Allow Screen Time access" }),
  ).toBeVisible();
  await expect(page.locator(".device-panel")).toHaveCount(0);
  await banner.getByRole("button", { name: "Screen Time", exact: true }).click();
  await expect(banner.getByRole("button", { name: "Diagnostics" })).toBeVisible();
});

test("open temporary access resumes blocking in one tap, and the passage follows a request", async ({
  page,
}) => {
  await host(page, phoneState());
  await page.goto("/");
  const open = page.locator('[data-group-access="social"] .row-access');
  await expect(open).toContainText("Temporary access is open");
  await open.getByRole("button", { name: "Resume blocking" }).click();
  expect(await sent(page, "cancelTemporaryAccess")).toEqual([
    expect.objectContaining({ groupID: "social" }),
  ]);
  // Blocking again: the row now offers the request, and nothing else.
  await page
    .getByRole("button", { name: "Temporary access for Social feeds" })
    .click();
  const dialog = page.getByRole("dialog", { name: /Temporary access/ });
  await dialog
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("check the class group chat");
  await dialog.getByRole("radio", { name: "I planned this" }).check();
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
  // The passage the person configured follows; nothing is skipped.
  const passage = page.getByRole("dialog", { name: "Temporary access" });
  await expect(passage.getByLabel("Type the confirmation passage")).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
});

test("a group without temporary access says so on its row, with no button", async ({
  page,
}) => {
  const state = phoneState();
  state.groups[2].temporaryPolicy.allowed = false;
  await host(page, state);
  await page.goto("/");
  const line = page.locator('[data-group-access="news"] .row-access');
  await expect(line).toHaveText("Temporary access is off for this group");
  await expect(line.getByRole("button")).toHaveCount(0);
  // An idle group has no access line at all.
  await expect(page.locator('[data-group-access="video"]')).toHaveCount(0);
});

/** A Mac host with every editor capability, and a group that uses all of it. */
function richState(): Snapshot {
  const s = previewSnapshot();
  s.platform = "macos";
  s.capabilities = [
    "editGroups",
    "temporaryAccess",
    "groupDetails",
    "otherTargets",
    "cancelUnlock",
    "pickApplications",
    "classifyWebsites",
  ];
  s.enforcementEnabled = true;
  s.enforcement = {
    state: "active",
    title: "Web filter on",
    headline: "Web filter on",
    detail: "Fake host.",
  };
  const g = s.groups[0];
  Object.assign<Group, Partial<Group>>(g, {
    canEdit: true,
    unlock: { phase: "unlocked", at: later(600) },
    enabled: true,
    mode: "allowOnly",
    domains: ["news.ycombinator.com", "reddit.com"],
    applications: ["com.example.reader"],
    categories: ["news", "social"],
    budget: { dailyMinutes: 45, weeklyMinutes: null },
    otherTargets: {
      windowsPaths: ["C:\\Apps\\reader.exe"],
      windowsPublishers: ["Example Corp"],
    },
    schedule: {
      mode: "block",
      slots: [
        { id: "a", weekdays: [2, 3, 4, 5, 6], startMinutes: 545, endMinutes: 1020 },
        { id: "b", weekdays: [7, 1], startMinutes: 1290, endMinutes: 420 },
      ],
    },
    changePolicy: {
      kind: "checkpoints",
      words: 60,
      delayDays: 3,
      editWindowHours: 6,
      confirmationWindowHours: 12,
    },
    temporaryPolicy: {
      allowed: true,
      words: 50,
      maximumMinutes: 90,
      resetDays: 14,
      waitMinutes: 5,
    },
  });
  return s;
}

test("the restructured editor saves a full round trip with every section intact", async ({
  page,
}) => {
  const state = richState();
  const before = state.groups[0];
  await host(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  const editor = page.getByRole("dialog", { name: "Edit blocking group" });
  for (const title of ["What it blocks", "When", "Lock", "Temporary access"])
    await expect(editor.getByRole("region", { name: title, exact: true })).toBeVisible();
  await openAllSections(page);
  // The lock is shown once: its state, what unlocking takes, its action.
  await expect(editor.locator("[data-lock-card]")).toHaveCount(1);
  await expect(editor.locator("[data-lock-card]")).toContainText("Unlocked until");
  await expect(
    editor.getByRole("button", { name: "Re-lock now" }),
  ).toBeVisible();
  // Every field reads what the host sent.
  await expect(editor.getByRole("combobox", { name: /^Blocks/ })).toHaveValue(
    "allowOnly",
  );
  await expect(editor.getByLabel("Website domains")).toHaveValue(
    "news.ycombinator.com\nreddit.com",
  );
  await expect(editor.getByText("com.example.reader")).toBeVisible();
  await expect(editor.getByRole("checkbox", { name: "News", exact: true })).toBeChecked();
  // A Mac does not enforce usage limits: none is offered, and the saved
  // daily limit is kept unchanged (checked on save below).
  await expect(editor.getByText("Daily limit", { exact: true })).toHaveCount(0);
  await expect(editor.getByText(/Weekly limit/)).toHaveCount(0);
  await expect(editor.getByLabel("What unlocking takes")).toHaveValue(
    "checkpoints",
  );
  await expect(editor.getByLabel("Unlock wait (days)")).toHaveValue("3");
  await expect(editor.getByLabel("Unlock passage (words)")).toHaveValue("60");
  await expect(editor.getByLabel("Stays unlocked for (hours)")).toHaveValue("6");
  await expect(editor.getByLabel("Checkpoint window (hours)")).toHaveValue("12");
  await expect(
    editor.getByLabel("Maximum temporary access (minutes)"),
  ).toHaveValue("90");
  await expect(
    editor.getByLabel("Wait before access opens (minutes)"),
  ).toHaveValue("5");
  await expect(editor.getByLabel("Access passage (words)")).toHaveValue("50");
  await expect(
    editor.getByLabel("Back to the base length after (days)"),
  ).toHaveValue("14");
  if (!isCompact(page)) await editor.getByText(/^Exact times/).click();
  await expect(
    editor.getByRole("button", { name: /^Edit Weekdays 9:05/ }),
  ).toBeVisible();
  await expect(
    editor.getByRole("button", { name: /^Edit Weekends .* next day$/ }),
  ).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
  await editor.getByRole("button", { name: "Save group" }).click();
  await expect(editor).toHaveCount(0);
  const [save] = await sent(page, "saveGroup");
  const g = save.group as Group;
  // Nothing was dropped or changed by opening and saving.
  expect(g).toMatchObject({
    id: before.id,
    name: before.name,
    enabled: true,
    mode: "allowOnly",
    domains: before.domains,
    applications: before.applications,
    categories: before.categories,
    budget: { dailyMinutes: 45, weeklyMinutes: null },
    otherTargets: before.otherTargets,
    changePolicy: before.changePolicy,
    temporaryPolicy: before.temporaryPolicy,
  });
  expect(g.schedule).toEqual(before.schedule);
});

test("on a phone the schedule is a list of ranges: add, edit, overnight, remove", async ({
  page,
}) => {
  test.skip(!isCompact(page), "The phone layout");
  const state = richState();
  state.groups[0].schedule.slots = [];
  await host(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  await openSection(page, "When");
  const editor = page.getByRole("dialog");
  // No painted grid on a phone.
  await expect(editor.getByRole("grid")).toHaveCount(0);
  await expect(editor.locator("[data-ranges-empty]")).toContainText(
    "No blocked times",
  );
  // Add: weekdays 9 to 5 to start from, applied with Done.
  await editor.getByRole("button", { name: "Add time range" }).click();
  const form = editor.locator("[data-range-form]");
  // While it is open, Save says what to finish first.
  await expect(editor.locator("[data-editor-problem]")).toContainText(
    "Finish the time range",
  );
  await expect(editor.getByRole("button", { name: "Save group" })).toBeDisabled();
  await form.getByLabel("Starts").fill("08:30");
  await form.getByRole("button", { name: "Done" }).click();
  await expect(
    editor.getByRole("button", { name: /^Edit Weekdays 8:30 AM – 5:00 PM$/ }),
  ).toBeVisible();
  // Add an overnight range for the weekend.
  await editor.getByRole("button", { name: "Add time range" }).click();
  for (const d of ["Mon", "Tue", "Wed", "Thu", "Fri"])
    await form.getByRole("checkbox", { name: d, exact: true }).uncheck();
  for (const d of ["Sat", "Sun"])
    await form.getByRole("checkbox", { name: d, exact: true }).check();
  await form.getByLabel("Starts").fill("22:00");
  await form.getByLabel("Ends").fill("06:00");
  await expect(form).toContainText("Ends the next day.");
  await form.getByRole("button", { name: "Done" }).click();
  const weekend = editor.getByRole("button", {
    name: "Edit Weekends 10:00 PM – 6:00 AM next day",
  });
  await expect(weekend).toBeVisible();
  // Edit the weekday range's days; Cancel leaves it as it was.
  await editor.getByRole("button", { name: /^Edit Weekdays/ }).click();
  await form.getByRole("checkbox", { name: "Fri", exact: true }).uncheck();
  await form.getByRole("button", { name: "Cancel editing this range" }).click();
  await editor.getByRole("button", { name: /^Edit Weekdays/ }).click();
  await form.getByRole("checkbox", { name: "Fri", exact: true }).uncheck();
  await form.getByRole("button", { name: "Done" }).click();
  await expect(
    editor.getByRole("button", { name: /^Edit Mon–Thu 8:30 AM/ }),
  ).toBeVisible();
  // A range without days cannot be applied.
  await weekend.click();
  await form.getByRole("checkbox", { name: "Sat", exact: true }).uncheck();
  await form.getByRole("checkbox", { name: "Sun", exact: true }).uncheck();
  await expect(form.getByRole("button", { name: "Done" })).toBeDisabled();
  await expect(form).toContainText("Choose at least one day.");
  await form.getByRole("button", { name: "Cancel editing this range" }).click();
  // Remove.
  await editor
    .getByRole("button", { name: /^Remove Mon–Thu/ })
    .click();
  expect(await noHorizontalOverflow(page)).toBe(true);
  await editor.getByRole("button", { name: "Save group" }).click();
  const [save] = await sent(page, "saveGroup");
  expect(save.group.schedule.slots).toEqual([
    expect.objectContaining({
      weekdays: [7, 1],
      startMinutes: 1320,
      endMinutes: 360,
    }),
  ]);
});

test("allowed-time wording follows the schedule's meaning", async ({ page }) => {
  test.skip(!isCompact(page), "The phone layout");
  const state = richState();
  state.groups[0].schedule = {
    mode: "allow",
    slots: [{ id: "x", weekdays: [1, 7], startMinutes: 600, endMinutes: 720 }],
  };
  await host(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  await openSection(page, "When");
  const editor = page.getByRole("dialog");
  await expect(
    editor.getByRole("button", { name: "Allowed times" }),
  ).toHaveAttribute("aria-pressed", "true");
  await expect(editor.locator(".ranges-intro")).toContainText(
    "Allowed during these times. Outside them, this group blocks.",
  );
  await expect(editor.getByRole("list", { name: "Times allowed" })).toBeVisible();
});

test("a wide screen keeps the painted grid, with the range list under Exact times", async ({
  page,
}) => {
  test.skip(isCompact(page), "The wide layout");
  await host(page, richState());
  await page.goto("/");
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  const editor = page.getByRole("dialog");
  await expect(editor.getByRole("grid", { name: /Weekly schedule/ })).toBeVisible();
  // Sections are all open on a wide screen; nothing to expand.
  await expect(editor.locator(".section-toggle")).toHaveCount(0);
  await editor.getByText(/^Exact times/).click();
  await expect(
    editor.getByRole("button", { name: /^Edit Weekdays 9:05 AM/ }),
  ).toBeVisible();
});

test("at 390px no dialog scrolls sideways", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const state = richState();
  state.capabilities.push(
    "lockdown",
    "lockdownForm",
    "retreats",
    "retreatForm",
    "diagnostics",
    "diagnosticsReport",
  );
  state.groups[0].status = "blocking";
  state.groups[0].now = { state: "blocking", headline: "Blocking now" };
  delete state.groups[0].unlock;
  state.groups[0].canEdit = false;
  await host(page, state);
  await page.goto("/");
  const check = async (label: string) =>
    expect(await noHorizontalOverflow(page), label).toBe(true);
  const close = () =>
    page.getByRole("button", { name: "Close dialog" }).last().click();

  // The group editor, every section open, a range being edited.
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  await openAllSections(page);
  await page.getByRole("button", { name: "Add time range" }).click();
  await check("group editor");
  await page.getByRole("button", { name: "Cancel editing this range" }).click();
  await close();
  // Temporary access, then its passage.
  await page
    .getByRole("button", { name: "Temporary access for News & opinion" })
    .click();
  await check("access dialog");
  await page
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("one thing and then stop");
  await page.getByRole("radio", { name: "I planned this" }).check();
  await page.getByRole("button", { name: "Continue to passage" }).click();
  await expect(page.getByLabel("Type the confirmation passage")).toBeVisible();
  await check("passage dialog");
  await close();
  // Lockdown.
  await page.getByRole("button", { name: "Lockdown", exact: true }).first().click();
  await check("lockdown dialog");
  await close();
  // Bypass history.
  await page.getByRole("button", { name: /^Bypasses/ }).click();
  await page.getByRole("button", { name: "Bypass history" }).click();
  await check("bypass history");
  await close();
  // Diagnostics.
  await page.getByRole("button", { name: "Filter controls" }).click();
  await page.getByRole("button", { name: "Diagnostics" }).click();
  await expect(page.getByText("== HOST ==")).toBeVisible();
  await check("diagnostics");
  await close();
  // A new retreat.
  await page.getByRole("button", { name: "Retreats" }).first().click();
  await page.getByRole("button", { name: "New retreat" }).click();
  await check("retreat dialog");
});

test("a row's temporary-access button has room on every side", async ({
  page,
}) => {
  await page.emulateMedia({ colorScheme: "dark" });
  await host(page, phoneState());
  await page.goto("/");
  for (const name of ["Temporary access for News & opinion", "Resume blocking"]) {
    const button = page.getByRole("button", { name }).first();
    await expect(button).toBeVisible();
    const line = button.locator("xpath=ancestor::div[contains(@class,'row-access')][1]");
    const panel = button.locator("xpath=ancestor::section[1]");
    const b = (await button.boundingBox())!;
    const l = (await line.boundingBox())!;
    const p = (await panel.boundingBox())!;
    // Clear of the row above, the line's bottom edge and the panel's side.
    expect(b.y - l.y).toBeGreaterThanOrEqual(4);
    expect(l.y + l.height - (b.y + b.height)).toBeGreaterThanOrEqual(10);
    expect(p.x + p.width - (b.x + b.width)).toBeGreaterThanOrEqual(10);
  }
});

test("a daily limit is offered only where the host enforces it; a weekly one never is", async ({
  page,
}) => {
  const state = richState();
  state.capabilities.push("dailyLimit");
  state.groups[0].budget = { dailyMinutes: 45, weeklyMinutes: 600 };
  await host(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  const editor = page.getByRole("dialog", { name: "Edit blocking group" });
  await openAllSections(page);
  await expect(editor.getByLabel("Daily limit (minutes)")).toHaveValue("45");
  await expect(editor.getByText(/Weekly limit/)).toHaveCount(0);
  await editor.getByLabel("Daily limit (minutes)").fill("30");
  await editor.getByRole("button", { name: "Save group" }).click();
  await expect(editor).toHaveCount(0);
  const [save] = await sent(page, "saveGroup");
  // The weekly value no host enforces yet survives the round trip unseen.
  expect((save.group as Group).budget).toEqual({
    dailyMinutes: 30,
    weeklyMinutes: 600,
  });
});
