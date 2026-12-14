import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { Snapshot } from "../../src/contract.ts";
import {
  isCompact,
  noHorizontalOverflow,
  openAllSections,
  openSection,
} from "./helpers.ts";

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
  await openAllSections(page);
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
  await page
    .getByRole("button", { name: `Edit ${state.groups[0].name}` })
    .click();
  await openSection(page, "Temporary access");
  const field = page.getByLabel("Maximum temporary access (minutes)");
  await field.fill("90");
  await expect(
    page.locator("label.number-field", { has: field }),
  ).toContainText("1 hour 30 minutes");
  await field.fill("");
  const problem = page.locator("[data-editor-problem]");
  await expect(problem).toContainText("1 to 480 minutes");
  // The problem and Save stay in view together, whatever is scrolled.
  await expect(problem).toBeInViewport();
  await expect(page.getByRole("button", { name: "Save group" })).toBeDisabled();
  await expect(
    page.getByRole("button", { name: "Save group" }),
  ).toBeInViewport();
  if (isCompact(page)) {
    // On a phone a closed section's problem offers to show it.
    await page.locator(".section-toggle", { hasText: /^Temporary access/ }).click();
    await problem.getByRole("button", { name: "Show" }).click();
    await expect(field).toBeVisible();
  }
  await field.fill("600");
  await expect(problem).toContainText("1 to 480 minutes");
  await field.fill("45");
  await expect(problem).toHaveCount(0);
  // "Type a passage, then wait" starting from no wait used to block Save.
  await openSection(page, "Lock");
  await page
    .getByRole("combobox", { name: "What unlocking takes" })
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
  await page
    .getByRole("button", { name: `Edit ${state.groups[0].name}` })
    .click();
  await openSection(page, "What it blocks");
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
  state.groups[1].status = "blocking";
  state.groups[1].now = { state: "blocking", headline: "Blocking now" };
  await fakeHost(page, state);
  await page.goto("/");
  await page
    .getByRole("button", { name: `Temporary access for ${state.groups[0].name}` })
    .click();
  const dialog = page.getByRole("dialog", { name: /Temporary access/ });
  const select = dialog.getByLabel("For how long?");
  await expect(select).toHaveValue("10");
  expect(
    await select
      .locator("option")
      .evaluateAll((o) => o.map((v) => (v as HTMLOptionElement).value)),
  ).toEqual(["10", "30", "60"]);
  await dialog.getByRole("button", { name: "Cancel" }).click();
  // Nothing offered now: the row says why, with no dead button.
  const line = page.locator(
    `[data-group-access="${state.groups[1].id}"] .row-access`,
  );
  await expect(line).toHaveText(
    "No temporary access right now. This session's time is used up.",
  );
  await expect(line.getByRole("button")).toHaveCount(0);
});

test("a block-screen request never keeps a duration the chosen group does not offer", async ({
  page,
}) => {
  const state = enforcingPhone();
  state.capabilities = ["editGroups", "temporaryAccess", "accessRequests"];
  const [a, b] = state.groups;
  a.temporaryPolicy = {
    ...a.temporaryPolicy,
    allowed: true,
    durations: [1, 5, 60],
  };
  b.temporaryPolicy = {
    ...b.temporaryPolicy,
    allowed: true,
    durations: [10, 30],
  };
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
  await dialog.getByRole("radio", { name: "I planned this" }).check();
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
  const sent = await page.evaluate(() =>
    (window as any).commands.find((c: any) => c.type === "answerAccessRequest"),
  );
  expect(sent).toMatchObject({ groupID: b.id, minutes: 10 });
});

