import { test, expect, type Page } from "@playwright/test";
import { previewSnapshot } from "../../src/preview.ts";
import type { TemporaryPolicy } from "../../src/contract.ts";
import { noHorizontalOverflow } from "./helpers.ts";

/** A fake native host with one shaped temporary policy; records commands. */
async function installHost(page: Page, policy: Partial<TemporaryPolicy>) {
  const state = previewSnapshot();
  state.platform = "macos";
  state.enforcement = {
    state: "active",
    title: "Web filter on",
    headline: "WEB FILTER ON",
    detail: "Fake host for tests.",
  };
  state.capabilities = ["editGroups", "temporaryAccess"];
  const g = state.groups[0];
  g.temporaryPolicy = { ...g.temporaryPolicy, words: 40, ...policy };
  if (!("durations" in policy)) delete g.temporaryPolicy.durations;
  g.temporaryPassageWords = 40;
  g.suspendedUntil = undefined;
  await page.addInitScript((initial) => {
    const state = initial;
    const listeners = new Set<(event: { data: unknown }) => void>();
    const host = window as any;
    host.sentCommands = [];
    host.chrome ??= {};
    host.chrome.webview = {
      addEventListener(_: string, fn: (event: { data: unknown }) => void) {
        listeners.add(fn);
      },
      removeEventListener(_: string, fn: (event: { data: unknown }) => void) {
        listeners.delete(fn);
      },
      postMessage(request: any) {
        host.sentCommands.push(request.command);
        const reply = {
          version: 1,
          id: request.id,
          ok: true,
          result: { snapshot: structuredClone(state) },
        };
        queueMicrotask(() => listeners.forEach((fn) => fn({ data: reply })));
      },
    };
  }, state);
}

async function openDialog(page: Page) {
  await page.goto("/");
  await page
    .getByRole("button", { name: "Temporary access for News & opinion" })
    .click();
  return page.getByRole("dialog", { name: /Temporary access/ });
}
const optionLabels = (page: Page) =>
  page
    .getByRole("dialog")
    .getByLabel("For how long?")
    .locator("option")
    .allTextContents();

test("an 8-hour maximum offers 2, 4 and 8 hours, says the passage and sends the minutes", async ({
  page,
}) => {
  await installHost(page, { maximumMinutes: 480 });
  const dialog = await openDialog(page);
  expect(await optionLabels(page)).toEqual([
    "1 minute",
    "5 minutes",
    "10 minutes",
    "30 minutes",
    "1 hour",
    "2 hours",
    "4 hours",
    "8 hours",
  ]);
  const passage = dialog.locator("[data-access-passage]");
  await expect(passage).toHaveText("1 minute needs a 40-word passage.");
  await dialog.getByLabel("For how long?").selectOption("480");
  await expect(passage).toHaveText("8 hours needs an 80-word passage.");
  await dialog.getByLabel("For how long?").selectOption("120");
  await expect(passage).toHaveText("2 hours needs an 80-word passage.");
  await dialog.getByLabel("For how long?").selectOption("240");
  await expect(passage).toHaveText("4 hours needs an 80-word passage.");
  expect(await noHorizontalOverflow(page)).toBe(true);
  await dialog
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("write the long report then stop");
  await dialog.getByRole("radio", { name: "I planned this" }).check();
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
  const sent = await page.evaluate(() =>
    (window as any).sentCommands.find(
      (c: any) => c.type === "requestTemporaryAccess",
    ),
  );
  expect(sent).toMatchObject({ groupID: "news", minutes: 240 });
});

test("a one-hour maximum offers no hour-long options", async ({ page }) => {
  await installHost(page, { maximumMinutes: 60 });
  await openDialog(page);
  const labels = await optionLabels(page);
  expect(labels.at(-1)).toBe("1 hour");
  expect(labels).not.toContain("2 hours");
});

test("only the durations the host sends appear", async ({ page }) => {
  await installHost(page, { maximumMinutes: 480, durations: [30, 120] });
  const dialog = await openDialog(page);
  expect(await optionLabels(page)).toEqual(["30 minutes", "2 hours"]);
  await dialog.getByLabel("For how long?").selectOption("120");
  await expect(dialog.locator("[data-access-passage]")).toHaveText(
    "2 hours needs an 80-word passage.",
  );
  await dialog
    .getByLabel("What will you do with this time, and when will you stop?")
    .fill("finish the two hour task");
  await dialog.getByRole("radio", { name: "I planned this" }).check();
  await dialog.getByRole("button", { name: "Continue to passage" }).click();
  const sent = await page.evaluate(() =>
    (window as any).sentCommands.find(
      (c: any) => c.type === "requestTemporaryAccess",
    ),
  );
  expect(sent).toMatchObject({ minutes: 120 });
});
