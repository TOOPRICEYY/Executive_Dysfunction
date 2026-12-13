import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { Snapshot } from "../../src/contract.ts";
import { noHorizontalOverflow, openSection } from "./helpers.ts";

/**
 * A fake host with hall passes; every command is recorded in
 * `window.commands`. It answers the four hall-pass commands the way a host
 * would (the UI decides nothing), and refuses a reason containing "REFUSE".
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
        let error: string | null = null;
        const bump = () => (s.revision = `r${w.commands.length}`);
        if (c.type === "useHallPass") {
          if (c.reason.includes("REFUSE"))
            error = "This device could not start the hall pass.";
          else {
            const endsAt = new Date(
              Date.now() + c.minutes * 60_000,
            ).toISOString();
            s.hallPass.left -= 1;
            s.hallPass.active = {
              groupIDs: c.groupIDs,
              startedAt: new Date().toISOString(),
              endsAt,
              reason: c.reason,
            };
            s.hallPass.unavailableReason =
              "A hall pass is already running on this device.";
            for (const g of s.groups)
              if (c.groupIDs.includes(g.id)) {
                g.hallPassUntil = endsAt;
                g.status = "suspended";
                g.now = {
                  state: "paused",
                  changesAt: endsAt,
                  headline: "Paused",
                };
              }
            bump();
          }
        }
        if (c.type === "endHallPass") {
          for (const g of s.groups)
            if (g.hallPassUntil) {
              delete g.hallPassUntil;
              delete g.suspendedUntil;
              g.status = "blocking";
              g.now = { state: "blocking", headline: "Blocking now" };
            }
          delete s.hallPass.active;
          delete s.hallPass.unavailableReason;
          bump();
        }
        if (c.type === "setHallPassesPerWeek") {
          if (c.value > s.hallPass.perWeek)
            s.hallPass.pendingPerWeek = {
              value: c.value,
              effectiveAt: new Date(Date.now() + 7 * 86_400_000).toISOString(),
            };
          else {
            s.hallPass.perWeek = c.value;
            s.hallPass.left = Math.min(s.hallPass.left, c.value);
            delete s.hallPass.pendingPerWeek;
          }
          bump();
        }
        if (c.type === "cancelHallPassChange") {
          delete s.hallPass.pendingPerWeek;
          bump();
        }
        if (c.type === "saveGroup") {
          const i = s.groups.findIndex((g: any) => g.id === c.group.id);
          s.groups[i] = { ...c.group, status: s.groups[i].status };
          bump();
        }
        const reply = error
          ? { version: 1, id: request.id, ok: false, error }
          : {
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
 * An enforcing iPhone with two hall passes: Social and News blocking and
 * eligible, Video idle with hall passes turned off for it.
 */
function hallPassState(): Snapshot {
  const s = previewSnapshot();
  s.platform = "ios";
  s.capabilities = ["editGroups", "temporaryAccess", "hallPass"];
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
  news.hallPassEligible = { ok: true };
  social.status = "blocking";
  social.now = {
    state: "blocking",
    changesAt: later(60),
    headline: "Blocking now · until soon",
  };
  social.hallPassEligible = { ok: true };
  video.status = "allowed";
  video.now = { state: "idle", headline: "No blocks in the next week" };
  video.hallPassAllowed = false;
  video.hallPassEligible = {
    ok: false,
    reason: "Hall passes are off for this group",
  };
  s.bypasses = [];
  s.retreats = [];
  s.hallPass = {
    perWeek: 2,
    left: 2,
    durations: [30, 60, 120, 240, 480],
    minimumReason: 20,
  };
  return s;
}
/** The state with a hall pass already running on Social for an hour. */
function activeState(): Snapshot {
  const s = hallPassState();
  const endsAt = later(60);
  const social = s.groups.find((g) => g.id === "social")!;
  social.hallPassUntil = endsAt;
  social.status = "suspended";
  social.suspendedUntil = endsAt;
  social.now = { state: "paused", changesAt: endsAt, headline: "Paused" };
  s.hallPass = {
    ...s.hallPass!,
    left: 1,
    nextBackAt: new Date(Date.now() + 7 * 86_400_000).toISOString(),
    unavailableReason: "A hall pass is already running on this device.",
    active: {
      groupIDs: ["social"],
      startedAt: new Date().toISOString(),
      endsAt,
      reason: "Posting the club photos before the meeting",
    },
  };
  s.bypasses = [
    {
      id: "hp-1",
      groupID: "social",
      groupName: "Social feeds",
      startedAt: new Date().toISOString(),
      endsAt,
      reason: "hallPass",
      explanation: "Posting the club photos before the meeting",
    },
  ];
  return s;
}