test("temporary access asked ahead of a block, from the editor, does not make its Save fail", async ({
  page,
}) => {
  const state = macHost();
  state.revision = "r1";
  // Not blocking now: the row offers nothing, the editor offers asking ahead.
  state.groups[0].status = "allowed";
  state.groups[0].now = {
    state: "upcoming",
    changesAt: later(60),
    headline: "Next block · in an hour",
  };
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
        s.groups[0].suspendedUntil = new Date(
          Date.now() + 600_000,
        ).toISOString();
        return undefined;
      }
      if (c.type === "saveGroup" && c.revision !== s.revision)
        return {
          ok: false,
          error:
            "Settings changed. Close this dialog and reopen it before saving.",
        };
      return undefined;
    };
  });
  await page.goto("/");
  await page
    .getByRole("button", { name: `Edit ${state.groups[0].name}` })
    .click();
  await expect(page.locator(".row-access")).toHaveCount(0);
  await openSection(page, "What it blocks");
  await page.getByLabel("Name", { exact: true }).fill("Kept draft");
  await openSection(page, "Temporary access");
  await page
    .locator("[data-access-ahead]")
    .getByRole("button", { name: "Temporary access…" })
    .click();
  const access = page.getByRole("dialog", { name: /Temporary access/ });
  await access
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("check one thing then stop");
  await access.getByRole("radio", { name: "I planned this" }).check();
  await access.getByRole("button", { name: "Continue to passage" }).click();
  const challenge = page.getByRole("dialog", { name: "Temporary access" });
  await challenge
    .getByLabel("Type the confirmation passage")
    .fill("stay with the plan");
  await challenge.getByRole("button", { name: "Confirm passage" }).click();
  await expect(page.getByLabel("Name", { exact: true })).toHaveValue(
    "Kept draft",
  );
  await page.getByRole("button", { name: "Save group" }).click();
  await expect.poll(async () => (await saved(page)).length).toBe(1);
  expect((await saved(page))[0].revision).toBe("r2");
  await expect(page.getByRole("dialog")).toHaveCount(0);
});

/** A host whose unlock request issues passages; a test decides how submissions go. */
async function challengeHost(
  page: Page,
  strict = false,
  expiresInMs = 600_000,
) {
  const state = macHost();
  state.revision = "r1";
  state.groups[0].canEdit = false;
  state.groups[0].changePolicy = { kind: "passage", words: 40, delayDays: 0 };
  await fakeHost(page, state);
  await page.addInitScript(
    ({ strict, expiresInMs }) => {
      const host = window as any;
      host.issued = 0;
      host.submitted = [];
      host.onHostCommand = (c: any, s: any) => {
        if (c.type === "requestGroupUnlock") {
          host.issued++;
          return {
            result: {
              challenge: {
                id: `c${host.issued}`,
                title: "Unlock group changes",
                passage:
                  host.issued === 1
                    ? "Keep The Promise."
                    : "Second passage here",
                detail: "Type it.",
                expiresAt: new Date(Date.now() + expiresInMs).toISOString(),
                ...(strict ? { strict: true } : {}),
              },
            },
          };
        }
        if (c.type === "submitChallenge") {
          host.submitted.push(c);
          return host.submitReply?.(c, s);
        }
        return undefined;
      };
    },
    { strict, expiresInMs },
  );
  await page.goto("/");
  await page
    .getByRole("button", { name: `Edit ${state.groups[0].name}` })
    .click();
  await openSection(page, "Lock");
  await page.getByRole("button", { name: "Start unlock…" }).click();
  return page.getByRole("dialog", { name: "Unlock group changes" });
}

test("a passage whose action failed for a fixable reason can be submitted again", async ({
  page,
}) => {
  await page.addInitScript(() => {
    (window as any).submitReply = undefined;
  });
  const dialog = await challengeHost(page);
  await page.evaluate(() => {
    const host = window as any;
    host.submitReply = (_c: any, s: any) =>
      host.submitted.length === 1
        ? { ok: false, error: "The web filter is not ready yet." }
        : ((s.groups[0].canEdit = true), undefined);
  });
  const box = dialog.getByLabel("Type the confirmation passage");
  await box.fill("keep the promise.");
  await dialog.getByRole("button", { name: "Confirm passage" }).click();
  await expect(dialog.getByRole("alert")).toContainText("not ready yet");
  // Nothing was lost: same passage, same text, no "request a new passage".
  await expect(box).toHaveValue("keep the promise.");
  await expect(
    dialog.getByRole("button", { name: "Request a new passage" }),
  ).toHaveCount(0);
  await dialog.getByRole("button", { name: "Confirm passage" }).click();
  await expect(dialog).toHaveCount(0);
  const ids = await page.evaluate(() =>
    (window as any).submitted.map((c: any) => c.challengeID),
  );
  expect(ids).toEqual(["c1", "c1"]);
});

