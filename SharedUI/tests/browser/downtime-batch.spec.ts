import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { Snapshot } from "../../src/contract.ts";
import { noHorizontalOverflow } from "./helpers.ts";

const passage20 =
  "steady river window paper garden quiet morning stone letter bridge candle winter harbor meadow copper lantern steady river window paper";

/**
 * A fake host with peek downtime and batch temporary access. Every command
 * is recorded in `window.commands`; it answers the way a host would, and the
 * UI decides nothing.
 */
async function host(page: Page, state: Snapshot) {
  await page.addInitScript(
    ({ initial, passage }) => {
      const w = window as any;
      w.state = initial;
      w.commands = [];
      let pending: any = null;
      const listeners = new Set<(event: { data: unknown }) => void>();
      const soon = (m: number) => new Date(Date.now() + m * 60_000).toISOString();
      const open = (g: any, until: string) => {
        g.suspendedUntil = until;
        g.status = "suspended";
        g.now = { state: "paused", changesAt: until, headline: "Paused" };
        delete g.batchAddable;
      };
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
          const group = (id: string) => s.groups.find((g: any) => g.id === id);
          let challenge: any;
          if (c.type === "setPeekSettings" && c.downtime !== undefined) {
            // Fewer windows than in force: it waits; otherwise it applies now.
            if (c.downtime.length < s.peek.downtime.length)
              s.peek.pendingDowntime = {
                windows: c.downtime,
                effectiveAt: new Date(Date.now() + 4 * 86_400_000).toISOString(),
              };
            else {
              s.peek.downtime = c.downtime;
              delete s.peek.pendingDowntime;
            }
            bump();
          }
          if (c.type === "cancelPeekChange") {
            delete s.peek.pendingDowntime;
            bump();
          }
          if (c.type === "useBonusPeek") {
            pending = c;
            challenge = {
              id: "bonus-1",
              title: `Bonus peek · ${group(c.groupID).name}`,
              passage,
              expiresAt: soon(10),
              detail: "Peek downtime: type this passage to take the bonus peek.",
            };
          }
          if (c.type === "requestTemporaryAccess") {
            pending = c;
            challenge = {
              id: "access-1",
              title: "Temporary access",
              passage,
              expiresAt: soon(10),
              detail: "Access opens after you finish the passage.",
              ...(c.groupIDs
                ? {
                    batch: {
                      groupIDs: c.groupIDs,
                      minutes: c.minutes,
                      words: 80,
                      waitMinutes: 6,
                      wordsSetBy: "social",
                      waitSetBy: "social",
                    },
                  }
                : {}),
            };
          }
          if (c.type === "submitChallenge" && pending?.type === "useBonusPeek") {
            const endsAt = soon(8);
            const g = group(pending.groupID);
            s.peek.activePeeks = [
              {
                groupID: g.id,
                startedAt: new Date().toISOString(),
                endsAt,
                bonus: true,
              },
            ];
            g.peekUntil = endsAt;
            g.bonusPeek = { ...g.bonusPeek, ok: false, reason: "A peek is running." };
            g.status = "suspended";
            g.now = { state: "paused", changesAt: endsAt, headline: "Paused" };
            pending = null;
            bump();
          }
          if (
            c.type === "submitChallenge" &&
            pending?.type === "requestTemporaryAccess"
          ) {
            const until = soon(pending.minutes);
            for (const id of pending.groupIDs ?? [pending.groupID])
              open(group(id), until);
            s.accessBatches = [
              { anchorGroupID: "social", untilAt: until, groupIDs: [] },
            ];
            const video = group("video");
            if (!video.suspendedUntil)
              video.batchAddable = {
                ok: true,
                anchorGroupID: "social",
                untilAt: until,
              };
            pending = null;
            bump();
          }
          if (c.type === "addToTemporaryAccess") {
            const batch = s.accessBatches.find(
              (b: any) => b.anchorGroupID === c.anchorGroupID,
            );
            for (const id of c.groupIDs) {
              open(group(id), batch.untilAt);
              batch.groupIDs.push(id);
            }
            bump();
          }
          const reply = {
            version: 1,
            id: request.id,
            ok: true,
            result: challenge ? { challenge } : { snapshot: structuredClone(s) },
          };
          queueMicrotask(() => listeners.forEach((fn) => fn({ data: reply })));
        },
      };
    },
    { initial: state, passage: passage20 },
  );
}
const later = (m: number) => new Date(Date.now() + m * 60_000).toISOString();
const sent = (page: Page, type: string) =>
  page.evaluate(
    (t) => (window as any).commands.filter((c: any) => c.type === t),
    type,
  );