test("a hall pass is used in one dialog: groups, duration, explanation, summary, then the command", async ({
  page,
}) => {
  await host(page, hallPassState());
  await page.goto("/");
  const action = page.locator("[data-hall-pass-action]");
  await expect(action.getByRole("button")).toHaveText("Hall pass · 2 left");
  await action.getByRole("button", { name: "Hall pass · 2 left" }).click();
  const dialog = page.getByRole("dialog", { name: "Hall pass" });
  await expect(dialog).toBeVisible();
  // Blocking groups first; the one the host refuses is disabled, with why.
  const names = await dialog
    .locator("[data-hall-pass-group] > span")
    .evaluateAll((spans) => spans.map((s) => s.firstChild?.textContent));
  expect(names).toEqual(["Social feeds", "News & opinion", "Video"]);
  const video = dialog.getByRole("checkbox", { name: /^Video/ });
  await expect(video).toBeDisabled();
  await expect(dialog.locator('[data-hall-pass-group="video"]')).toContainText(
    "Hall passes are off for this group",
  );
  const confirm = dialog.getByRole("button", { name: "Use hall pass" });
  await expect(confirm).toBeDisabled();
  await dialog.getByRole("checkbox", { name: /^News & opinion/ }).check();
  await dialog.getByRole("checkbox", { name: /^Social feeds/ }).check();
  await expect(confirm).toBeDisabled();
  for (const label of ["30 min", "1 hour", "2 hours", "4 hours", "8 hours"])
    await expect(dialog.getByRole("radio", { name: label })).toBeVisible();
  await dialog.getByRole("radio", { name: "2 hours" }).check();
  await expect(confirm).toBeDisabled();
  const counter = dialog.locator("[data-hall-pass-counter]");
  await expect(counter).toHaveText("0 / 20 characters minimum");
  const reason = dialog.getByRole("textbox", {
    name: "What are you doing, and why?",
  });
  await reason.fill("  twelve chars  ");
  await expect(counter).toHaveText("12 / 20 characters minimum");
  await expect(counter).not.toHaveClass(/is-ok/);
  await expect(confirm).toBeDisabled();
  await reason.fill("  Messaging the group about Saturday  ");
  await expect(counter).toHaveText("34 characters · long enough");
  await expect(counter).toHaveClass(/is-ok/);
  await expect(dialog.locator("[data-hall-pass-summary]")).toHaveText(
    /^Uses 1 of your 2 hall passes this week\. Social feeds and News & opinion stop blocking on this iPhone until .*\d:\d\d.*\. Your other devices keep blocking\.$/,
  );
  await expect(confirm).toBeEnabled();
  expect(await noHorizontalOverflow(page)).toBe(true);
  await confirm.click();
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "useHallPass")).toEqual([
    {
      type: "useHallPass",
      revision: "preview-1",
      groupIDs: ["social", "news"],
      minutes: 120,
      reason: "Messaging the group about Saturday",
    },
  ]);
  // No passage was asked for, and the running pass is shown at once.
  await expect(page.locator("[data-hall-pass-active]")).toContainText(
    "Hall pass · Social feeds, News & opinion · until",
  );
});

test("a host refusal is shown in the dialog, which stays open", async ({
  page,
}) => {
  await host(page, hallPassState());
  await page.goto("/");
  await page.getByRole("button", { name: "Hall pass · 2 left" }).click();
  const dialog = page.getByRole("dialog", { name: "Hall pass" });
  await dialog.getByRole("checkbox", { name: /^Social feeds/ }).check();
  await dialog.getByRole("radio", { name: "30 min" }).check();
  await dialog
    .getByRole("textbox", { name: "What are you doing, and why?" })
    .fill("REFUSE this one for the test please");
  await dialog.getByRole("button", { name: "Use hall pass" }).click();
  await expect(dialog.getByRole("alert")).toHaveText(
    "This device could not start the hall pass.",
  );
  await expect(dialog).toBeVisible();
});