test("a passage the host has ended offers a new one instead of a dead end", async ({
  page,
}) => {
  const dialog = await challengeHost(page);
  await page.evaluate(() => {
    (window as any).submitReply = () => ({
      ok: false,
      error:
        "This passage expired, or settings changed since it was shown. Request a new passage.",
      challengeEnded: true,
    });
  });
  await dialog
    .getByLabel("Type the confirmation passage")
    .fill("keep the promise.");
  await dialog.getByRole("button", { name: "Confirm passage" }).click();
  await expect(dialog.locator("[data-challenge-over]")).toContainText(
    "settings changed",
  );
  await expect(
    dialog.getByRole("button", { name: "Confirm passage" }),
  ).toBeDisabled();
  await dialog.getByRole("button", { name: "Request a new passage" }).click();
  await expect(dialog.locator("[data-challenge-over]")).toHaveCount(0);
  await expect(dialog.getByLabel("Type the confirmation passage")).toHaveValue(
    "",
  );
  await expect(dialog.getByRole("img")).toHaveAttribute(
    "aria-label",
    /Second passage here/,
  );
  const requests = await page.evaluate(() =>
    (window as any).commands.filter(
      (c: any) => c.type === "requestGroupUnlock",
    ),
  );
  expect(requests).toHaveLength(2);
});

test("an expired passage says so on its own and offers a new one", async ({
  page,
}) => {
  const dialog = await challengeHost(page, false, 1500);
  await expect(dialog.locator("[data-challenge-over]")).toContainText(
    "expired",
    { timeout: 5000 },
  );
  await expect(
    dialog.getByRole("button", { name: "Request a new passage" }),
  ).toBeVisible();
});

test("an exact passage says capitals count, and its check shows case errors", async ({
  page,
}) => {
  const dialog = await challengeHost(page, true);
  await expect(dialog.locator("[data-passage-rule]")).toContainText(
    "capitals, punctuation and single spaces all count",
  );
  await dialog
    .getByLabel("Type the confirmation passage")
    .fill("keep the promise.");
  await dialog.getByRole("button", { name: "Check passage" }).click();
  await expect(
    dialog.getByRole("status", { name: /incorrect words/ }),
  ).toHaveAttribute("aria-label", /^0 correct words, 3 incorrect/);
  await dialog
    .getByLabel("Type the confirmation passage")
    .fill("Keep  The Promise.");
  await dialog.getByRole("button", { name: "Check again" }).click();
  await expect(dialog.getByText("Check the spacing")).toBeVisible();
});

test("the passage dialog does not re-render every second while open", async ({
  page,
}) => {
  await page.addInitScript(() => {
    const host = window as any;
    host.commits = 0;
    host.__REACT_DEVTOOLS_GLOBAL_HOOK__ = {
      supportsFiber: true,
      renderers: new Map(),
      inject: () => 1,
      onCommitFiberRoot: () => host.commits++,
      onCommitFiberUnmount: () => {},
      onPostCommitFiberRoot: () => {},
      checkDCE: () => {},
    };
  });
  const dialog = await challengeHost(page);
  await expect(dialog).toBeVisible();
  const before = await page.evaluate(() => (window as any).commits);
  await page.waitForTimeout(4000);
  const after = await page.evaluate(() => (window as any).commits);
  // At most a background status read or two; never one per second.
  expect(after - before).toBeLessThan(3);
});

test("closing asks before throwing away typed work, and only then", async ({
  page,
}) => {
  const state = macHost();
  await fakeHost(page, state);
  await page.goto("/");
  const open = page.getByRole("button", {
    name: `Edit ${state.groups[0].name}`,
  });
  // Untouched: Escape closes at once.
  await open.click();
  await page.keyboard.press("Escape");
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await open.click();
  await openSection(page, "What it blocks");
  await page.getByLabel("Name", { exact: true }).fill("A new name");
  await page.keyboard.press("Escape");
  const ask = page.locator("[data-discard]");
  await expect(ask).toContainText("Discard your changes to this group?");
  await ask.getByRole("button", { name: "Keep editing" }).click();
  await expect(page.getByLabel("Name", { exact: true })).toHaveValue(
    "A new name",
  );
  await page.getByRole("button", { name: "Cancel", exact: true }).click();
  await ask.getByRole("button", { name: "Discard" }).click();
  await expect(page.getByRole("dialog")).toHaveCount(0);
  expect(await saved(page)).toHaveLength(0);
});

