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

/** A Mac host that can edit groups, with group 0 unlocked and editable. */
function macHost(): Snapshot {
  const s = enforcingPhone();
  s.platform = "macos";
  s.capabilities = ["editGroups", "temporaryAccess", "pickApplications"];
  s.enforcement = {
    state: "active",
    title: "Web filter on",
    headline: "Web filter on",
    detail: "Fake host.",
  };
  const g = s.groups[0];
  g.canEdit = true;
  g.changePolicy = { kind: "none", words: 40, delayDays: 0 };
  delete g.unlock;
  g.temporaryPolicy = {
    allowed: true,
    words: 40,
    maximumMinutes: 30,
    resetDays: null,
    waitMinutes: 0,
  };
  return s;
}
const saved = (page: Page) =>
  page.evaluate(() =>
    (window as any).commands.filter((c: any) => c.type === "saveGroup"),
  );

test("a temporary-access maximum that is not whole hours saves unchanged", async ({
  page,
}) => {
  const state = macHost();
  const name = state.groups[0].name;
  await fakeHost(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: `Edit ${name}` }).click();
  const field = page.getByLabel("Maximum temporary access (minutes)");
  await expect(field).toHaveValue("30");
  await page.getByLabel("Name", { exact: true }).fill("Renamed group");
  await page.getByRole("button", { name: "Save group" }).click();
  await expect.poll(async () => (await saved(page)).length).toBe(1);
  expect((await saved(page))[0].group.temporaryPolicy.maximumMinutes).toBe(30);
});

test("the group editor names a problem instead of silently refusing to save", async ({
  page,
}) => {
  const state = macHost();
  await fakeHost(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: `Edit ${state.groups[0].name}` }).click();
  const field = page.getByLabel("Maximum temporary access (minutes)");
  await field.fill("90");
  await expect(page.locator("label.number-field", { has: field })).toContainText(
    "1 hour 30 minutes",
  );
  await field.fill("");
  const problem = page.locator("[data-editor-problem]");
  await expect(problem).toContainText("1 to 480 minutes");
  await expect(page.getByRole("button", { name: "Save group" })).toBeDisabled();
  await field.fill("600");
  await expect(problem).toContainText("1 to 480 minutes");
  await field.fill("45");
  await expect(problem).toHaveCount(0);
  // "Type a passage, then wait" starting from no wait used to block Save.
  await page
    .getByRole("combobox", { name: "Change policy", exact: true })
    .selectOption("delay");
  await expect(page.getByLabel("Unlock wait (days)")).toHaveValue("1");
  await page.getByRole("button", { name: "Save group" }).click();
  await expect.poll(async () => (await saved(page)).length).toBe(1);
  const group = (await saved(page))[0].group;
  expect(group.changePolicy).toMatchObject({ kind: "delay", delayDays: 1 });
  expect(group.temporaryPolicy.maximumMinutes).toBe(45);
});

test("choosing applications on a Mac adds to the list; a pre-seeded picker replaces it", async ({
  page,
}) => {
  const state = macHost();
  state.groups[0].applications = ["com.example.first"];
  await fakeHost(page, state);
  await page.addInitScript(() => {
    (window as any).onHostCommand = (c: any) =>
      c.type === "pickApplications"
        ? {
            result: (window as any).replaces
              ? { applications: ["com.example.only"], replaces: true }
              : // NSOpenPanel returns only what was just chosen.
                { applications: ["com.example.second"] },
          }
        : undefined;
  });
  await page.goto("/");
  await page.getByRole("button", { name: `Edit ${state.groups[0].name}` }).click();
  await page.getByRole("button", { name: "Choose applications" }).click();
  await expect(page.getByText("com.example.second")).toBeVisible();
  await expect(page.getByText("com.example.first")).toHaveCount(1);
  await page.evaluate(() => ((window as any).replaces = true));
  await page.getByRole("button", { name: "Choose applications" }).click();
  await expect(page.getByText("com.example.only")).toBeVisible();
  await expect(page.getByText("com.example.first")).toHaveCount(0);
});