test("the running pass shows at the top and ends now in one tap", async ({
  page,
}) => {
  await host(page, activeState());
  await page.goto("/");
  const banner = page.locator("[data-hall-pass-active]");
  await expect(banner).toContainText(/Hall pass · Social feeds · until /);
  await expect(banner).toContainText(
    "Posting the club photos before the meeting",
  );
  await expect(banner).toContainText("does not give the pass back");
  // The banner sits above the dashboard's headline.
  const order = await page
    .locator("main")
    .evaluate((m) =>
      [...m.querySelectorAll("[data-hall-pass-active], .now-header")].map(
        (e) => (e.matches(".now-header") ? "header" : "banner"),
      ),
    );
  expect(order).toEqual(["banner", "header"]);
  // The header action is disabled, with the host's reason in plain view.
  const action = page.locator("[data-hall-pass-action]");
  await expect(action.getByRole("button")).toBeDisabled();
  await expect(action.locator("[data-hall-pass-unavailable]")).toHaveText(
    "A hall pass is already running on this device.",
  );
  await expect(action.locator("[data-hall-pass-next]")).toContainText(
    "Next back",
  );
  await banner.getByRole("button", { name: "End now" }).click();
  expect(await sent(page, "endHallPass")).toEqual([
    { type: "endHallPass", revision: "preview-1" },
  ]);
  await expect(banner).toHaveCount(0);
  await expect(action.getByRole("button")).toBeEnabled();
});

test("a hall-passed group reads as such, never as blocking, and offers no access cancel", async ({
  page,
}) => {
  await host(page, activeState());
  await page.goto("/");
  const row = page.getByRole("button", { name: "Edit Social feeds" });
  await expect(row.locator(".row-headline")).toHaveText(/^Hall pass until /);
  await expect(row).not.toHaveClass(/is-blocking/);
  await expect(page.locator('[data-group-access="social"]')).toHaveCount(0);
  await expect(
    page.getByRole("button", { name: "Resume blocking" }),
  ).toHaveCount(0);
  await expect(
    page.getByRole("button", { name: "Cancel request" }),
  ).toHaveCount(0);
  // The other blocking group still offers its own temporary access.
  await expect(
    page.getByRole("button", { name: "Temporary access for News & opinion" }),
  ).toBeVisible();
});

test("the header action is disabled with the host's reason when none are left", async ({
  page,
}) => {
  const s = hallPassState();
  s.hallPass = {
    ...s.hallPass!,
    left: 0,
    nextBackAt: new Date(Date.now() + 3 * 86_400_000).toISOString(),
    unavailableReason: "No hall passes left. The next one comes back Tue.",
  };
  await host(page, s);
  await page.goto("/");
  const action = page.locator("[data-hall-pass-action]");
  await expect(action.getByRole("button")).toHaveText("Hall pass · 0 left");
  await expect(action.getByRole("button")).toBeDisabled();
  await expect(action.locator("[data-hall-pass-unavailable]")).toBeVisible();
  await expect(action.locator("[data-hall-pass-unavailable]")).toHaveText(
    "No hall passes left. The next one comes back Tue.",
  );
  await expect(action.locator("[data-hall-pass-next]")).toHaveText(
    /^Next back /,
  );
});

test("nothing about hall passes shows without the capability", async ({
  page,
}) => {
  const s = activeState();
  s.capabilities = ["editGroups", "temporaryAccess"];
  await host(page, s);
  await page.goto("/");
  await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
  await expect(page.locator("[data-hall-pass-action]")).toHaveCount(0);
  await expect(page.locator("[data-hall-pass-active]")).toHaveCount(0);
});