test("an error from one dialog does not carry over into the next", async ({
  page,
}) => {
  const state = macHost();
  await fakeHost(page, state);
  await page.addInitScript(() => {
    (window as any).onHostCommand = (c: any) =>
      c.type === "saveGroup"
        ? { ok: false, error: "This group could not be saved here." }
        : undefined;
  });
  await page.goto("/");
  await page
    .getByRole("button", { name: `Edit ${state.groups[0].name}` })
    .click();
  await page.getByRole("button", { name: "Save group" }).click();
  await expect(page.getByRole("dialog").getByRole("alert")).toContainText(
    "could not be saved",
  );
  await page.getByRole("button", { name: "Cancel", exact: true }).click();
  await page
    .getByRole("button", { name: `Edit ${state.groups[1].name}` })
    .click();
  await expect(page.getByRole("dialog")).toBeVisible();
  await expect(page.getByRole("dialog")).not.toContainText(
    "could not be saved",
  );
});

test("a block-screen request that expires while answering says so and never reopens by itself", async ({
  page,
}) => {
  const state = enforcingPhone();
  state.capabilities = ["editGroups", "temporaryAccess", "accessRequests"];
  state.groups[0].temporaryPolicy = {
    ...state.groups[0].temporaryPolicy,
    allowed: true,
  };
  state.accessRequest = { id: "req-1", groupIDs: [state.groups[0].id] };
  await fakeHost(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: "Answer…" }).click();
  const dialog = page.getByRole("dialog", { name: /Temporary access/ });
  await expect(dialog).toBeVisible();
  await page.evaluate(() => {
    delete (window as any).state.accessRequest;
    window.dispatchEvent(new Event("focus"));
  });
  await expect(dialog).toHaveCount(0);
  await expect(
    page.getByRole("status").filter({ hasText: "expired" }),
  ).toContainText("That block-screen request expired, so nothing was granted.");
  await page.evaluate(() => {
    const host = window as any;
    host.state.accessRequest = {
      id: "req-2",
      groupIDs: [host.state.groups[0].id],
    };
    window.dispatchEvent(new Event("focus"));
  });
  await expect(page.getByRole("button", { name: "Answer…" })).toBeVisible();
  await expect(dialog).toHaveCount(0);
});

test("a host without retreats or lockdown shows no dead controls for them", async ({
  page,
}) => {
  const state = macHost();
  state.platform = "windows";
  state.capabilities = [
    "editGroups",
    "temporaryAccess",
    "pickApplications",
    "enforcementControl",
  ];
  state.retreats = [];
  await fakeHost(page, state);
  await page.goto("/");
  await expect(
    page.getByRole("button", { name: `Edit ${state.groups[0].name}` }),
  ).toBeVisible();
  // Windows cannot block websites: rows never count them, the editor has no
  // website field.
  await expect(
    page.getByRole("button", { name: `Edit ${state.groups[0].name}` }),
  ).not.toContainText("website");
  await page
    .getByRole("button", { name: `Edit ${state.groups[0].name}` })
    .click();
  await expect(page.getByRole("dialog").getByLabel("Website domains")).toHaveCount(0);
  await page.getByRole("button", { name: "Close dialog" }).click();
  for (const name of [
    "Lockdown",
    "New retreat",
    "Retreats",
    "Manage lockdowns",
  ])
    await expect(page.getByRole("button", { name, exact: true })).toHaveCount(
      0,
    );
  await expect(page.getByRole("button", { name: /^All retreats/ })).toHaveCount(
    0,
  );
  await page.getByRole("button", { name: "History", exact: true }).click();
  // The History page is the bypass history itself, not a page with one button.
  await expect(
    page.getByRole("heading", { name: "Bypass history" }),
  ).toBeVisible();
  await expect(page.getByLabel("Time range")).toBeVisible();
  await expect(page.getByText("Past retreats")).toHaveCount(0);

});