/** An enforcing iPhone: News, Social and Video all blocking, each with its own access rule. */
function base(): Snapshot {
  const s = previewSnapshot();
  s.platform = "ios";
  s.capabilities = ["editGroups", "temporaryAccess"];
  s.enforcementEnabled = true;
  s.enforcement = {
    state: "active",
    title: "Screen Time: Approved",
    headline: "Screen Time on",
    detail: "Screen Time is on.",
  };
  delete s.schedule;
  delete s.summary;
  s.bypasses = [];
  s.retreats = [];
  const [news, social, video] = s.groups;
  for (const g of s.groups) {
    delete g.accessOpensAt;
    delete g.lockdownUntil;
    delete g.suspendedUntil;
    g.status = "blocking";
    g.now = {
      state: "blocking",
      changesAt: later(180),
      headline: "Blocking now · until later",
    };
  }
  news.temporaryPolicy = {
    allowed: true,
    words: 40,
    maximumMinutes: 60,
    resetDays: 7,
    durations: [5, 15, 30, 60],
    waitMinutes: 5,
  };
  news.temporaryPassageWords = 40;
  social.temporaryPolicy = {
    allowed: true,
    words: 80,
    maximumMinutes: 120,
    resetDays: 7,
    durations: [5, 15, 30, 60, 120],
    waitMinutes: 6,
  };
  social.temporaryPassageWords = 80;
  video.temporaryPolicy = {
    allowed: true,
    words: 20,
    maximumMinutes: 30,
    resetDays: null,
    durations: [5, 15, 30],
  };
  video.temporaryPassageWords = 20;
  return s;
}
/** Peeks with downtime, none set. */
function downtimeState(): Snapshot {
  const s = base();
  s.capabilities = [...s.capabilities, "peek", "bonusPeek", "peekDowntime"];
  s.peek = {
    minutes: 8,
    intervalHours: 8,
    availableCount: 3,
    effectiveMinutes: 8,
    bonusPenaltyDays: 7,
    downtime: [],
  };
  for (const g of s.groups) g.peekEligible = { ok: true };
  return s;
}
/** In downtime now: no regular peek anywhere, bonus peeks after a passage. */
function inDowntimeState(): Snapshot {
  const s = downtimeState();
  const until = later(9 * 60);
  s.peek = {
    ...s.peek!,
    availableCount: 0,
    downtime: [{ days: [1, 2, 3, 4, 5, 6, 7], start: 0, end: 0 }],
    inDowntimeUntil: until,
  };
  for (const g of s.groups) {
    g.peekEligible = { ok: false, reason: "Peek downtime." };
    g.bonusPeek = { ok: true, minutes: 8, cost: 2, passageWords: 20 };
  }
  return s;
}
function batchState(): Snapshot {
  const s = base();
  s.capabilities = [...s.capabilities, "batchAccess"];
  return s;
}
/** Social open as an anchor: News can be added, Video cannot. */
function anchorState(): Snapshot {
  const s = batchState();
  const until = later(40);
  const [news, social, video] = s.groups;
  social.suspendedUntil = until;
  social.status = "suspended";
  social.now = { state: "paused", changesAt: until, headline: "Paused" };
  s.accessBatches = [{ anchorGroupID: "social", untilAt: until, groupIDs: [] }];
  news.batchAddable = { ok: true, anchorGroupID: "social", untilAt: until };
  video.batchAddable = {
    ok: false,
    reason: "Its own maximum is used up.",
    anchorGroupID: "social",
    untilAt: until,
  };
  return s;
}
const settings = async (page: Page) => {
  await page.goto("/");
  await page
    .getByRole("button", { name: "Settings", exact: true })
    .first()
    .click();
  return page.locator("[data-peek-downtime-editor]");
};
const typePassage = async (page: Page, name: string) => {
  const dialog = page.getByRole("dialog", { name, exact: true });
  await dialog.getByLabel("Type the confirmation passage").fill(passage20);
  await dialog.getByRole("button", { name: "Confirm passage" }).click();
  await expect(dialog).toHaveCount(0);
};

