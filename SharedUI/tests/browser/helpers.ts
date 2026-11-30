import type { Page } from "@playwright/test";

/**
 * Opens one of the group editor's sections ("What it blocks", "When", "Lock",
 * "Temporary access"). On a phone they start collapsed; on a wide screen
 * they are always open and this does nothing.
 */
export async function openSection(page: Page, title: string) {
  const toggle = page
    .getByRole("dialog")
    .locator(".section-toggle")
    .filter({ hasText: new RegExp(`^${title}`) });
  if (
    (await toggle.count()) &&
    (await toggle.getAttribute("aria-expanded")) === "false"
  )
    await toggle.click();
}
export async function openAllSections(page: Page) {
  const closed = page
    .getByRole("dialog")
    .locator('.section-toggle[aria-expanded="false"]');
  while (await closed.count()) await closed.first().click();
}
export const isCompact = (page: Page) =>
  (page.viewportSize()?.width ?? 1000) <= 700;
export const noHorizontalOverflow = async (page: Page) => {
  const page_ = await page.evaluate(
    () =>
      document.documentElement.scrollWidth <=
      document.documentElement.clientWidth,
  );
  const dialogs = await Promise.all(
    (await page.getByRole("dialog").all()).map((d) =>
      d.evaluate((v) => v.scrollWidth <= v.clientWidth),
    ),
  );
  return page_ && dialogs.every(Boolean);
};
