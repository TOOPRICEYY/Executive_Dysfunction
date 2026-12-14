import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { AlsoBlockedBy, Snapshot } from "../../src/contract.ts";
import { noHorizontalOverflow } from "./helpers.ts";

/** A fake host; every command is recorded in `window.commands`. */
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
        const c = request.command;
        host.commands.push(c);
        let result: any = { snapshot: structuredClone(host.state) };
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
        if (c.type === "submitChallenge") {
          const g = host.state.groups.find((v: any) => v.id === host.target);
          const at = new Date(Date.now() + 30 * 60_000).toISOString();
          if (host.grantPending) g.accessOpensAt = at;
          else {
            g.suspendedUntil = at;
            g.status = "suspended";
            g.now = { state: "paused", changesAt: at, headline: "Paused" };
          }
          result = { snapshot: structuredClone(host.state) };
        }
        const reply = { version: 1, id: request.id, ok: true, result };
        queueMicrotask(() => listeners.forEach((fn) => fn({ data: reply })));
      },
    };
  }, state);
}
const later = (minutes: number) =>
  new Date(Date.now() + minutes * 60_000).toISOString();

const work: AlsoBlockedBy = {
  groupID: "work-focus",
  groupName: "Work focus",
  items: 3,
  websites: 1,
  apps: 2,
  categories: 0,
  examples: ["gmail.com"],
};

/** An enforcing iPhone: group 0 blocking now; group 1 ("Work focus") too. */
function phone(): Snapshot {
  const s = previewSnapshot();
  s.platform = "ios";
  s.capabilities = ["editGroups", "temporaryAccess", "accessRequests"];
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
    delete g.alsoBlockedBy;
    g.temporaryPolicy = {
      ...g.temporaryPolicy,
      allowed: true,
      waitMinutes: 0,
      durations: [10, 30],
    };
  }
  for (const g of s.groups.slice(0, 2)) {
    g.status = "blocking";
    g.now = {
      state: "blocking",
      changesAt: later(120),
      headline: "Blocking now · until later",
    };
  }
  s.groups[1].id = "work-focus";
  s.groups[1].name = "Work focus";
  s.summary = { headline: "2 groups blocking now", next: null };
  return s;
}

async function requestAccess(page: Page, name: string) {
  await page
    .getByRole("button", { name: `Temporary access for ${name}` })
    .click();
  return page.getByRole("dialog", { name: /Temporary access/ });
}

test("the access dialog names the other group before the passage", async ({
  page,
}) => {
  const state = phone();
  state.groups[0].alsoBlockedBy = [work];
  const name = state.groups[0].name;
  await fakeHost(page, state);
  await page.goto("/");
  const dialog = await requestAccess(page, name);
  const warning = dialog.locator("[data-access-overlap]");
  await expect(warning).toContainText(
    "Still blocked by Work focus: gmail.com and 2 apps.",
  );
  await expect(warning).toContainText("This access opens only this group.");
  // Said before the passage: nothing has been requested yet.
  expect(
    await page.evaluate(() =>
      (window as any).commands.filter(
        (c: any) => c.type === "requestTemporaryAccess",
      ),
    ),
  ).toHaveLength(0);
  // It never blocks the request itself.
  await dialog
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("read one email then stop");
  await dialog.getByRole("radio", { name: "I planned this" }).check();
  await expect(
    dialog.getByRole("button", { name: "Continue to passage" }),
  ).toBeEnabled();
});

test("nothing is said about other groups when nothing overlaps", async ({
  page,
}) => {
  const state = phone();
  state.groups[0].suspendedUntil = later(20);
  state.groups[0].status = "suspended";
  state.groups[0].now = {
    state: "paused",
    changesAt: later(20),
    headline: "Paused",
  };
  await fakeHost(page, state);
  await page.goto("/");
  const row = page.locator(`[data-group-access="${state.groups[0].id}"]`);
  await expect(row).toContainText("Temporary access is open");
  await expect(row).not.toContainText("still blocked");
  const dialog = await requestAccess(page, "Work focus");
  await expect(dialog).toBeVisible();
  await expect(dialog.locator("[data-access-overlap]")).toHaveCount(0);
});