test("settings: a downtime window is added through the stricter confirm, and removing it waits and can be cancelled", async ({
  page,
}) => {
  await host(page, downtimeState());
  const editor = await settings(page);
  await expect(editor).toContainText(
    "During downtime regular peeks are off for every group. A bonus peek still works, at its usual cost, after a 20-word passage. Adding or widening downtime applies now; removing or shrinking it applies 4 days later.",
  );
  await expect(editor.locator("[data-peek-downtime-now]")).toHaveText(
    "In force now: none",
  );
  await expect(editor.locator("[data-downtime-window]")).toHaveCount(0);
  await expect(editor.getByRole("button", { name: "Save downtime" })).toHaveCount(0);
  await editor.getByRole("button", { name: "Add window" }).click();
  const first = editor.locator('[data-downtime-window="0"]');
  // Every night, 10 PM to 7 AM, to start from.
  await expect(first.getByRole("checkbox", { checked: true })).toHaveCount(7);
  await expect(first.getByLabel("Starts")).toHaveValue("22:00");
  await expect(first.getByLabel("Ends")).toHaveValue("07:00");
  await expect(first).toContainText("Ends the next day.");
  // Days are tapped on their chips; weekdays only, from 9 PM.
  await first.locator(".day-toggle", { hasText: "Sat" }).click();
  await first.locator(".day-toggle", { hasText: "Sun" }).click();
  await first.getByLabel("Starts").fill("21:00");
  await editor.getByRole("button", { name: "Save downtime" }).click();
  // Stricter: confirmed in plain words; Cancel sends nothing.
  const confirm = page.getByRole("dialog", { name: "Make peeks stricter?" });
  await expect(confirm.locator("p").first()).toHaveText(
    /^Peek downtime adds Mon–Fri 9:00\sPM–7:00\sAM \(next day\)\.$/,
  );
  await confirm.getByRole("button", { name: "Cancel", exact: true }).click();
  expect(await sent(page, "setPeekSettings")).toEqual([]);
  await editor.getByRole("button", { name: "Save downtime" }).click();
  await confirm.getByRole("button", { name: "Make stricter" }).click();
  await expect(confirm).toHaveCount(0);
  expect(await sent(page, "setPeekSettings")).toEqual([
    {
      type: "setPeekSettings",
      revision: "preview-1",
      minutes: 8,
      intervalHours: 8,
      downtime: [{ days: [2, 3, 4, 5, 6], start: 21 * 60, end: 7 * 60 }],
    },
  ]);
  await expect(editor.locator("[data-peek-downtime-now]")).toHaveText(
    /^In force now: Mon–Fri 9:00\sPM–7:00\sAM \(next day\)$/,
  );
  await expect(editor.getByRole("button", { name: "Save downtime" })).toHaveCount(0);
  // Removing it is looser: no confirm, and the host says it waits.
  await first.getByRole("button", { name: "Remove downtime window 1" }).click();
  await expect(editor.locator("[data-peek-downtime-empty]")).toBeVisible();
  await editor.getByRole("button", { name: "Save downtime" }).click();
  await expect(confirm).toHaveCount(0);
  await expect.poll(async () => (await sent(page, "setPeekSettings")).length).toBe(2);
  expect((await sent(page, "setPeekSettings"))[1].downtime).toEqual([]);
  const pending = page.locator("[data-peek-pending]");
  await expect(pending).toContainText(/Peek downtime changes to none (on|at|tomorrow) /);
  // Still in force until then.
  await expect(editor.locator("[data-peek-downtime-now]")).toContainText("Mon–Fri");
  await pending.getByRole("button", { name: "Cancel change" }).click();
  await expect(pending).toHaveCount(0);
  expect(await sent(page, "cancelPeekChange")).toHaveLength(1);
  // The draft follows the host again: the window in force is back.
  await expect(editor.locator("[data-downtime-window]")).toHaveCount(1);
});