test("a scheduled retreat says when it starts instead of a disabled end button", async ({
  page,
}) => {
  const state = macHost();
  state.capabilities = ["editGroups", "retreats", "retreatForm"];
  state.retreats = [
    {
      id: "r1",
      name: "Quiet week",
      startsAt: later(600),
      endsAt: later(6000),
      state: "scheduled",
      version: 1,
      groupNames: [state.groups[0].name],
      changePolicyLabel: "repeatedConfirmations",
      canRequestEnd: false,
      canEdit: true,
    },
  ];
  await fakeHost(page, state);
  await page.goto("/");
  await page.getByRole("button", { name: "Retreats", exact: true }).click();
  const row = page.locator("article", { hasText: "Quiet week" });
  await expect(row).toContainText("Starts ");
  await expect(row).toContainText("Editable until it starts.");
  await expect(row).toContainText("Lock: Repeated confirmations");
  await expect(row.locator(".chip")).toHaveText("Scheduled");
  // No version numbers: nothing a person needs.
  await expect(row).not.toContainText(/\bv1\b/);
  await expect(
    row.getByRole("button", { name: "Request early end" }),
  ).toHaveCount(0);
});

test("the compact add menu closes on Escape and on a tap outside it", async ({
  page,
}) => {
  test.skip(
    page.viewportSize()!.width > 700,
    "The add menu is the phone layout's",
  );
  const state = macHost();
  state.capabilities = ["editGroups", "lockdown", "lockdownForm"];
  await fakeHost(page, state);
  await page.goto("/");
  const add = page.getByRole("button", { name: "Add" });
  const box = await add.boundingBox();
  expect(box!.height).toBeGreaterThanOrEqual(44);
  await add.click();
  await expect(page.getByRole("menu")).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(page.getByRole("menu")).toHaveCount(0);
  await add.click();
  await page.mouse.click(20, 400);
  await expect(page.getByRole("menu")).toHaveCount(0);
});

/** The painted grid is the wide screen's; a phone edits a list of ranges. */
async function openPainter(page: Page) {
  if (isCompact(page)) await page.setViewportSize({ width: 820, height: 1100 });
  const state = macHost();
  state.groups[0].schedule = { mode: "block", slots: [] };
  await fakeHost(page, state);
  await page.goto("/");
  await page
    .getByRole("button", { name: `Edit ${state.groups[0].name}` })
    .click();
  const grid = page.getByRole("grid", { name: /Weekly schedule/ });
  await grid.scrollIntoViewIfNeeded();
  return grid;
}
const painted = (grid: ReturnType<Page["getByRole"]>) =>
  grid.locator('[role="gridcell"][aria-selected="true"]').count();
const touchMode = (page: Page) =>
  page.evaluate(() => matchMedia("(pointer: coarse)").matches);

test("on a touch screen, scrolling over the schedule never paints it", async ({
  page,
  browserName,
}) => {
  // Raw touch input goes through the Chrome DevTools Protocol.
  test.skip(browserName !== "chromium", "Needs Chromium's CDP touch input");
  const grid = await openPainter(page);
  test.skip(!(await touchMode(page)), "Touch screens only");
  const cdp = await page.context().newCDPSession(page);
  const box = (await grid.boundingBox())!;
  const x = box.x + box.width * 0.5,
    y = box.y + Math.min(box.height - 20, 400);
  const touch = (type: string, points: { x: number; y: number }[]) =>
    cdp.send("Input.dispatchTouchEvent", { type, touchPoints: points } as any);
  // A quick upward swipe, as when scrolling down through the editor.
  const scrolled = () =>
    page.evaluate(() => document.querySelector("dialog")!.scrollTop);
  const before = await scrolled();
  await touch("touchStart", [{ x, y }]);
  for (let i = 1; i <= 12; i++)
    await touch("touchMove", [{ x, y: y - i * 25 }]);
  await touch("touchEnd", []);
  await page.waitForTimeout(HOLD_WAIT);
  expect(await painted(grid)).toBe(0);
  // The drag scrolled the editor instead.
  expect(await scrolled()).toBeGreaterThan(before);
  // Let the scroll settle: a tap during a fling only stops the fling.
  await expect
    .poll(async () => {
      const at = () =>
        page.evaluate(() => document.querySelector("dialog")!.scrollTop);
      const first = await at();
      await page.waitForTimeout(250);
      return first === (await at());
    })
    .toBe(true);
  // A tap paints one cell; tapping it again clears it.
  const cell = grid.locator('[data-cell="2:18"]');
  await cell.scrollIntoViewIfNeeded();
  const c = (await cell.boundingBox())!;
  expect(c.height).toBeGreaterThanOrEqual(24);
  await page.touchscreen.tap(c.x + c.width / 2, c.y + c.height / 2);
  await expect(cell).toHaveAttribute("aria-selected", "true");
  await page.touchscreen.tap(c.x + c.width / 2, c.y + c.height / 2);
  await expect(cell).toHaveAttribute("aria-selected", "false");
  // Press and hold, then drag across the week: that paints.
  const start = { x: c.x + c.width / 2, y: c.y + c.height / 2 };
  await touch("touchStart", [start]);
  await page.waitForTimeout(HOLD_WAIT);
  for (let i = 1; i <= 4; i++)
    await touch("touchMove", [{ x: start.x + i * c.width, y: start.y }]);
  await touch("touchEnd", []);
  expect(await painted(grid)).toBeGreaterThanOrEqual(4);
});
const HOLD_WAIT = 700;