test("an open or pending access row says what another group still blocks", async ({
  page,
}) => {
  const state = phone();
  const open = state.groups[0];
  open.alsoBlockedBy = [work];
  open.suspendedUntil = later(20);
  open.status = "suspended";
  open.now = { state: "paused", changesAt: later(20), headline: "Paused" };
  const pending = state.groups[2];
  pending.status = "blocking";
  pending.now = {
    state: "waiting",
    changesAt: later(10),
    headline: "Access opens soon · blocking until then",
  };
  pending.accessOpensAt = later(10);
  pending.alsoBlockedBy = [
    { ...work, items: 2, websites: 0, apps: 1, categories: 1, examples: [] },
  ];
  await fakeHost(page, state);
  await page.goto("/");
  await expect(page.locator(`[data-group-access="${open.id}"]`)).toContainText(
    "Open · gmail.com and 2 more still blocked by Work focus",
  );
  await expect(
    page.locator(`[data-group-access="${pending.id}"]`),
  ).toContainText(
    /Access requested · opens .+ · 1 app and 1 category still blocked by Work focus/,
  );
  await page.setViewportSize({ width: 390, height: 844 });
  expect(await noHorizontalOverflow(page)).toBe(true);
});

test("at 390px the dialog warning fits without sideways scrolling", async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const state = phone();
  state.groups[0].alsoBlockedBy = [
    {
      ...work,
      groupName: "A very long blocking group name for the evening",
      items: 12,
      websites: 5,
      apps: 6,
      categories: 1,
      examples: [
        "averyveryveryverylongsubdomain.mail.google.com",
        "gmail.com",
        "inbox.example.org",
      ],
    },
    { ...work, groupID: "b", groupName: "Social" },
    { ...work, groupID: "c", groupName: "News" },
    { ...work, groupID: "d", groupName: "Games" },
  ];
  await fakeHost(page, state);
  await page.goto("/");
  const dialog = await requestAccess(page, state.groups[0].name);
  const warning = dialog.locator("[data-access-overlap]");
  await expect(warning).toContainText("Also held by 1 other group.");
  expect(await noHorizontalOverflow(page)).toBe(true);
  for (const button of await dialog.getByRole("button").all()) {
    const box = await button.boundingBox();
    if (box) expect(box.height).toBeGreaterThanOrEqual(40);
  }
});

test("a block-screen request names the overlap of the chosen group", async ({
  page,
}) => {
  const state = phone();
  state.groups[0].alsoBlockedBy = [work];
  state.accessRequest = {
    id: "req-1",
    groupIDs: [state.groups[0].id, "work-focus"],
  };
  await fakeHost(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: "Answer…" }).click();
  const dialog = page.getByRole("dialog", { name: /Temporary access/ });
  await expect(dialog.locator("[data-access-overlap]")).toContainText(
    "Still blocked by Work focus",
  );
  await dialog.getByLabel("Which group?").selectOption("work-focus");
  await expect(dialog.locator("[data-access-overlap]")).toHaveCount(0);
});

async function grant(page: Page, state: Snapshot, pending = false) {
  await fakeHost(page, state);
  await page.addInitScript(
    ({ id, pending }) => {
      (window as any).target = id;
      (window as any).grantPending = pending;
    },
    { id: state.groups[0].id, pending },
  );
  await page.goto("/");
  const dialog = await requestAccess(page, state.groups[0].name);
  await dialog
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("read one email then stop");
  await dialog.getByRole("radio", { name: "I planned this" }).check();
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
  const challenge = page.getByRole("dialog", { name: "Temporary access" });
  await challenge
    .getByLabel("Type the confirmation passage")
    .fill("stay with the plan");
  await challenge.getByRole("button", { name: "Confirm passage" }).click();
  await expect(page.getByRole("dialog")).toHaveCount(0);
}
const relaunch =
  "If the app still shows the block screen, close it in the app switcher and open it again.";

test("on iPhone, access open now says how to clear a block screen still showing", async ({
  page,
}) => {
  await grant(page, phone());
  const notice = page.getByRole("status").filter({ hasText: "Access is open until" });
  await expect(notice).toContainText(relaunch);
});

test("pending access, and other platforms, do not add the app-switcher hint", async ({
  page,
}) => {
  await grant(page, phone(), true);
  await expect(
    page.getByRole("status").filter({ hasText: "Access opens" }),
  ).toBeVisible();
  await expect(page.getByText(relaunch)).toHaveCount(0);
});

test("on a Mac, open access has no app-switcher hint", async ({ page }) => {
  const state = phone();
  state.platform = "macos";
  await grant(page, state);
  await expect(
    page.getByRole("status").filter({ hasText: "Access is open until" }),
  ).toBeVisible();
  await expect(page.getByText(relaunch)).toHaveCount(0);
});