test("settings: a window needs a day, at most 16 windows, and Discard puts the host's windows back", async ({
  page,
}) => {
  await host(page, downtimeState());
  const editor = await settings(page);
  const add = editor.getByRole("button", { name: "Add window" });
  await add.click();
  const first = editor.locator('[data-downtime-window="0"]');
  for (const day of ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"])
    await first.locator(".day-toggle", { hasText: day }).click();
  await expect(first).toContainText("Choose at least one day.");
  await expect(editor.getByRole("button", { name: "Save downtime" })).toBeDisabled();
  await first.getByLabel("Ends").fill("22:00");
  await first.locator(".day-toggle", { hasText: "Mon" }).click();
  await expect(first).toContainText("24 hours.");
  await expect(editor.getByRole("button", { name: "Save downtime" })).toBeEnabled();
  for (let i = 1; i < 16; i++) await add.click();
  await expect(editor.locator("[data-downtime-window]")).toHaveCount(16);
  await expect(add).toBeDisabled();
  await expect(editor.locator("[data-peek-downtime-problem]")).toHaveText(
    "At most 16 windows.",
  );
  await editor.getByRole("button", { name: "Discard" }).click();
  await expect(editor.locator("[data-downtime-window]")).toHaveCount(0);
  expect(await sent(page, "setPeekSettings")).toEqual([]);
});

test("during downtime the dashboard says so, and a bonus peek starts only after its passage", async ({
  page,
}) => {
  await host(page, inDowntimeState());
  await page.goto("/");
  await expect(page.locator("[data-peek-downtime]")).toHaveText(
    /^Peek downtime until (tomorrow )?\d+:\d\d\s[AP]M$/,
  );
  // No regular peek on any row; each offers the bonus one.
  await expect(page.getByRole("button", { name: /^Peek at / })).toHaveCount(0);
  await expect(page.locator(".bonus-peek-button")).toHaveCount(3);
  const bonus = page.getByRole("button", {
    name: "Bonus peek at Social feeds for 8 minutes, costs 2 minutes",
  });
  await bonus.click();
  const dialog = page.getByRole("dialog", { name: "Bonus peek", exact: true });
  await expect(dialog.locator("[data-bonus-passage]")).toHaveText(
    "Peek downtime: you will type a 20-word passage first.",
  );
  await expect(dialog.locator("[data-bonus-confirm-text]")).toContainText("2 min");
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "useBonusPeek")).toEqual([
    { type: "useBonusPeek", revision: "preview-1", groupID: "social" },
  ]);
  // The passage is asked for, and nothing has started.
  const passage = page.getByRole("dialog", {
    name: "Bonus peek · Social feeds",
    exact: true,
  });
  await expect(passage.getByLabel("Type the confirmation passage")).toBeVisible();
  await expect(page.locator("[data-peek-countdown]")).toHaveCount(0);
  await typePassage(page, "Bonus peek · Social feeds");
  expect(await sent(page, "submitChallenge")).toEqual([
    expect.objectContaining({ challengeID: "bonus-1", typed: passage20 }),
  ]);
  await expect(page.locator("[data-peek-countdown]")).toHaveText(
    "Bonus peek · Social feeds · 8 min left",
  );
});

test("the peek chooser explains downtime and offers the bonus peek for an unused group", async ({
  page,
}) => {
  await host(page, inDowntimeState());
  await page.goto("/");
  await page.locator("[data-peek-action]").getByRole("button").click();
  const dialog = page.getByRole("dialog", { name: "Peeks" });
  await expect(dialog.locator("[data-peek-chooser-summary]")).toHaveText(
    /^Peek downtime until /,
  );
  await expect(dialog.locator("[data-peek-downtime-note]")).toContainText(
    "No regular peeks during downtime.",
  );
  await expect(dialog.locator(".bonus-peek-button")).toHaveCount(3);
});