test("settings: per-week count, a delayed raise that can be cancelled", async ({
  page,
}) => {
  await host(page, hallPassState());
  await page.goto("/");
  await page
    .getByRole("button", { name: "Settings", exact: true })
    .first()
    .click();
  const section = page.locator("[data-hall-pass-settings]");
  await expect(section).toContainText(
    "Each device counts its own. Lowering applies now; raising applies 7 days later.",
  );
  const select = section.getByRole("combobox", {
    name: "Hall passes per week",
  });
  await expect(select).toHaveValue("2");
  const box = await select.boundingBox();
  expect(box!.height).toBeGreaterThanOrEqual(44);
  await select.selectOption("3");
  expect(await sent(page, "setHallPassesPerWeek")).toEqual([
    { type: "setHallPassesPerWeek", revision: "preview-1", value: 3 },
  ]);
  const pending = section.locator("[data-hall-pass-pending]");
  await expect(pending).toContainText(/^Goes up to 3 (on|at|tomorrow) /);
  await expect(section.locator("[data-hall-pass-left]")).toContainText(
    "2 a week now",
  );
  const cancel = pending.getByRole("button", { name: "Cancel change" });
  expect((await cancel.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  await cancel.click();
  expect(await sent(page, "cancelHallPassChange")).toEqual([
    expect.objectContaining({ type: "cancelHallPassChange" }),
  ]);
  await expect(pending).toHaveCount(0);
  await expect(select).toHaveValue("2");
  // Lowering applies at once.
  await select.selectOption("1");
  await expect(section.locator("[data-hall-pass-left]")).toContainText(
    "1 a week now · 1 left on this iPhone",
  );
  expect(await noHorizontalOverflow(page)).toBe(true);
});

test("the group editor's setting saves through the whole group", async ({
  page,
}) => {
  await host(page, hallPassState());
  await page.goto("/");
  await page.getByRole("button", { name: "Edit News & opinion" }).click();
  const editor = page.getByRole("dialog", { name: "Edit blocking group" });
  await openSection(page, "Temporary access");
  const box = editor.getByRole("checkbox", {
    name: /^Hall passes can pause this group/,
  });
  await expect(box).toBeChecked();
  await expect(editor.locator("[data-hall-pass-setting]")).toContainText(
    "Turning this on for a locked group needs the group's unlock.",
  );
  await box.uncheck();
  await editor.getByRole("button", { name: "Save group" }).click();
  await expect(editor).toHaveCount(0);
  const [save] = await sent(page, "saveGroup");
  expect(save.group.id).toBe("news");
  expect(save.group.hallPassAllowed).toBe(false);
  expect(save.group.temporaryPolicy).toBeTruthy();
});

test("history lists a hall pass with its explanation", async ({ page }) => {
  await host(page, activeState());
  await page.goto("/");
  const toggle = page.getByRole("button", { name: /^Bypasses/ });
  if ((await toggle.getAttribute("aria-expanded")) === "false")
    await toggle.click();
  await page.getByRole("button", { name: "Bypass history" }).click();
  const history = page.getByRole("dialog", { name: "Bypass history" });
  const row = history.locator("article").first();
  await expect(row).toContainText("Social feeds");
  await expect(row).toContainText("Hall pass");
  await expect(row.locator("[data-bypass-explanation]")).toHaveText(
    "“Posting the club photos before the meeting”",
  );
});

test("at 390px nothing scrolls sideways and every hall-pass control is tall enough", async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await host(page, activeState());
  await page.goto("/");
  await expect(page.locator("[data-hall-pass-active]")).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
  for (const button of [
    page.locator("[data-hall-pass-active]").getByRole("button"),
    page.locator("[data-hall-pass-action]").getByRole("button"),
  ])
    expect((await button.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  // The dialog, at its widest content.
  await page.getByRole("button", { name: "End now" }).click();
  await page.getByRole("button", { name: "Hall pass · 1 left" }).click();
  const dialog = page.getByRole("dialog", { name: "Hall pass" });
  await dialog.getByRole("checkbox", { name: /^Social feeds/ }).check();
  await dialog.getByRole("checkbox", { name: /^News & opinion/ }).check();
  await dialog.getByRole("radio", { name: "8 hours" }).check();
  await dialog
    .getByRole("textbox", { name: "What are you doing, and why?" })
    .fill("A long explanation that wraps across several lines on a phone");
  await expect(dialog.locator("[data-hall-pass-summary]")).toContainText(
    "Uses your last hall pass",
  );
  expect(await noHorizontalOverflow(page)).toBe(true);
  for (const control of [
    dialog.getByRole("button", { name: "Use hall pass" }),
    dialog.locator("label.check").first(),
    dialog.locator("label.choice").first(),
  ])
    expect((await control.boundingBox())!.height).toBeGreaterThanOrEqual(44);
});