test("with a mouse, click and drag still paints", async ({ page }) => {
  const grid = await openPainter(page);
  test.skip(await touchMode(page), "Mouse only");
  const a = (await grid.locator('[data-cell="2:18"]').boundingBox())!;
  const b = (await grid.locator('[data-cell="2:21"]').boundingBox())!;
  await page.mouse.move(a.x + a.width / 2, a.y + a.height / 2);
  await page.mouse.down();
  await page.mouse.move(b.x + b.width / 2, b.y + b.height / 2, { steps: 6 });
  await page.mouse.up();
  expect(await painted(grid)).toBe(4);
});

test("the schedule can be painted from the keyboard", async ({ page }) => {
  const grid = await openPainter(page);
  await expect(grid.getByRole("row")).toHaveCount(49);
  const start = grid.locator('[data-cell="2:18"]');
  await expect(start).toHaveAttribute("tabindex", "0");
  await start.focus();
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("ArrowRight");
  await page.keyboard.press("Space");
  await expect(grid.locator('[data-cell="3:19"]')).toHaveAttribute(
    "aria-selected",
    "true",
  );
  await expect(grid.locator('[data-cell="3:19"]')).toBeFocused();
  await page.keyboard.press("Enter");
  expect(await painted(grid)).toBe(0);
});

test("on a touch screen every form field is at least 16px, so focusing one never zooms", async ({
  page,
}) => {
  const state = macHost();
  await fakeHost(page, state);
  await page.goto("/");
  test.skip(!(await touchMode(page)), "Touch screens only");
  await page
    .getByRole("button", { name: `Edit ${state.groups[0].name}` })
    .click();
  await openAllSections(page);
  await page.getByRole("button", { name: "Add time range" }).click();
  const sizes = await page.evaluate(() =>
    [...document.querySelectorAll("input, select, textarea")]
      .filter(
        (e) =>
          !["checkbox", "radio"].includes((e as HTMLInputElement).type) &&
          (e as HTMLElement).offsetParent !== null,
      )
      .map((e) => parseFloat(getComputedStyle(e).fontSize)),
  );
  expect(sizes.length).toBeGreaterThan(5);
  expect(Math.min(...sizes)).toBeGreaterThanOrEqual(16);
});

test("the focus ring is ink, not yellow, in the light theme", async ({
  page,
}) => {
  const state = macHost();
  await fakeHost(page, state);
  await page.goto("/");
  await page.keyboard.press("Tab");
  const ring = await page.evaluate(() => {
    const e = document.activeElement as HTMLElement;
    const style = getComputedStyle(e);
    return {
      color: style.outlineColor,
      ink: getComputedStyle(document.body).color,
    };
  });
  expect(ring.color).toBe(ring.ink);
});