test("the access dialog opens other groups with one passage: the strongest sets it, and the host's batch is shown", async ({
  page,
}) => {
  await host(page, batchState());
  await page.goto("/");
  await page
    .getByRole("button", { name: "Temporary access for Social feeds" })
    .click();
  const dialog = page.getByRole("dialog", { name: "Temporary access · Social feeds" });
  const also = dialog.locator("[data-also-open]");
  await expect(also.locator("legend")).toHaveText("Also open");
  await dialog.getByLabel("For how long?").selectOption("60");
  const news = also.locator('[data-also-open-group="news"]');
  const video = also.locator('[data-also-open-group="video"]');
  await expect(news).toContainText(
    "40-word passage · opens 5 min later · up to 1 h",
  );
  // Video cannot take an hour: disabled, with why.
  await expect(video.getByRole("checkbox")).toBeDisabled();
  await expect(video).toContainText("Cannot take 1 hour right now (up to 30 min).");
  await expect(dialog.locator("[data-combined-challenge]")).toHaveCount(0);
  await news.getByRole("checkbox").check();
  await expect(dialog.locator("[data-combined-challenge]")).toHaveText(
    "Together: 80-word passage · opens 6 min later · 1 h — set by Social feeds",
  );
  // Only durations both offer are left.
  await expect(dialog.getByLabel("For how long?").locator("option")).toHaveText([
    "5 minutes",
    "15 minutes",
    "30 minutes",
    "1 hour",
  ]);
  await dialog
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("check two things then stop");
  await dialog.getByRole("radio", { name: "I planned this" }).check();
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
  expect(await sent(page, "requestTemporaryAccess")).toEqual([
    expect.objectContaining({
      groupID: "social",
      groupIDs: ["social", "news"],
      minutes: 60,
    }),
  ]);
  // The host's own combined challenge heads the passage.
  const passage = page.getByRole("dialog", { name: "Temporary access", exact: true });
  await expect(passage.locator("[data-challenge-batch]")).toHaveText(
    "Opens Social feeds and News & opinion together.80-word passage · opens 6 min later · 1 h — set by Social feeds",
  );
  expect(await noHorizontalOverflow(page)).toBe(true);
  await typePassage(page, "Temporary access");
  // Both are open, and the banner lists them with the anchor first.
  await expect(page.locator("[data-access-open]")).toContainText(
    /Temporary access open · Social feeds until .*, News & opinion until /,
  );
});

test("a single request sends no group list, and the passage has no batch line", async ({
  page,
}) => {
  await host(page, batchState());
  await page.goto("/");
  await page
    .getByRole("button", { name: "Temporary access for Video" })
    .click();
  const dialog = page.getByRole("dialog", { name: "Temporary access · Video" });
  await expect(dialog.locator("[data-also-open]")).toBeVisible();
  await dialog
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("watch the one lecture");
  await dialog.getByRole("radio", { name: "I planned this" }).check();
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
  const request = (await sent(page, "requestTemporaryAccess"))[0];
  expect(request.groupID).toBe("video");
  expect("groupIDs" in request).toBe(false);
  const passage = page.getByRole("dialog", { name: "Temporary access", exact: true });
  await expect(passage.getByLabel("Type the confirmation passage")).toBeVisible();
  await expect(passage.locator("[data-challenge-batch]")).toHaveCount(0);
});

test("open access lists its groups and adds weaker ones: the host's yes as a checkbox, its no with the reason", async ({
  page,
}) => {
  await host(page, anchorState());
  await page.goto("/");
  const banner = page.locator("[data-access-open]");
  await expect(banner).toContainText(/^Temporary access open · Social feeds until /);
  await banner.getByRole("button", { name: /Add groups/ }).click();
  const dialog = page.getByRole("dialog", { name: "Add groups · Social feeds" });
  await expect(dialog.locator("[data-add-groups-rule]")).toContainText(
    "No new passage. Each group you add uses its own allowance",
  );
  await expect(dialog.locator("[data-add-groups-rule]")).toContainText(
    "ending Social feeds early ends them too",
  );
  const news = dialog.locator('[data-add-group="news"]');
  const video = dialog.locator('[data-add-group="video"]');
  await expect(news).toContainText(/until \d+:\d\d/);
  await expect(video.getByRole("checkbox")).toBeDisabled();
  await expect(video).toContainText("Its own maximum is used up.");
  const add = dialog.getByRole("button", { name: "Add group", exact: true });
  await expect(add).toBeDisabled();
  await news.getByRole("checkbox").check();
  await add.click();
  await expect(dialog).toHaveCount(0);
  expect(await sent(page, "addToTemporaryAccess")).toEqual([
    {
      type: "addToTemporaryAccess",
      revision: "preview-1",
      anchorGroupID: "social",
      groupIDs: ["news"],
    },
  ]);
  await expect(banner).toContainText(
    /Social feeds until .*, News & opinion until /,
  );
  await expect(banner).toContainText(
    "News & opinion was added to Social feeds and ends with it.",
  );
});