test("the access dialog offers exactly the host's durations, and says when there are none", async ({
  page,
}) => {
  const state = macHost();
  state.platform = "windows";
  state.groups[0].temporaryPolicy.maximumMinutes = 60;
  state.groups[0].temporaryPolicy.durations = [10, 30, 60];
  state.groups[1].temporaryPolicy = {
    ...state.groups[0].temporaryPolicy,
    durations: [],
    unavailableReason: "This session's time is used up.",
  };
  state.groups[1].canEdit = true;
  await fakeHost(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: `Edit ${state.groups[0].name}` }).click();
  await page.getByRole("button", { name: "Disable temporarily…" }).click();
  const dialog = page.getByRole("dialog", { name: /Temporary access/ });
  const select = dialog.getByLabel("For how long?");
  await expect(select).toHaveValue("10");
  expect(
    await select.locator("option").evaluateAll((o) =>
      o.map((v) => (v as HTMLOptionElement).value),
    ),
  ).toEqual(["10", "30", "60"]);
  await dialog.getByRole("button", { name: "Cancel" }).click();
  await page.getByRole("button", { name: "Cancel" }).click();
  await page.getByRole("button", { name: `Edit ${state.groups[1].name}` }).click();
  await expect(
    page.getByRole("button", { name: "Disable temporarily…" }),
  ).toBeDisabled();
  await expect(page.getByText("This session's time is used up.")).toBeVisible();
});

test("a block-screen request never keeps a duration the chosen group does not offer", async ({
  page,
}) => {
  const state = enforcingPhone();
  state.capabilities = ["editGroups", "temporaryAccess", "accessRequests"];
  const [a, b] = state.groups;
  a.temporaryPolicy = { ...a.temporaryPolicy, allowed: true, durations: [1, 5, 60] };
  b.temporaryPolicy = { ...b.temporaryPolicy, allowed: true, durations: [10, 30] };
  state.accessRequest = { id: "req-1", groupIDs: [a.id, b.id] };
  await fakeHost(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: "Answer…" }).click();
  const dialog = page.getByRole("dialog", { name: /Temporary access/ });
  await dialog.getByLabel("For how long?").selectOption("60");
  await dialog.getByLabel("Which group?").selectOption(b.id);
  await expect(dialog.getByLabel("For how long?")).toHaveValue("10");
  await dialog
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("answer one message then stop");
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
  const sent = await page.evaluate(() =>
    (window as any).commands.find((c: any) => c.type === "answerAccessRequest"),
  );
  expect(sent).toMatchObject({ groupID: b.id, minutes: 10 });
});

test("temporary access granted from the editor does not make its Save fail", async ({
  page,
}) => {
  const state = macHost();
  state.revision = "r1";
  await fakeHost(page, state);
  await page.addInitScript(() => {
    const host = window as any;
    host.onHostCommand = (c: any, s: any) => {
      if (c.type === "requestTemporaryAccess")
        return {
          result: {
            challenge: {
              id: "c1",
              title: "Temporary access",
              passage: "stay with the plan",
              detail: "Type it.",
              expiresAt: new Date(Date.now() + 600_000).toISOString(),
            },
          },
        };
      if (c.type === "submitChallenge") {
        s.revision = "r2";
        s.groups[0].suspendedUntil = new Date(Date.now() + 600_000).toISOString();
        return undefined;
      }
      if (c.type === "saveGroup" && c.revision !== s.revision)
        return { ok: false, error: "Settings changed. Close this dialog and reopen it before saving." };
      return undefined;
    };
  });
  await page.goto("/");
  await page.getByRole("button", { name: `Edit ${state.groups[0].name}` }).click();
  await page.getByLabel("Name", { exact: true }).fill("Kept draft");
  await page.getByRole("button", { name: "Disable temporarily…" }).click();
  const access = page.getByRole("dialog", { name: /Temporary access/ });
  await access
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("check one thing then stop");
  await access.getByRole("button", { name: "Continue to passage" }).click();
  const challenge = page.getByRole("dialog", { name: "Temporary access" });
  await challenge.getByLabel("Type the confirmation passage").fill("stay with the plan");
  await challenge.getByRole("button", { name: "Confirm passage" }).click();
  await expect(page.getByLabel("Name", { exact: true })).toHaveValue("Kept draft");
  await page.getByRole("button", { name: "Save group" }).click();
  await expect.poll(async () => (await saved(page)).length).toBe(1);
  expect((await saved(page))[0].revision).toBe("r2");
  await expect(page.getByRole("dialog")).toHaveCount(0);
});