test("one unreadable group does not blank the app; a banner names it", async ({
  page,
}) => {
  const state = macHost();
  (state.groups[1].changePolicy as any).words = 500;
  await fakeHost(page, state);
  await page.goto("/");
  await expect(
    page.getByRole("button", { name: `Edit ${state.groups[0].name}` }),
  ).toBeVisible();
  await expect(page.locator("[data-dropped-groups]")).toContainText(
    `“${state.groups[1].name}” cannot be shown`,
  );
  await expect(
    page.getByRole("button", { name: `Edit ${state.groups[1].name}` }),
  ).toHaveCount(0);
});

/**
 * The real Windows service shape (Platform/Windows/service/WorkspaceService.cpp):
 * enforcement "unknown" until filters are acknowledged, only groups that were
 * "blocking" rewritten to "unsupported", `now` sent only for a waiting group
 * (with ISO time in its headline), no summary, and `durations` per group.
 */
function windowsService(): Snapshot {
  const s = previewSnapshot();
  const opens = later(10);
  s.platform = "windows";
  s.capabilities = [
    "editGroups",
    "temporaryAccess",
    "pickApplications",
    "enforcementControl",
  ];
  s.enforcementEnabled = true;
  s.enforcement = {
    state: "unknown",
    title: "Applying changes",
    detail: "Selected application networking only. Active WFP filters: 0.",
  };
  delete s.summary;
  delete s.schedule;
  delete s.retreatGroups;
  delete s.presets;
  s.retreats = [];
  s.lockdown = null;
  s.groups = s.groups.slice(0, 3).map((g, i) => {
    const base = { ...g, canEdit: true };
    delete base.now;
    delete base.suspendedUntil;
    delete base.accessOpensAt;
    delete base.lockdownUntil;
    delete base.unlock;
    base.temporaryPolicy = {
      allowed: true,
      words: 40,
      maximumMinutes: 60,
      resetDays: null,
      waitMinutes: 10,
      durations: [10, 30, 60],
    };
    if (i === 0)
      return {
        ...base,
        status: "unsupported",
        detail:
          "Waiting for a successful filter acknowledgement; blocking is not confirmed.",
      };
    if (i === 1)
      return {
        ...base,
        status: "unsupported",
        detail:
          "Waiting for a successful filter acknowledgement; blocking is not confirmed.",
        accessOpensAt: opens,
        now: {
          state: "waiting",
          changesAt: opens,
          headline: `Access opens at ${opens} · blocking until then`,
        },
      };
    return {
      ...base,
      status: "allowed",
      detail: "Outside this group's blocking windows",
    };
  });
  return s;
}

test("windows service shape: nothing reads as blocking or shows a raw timestamp", async ({
  page,
}) => {
  const state = windowsService();
  await fakeHost(page, state);
  await page.goto("/");
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    "Check device enforcement",
  );
  await expect(page.locator(".object-row.is-blocking")).toHaveCount(0);
  await expect(page.getByText(/^Blocking now/)).toHaveCount(0);
  await expect(page.getByText(/\d{4}-\d{2}-\d{2}T\d{2}:/)).toHaveCount(0);
  const pending = page.locator(`[data-group-pending="${state.groups[1].id}"]`);
  await expect(pending).toContainText("Access requested · opens");
  await expect(pending).not.toContainText(/[Bb]locking/);
  // Not confirmed is not "not blocking": the request is still one step away.
  await expect(
    page.getByRole("button", {
      name: `Temporary access for ${state.groups[0].name}`,
    }),
  ).toBeVisible();
  expect(await noHorizontalOverflow(page)).toBe(true);
  for (const name of ["Lockdown", "New retreat", "Retreats"])
    await expect(page.getByRole("button", { name, exact: true })).toHaveCount(
      0,
    );
  await page
    .getByRole("button", { name: `Edit ${state.groups[2].name}` })
    .click();
  await openSection(page, "Temporary access");
  await page.getByRole("button", { name: "Temporary access…" }).click();
  const select = page
    .getByRole("dialog", { name: /Temporary access/ })
    .getByLabel("For how long?");
  await expect(select).toHaveValue("10");
  expect(
    await select
      .locator("option")
      .evaluateAll((o) => o.map((v) => (v as HTMLOptionElement).value)),
  ).toEqual(["10", "30", "60"]);
});