test("nothing about downtime or batches shows without the capabilities", async ({
  page,
}) => {
  // The host's fields are there, but it does not announce the features.
  const s = anchorState();
  s.capabilities = ["editGroups", "temporaryAccess", "peek", "bonusPeek"];
  const peeks = inDowntimeState();
  s.peek = peeks.peek;
  await host(page, s);
  await page.goto("/");
  await expect(page.locator("[data-access-open]")).toHaveCount(0);
  await page
    .getByRole("button", { name: "Temporary access for News & opinion" })
    .click();
  const dialog = page.getByRole("dialog", { name: /Temporary access/ });
  await expect(dialog.getByLabel("For how long?")).toBeVisible();
  await expect(dialog.locator("[data-also-open]")).toHaveCount(0);
  await dialog.getByRole("button", { name: "Cancel", exact: true }).click();
  await page
    .getByRole("button", { name: "Settings", exact: true })
    .first()
    .click();
  await expect(page.locator("[data-peek-settings]")).toBeVisible();
  await expect(page.locator("[data-peek-downtime-editor]")).toHaveCount(0);
});

test("at 390px the downtime editor and both batch dialogs fit, with controls tall enough to tap", async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const s = anchorState();
  const peeks = downtimeState();
  s.capabilities = [...s.capabilities, "peek", "bonusPeek", "peekDowntime"];
  s.peek = {
    ...peeks.peek!,
    downtime: [
      { days: [2, 3, 4, 5, 6], start: 22 * 60, end: 7 * 60 },
      { days: [1, 7], start: 0, end: 0 },
    ],
    pendingDowntime: {
      windows: [{ days: [2, 3, 4, 5, 6], start: 22 * 60, end: 7 * 60 }],
      effectiveAt: later(4 * 1440),
    },
  };
  for (const g of s.groups) g.peekEligible = { ok: true };
  await host(page, s);
  await page.goto("/");
  // The banner and its button.
  const banner = page.locator("[data-access-open]");
  await expect(banner).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
  const addGroups = banner.getByRole("button", { name: /Add groups/ });
  expect((await addGroups.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  await addGroups.click();
  const add = page.getByRole("dialog", { name: "Add groups · Social feeds" });
  await expect(add.locator("[data-add-group]")).toHaveCount(2);
  for (const row of await add.locator("[data-add-group]").all())
    expect((await row.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  expect(await noHorizontalOverflow(page)).toBe(true);
  await add.getByRole("button", { name: "Cancel", exact: true }).click();
  // The access dialog with its checklist and combined line.
  await page
    .getByRole("button", { name: "Temporary access for News & opinion" })
    .click();
  const access = page.getByRole("dialog", { name: "Temporary access · News & opinion" });
  const video = access.locator('[data-also-open-group="video"]');
  await video.getByRole("checkbox").check();
  await expect(access.locator("[data-combined-challenge]")).toBeVisible();
  expect((await video.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  expect(await noHorizontalOverflow(page)).toBe(true);
  await access.getByRole("button", { name: "Cancel", exact: true }).click();
  // The downtime editor: two windows, a pending change, and a draft.
  await page
    .getByRole("button", { name: "Settings", exact: true })
    .first()
    .click();
  const editor = page.locator("[data-peek-downtime-editor]");
  await editor.scrollIntoViewIfNeeded();
  await expect(editor.locator("[data-downtime-window]")).toHaveCount(1);
  await editor.getByRole("button", { name: "Add window" }).click();
  await expect(editor.locator("[data-downtime-window]")).toHaveCount(2);
  expect(await noHorizontalOverflow(page)).toBe(true);
  const width = (await editor.boundingBox())!.width;
  expect(width).toBeLessThanOrEqual(390);
  const targets = [
    ...(await editor.locator(".day-toggle").all()),
    ...(await editor.getByRole("button").all()),
    ...(await editor.locator('input[type="time"]').all()),
  ];
  expect(targets.length).toBeGreaterThanOrEqual(14 + 5 + 4);
  for (const target of targets)
    expect((await target.boundingBox())!.height).toBeGreaterThanOrEqual(44);
  await expect(page.locator("[data-peek-pending]")).toContainText(
    "Peek downtime changes to",
  );
  expect(await noHorizontalOverflow(page)).toBe(true);
});
