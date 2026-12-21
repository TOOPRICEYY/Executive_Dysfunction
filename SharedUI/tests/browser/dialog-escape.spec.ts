import { expect, test } from "@playwright/test";

test("repeated Escape never hides a dialog that still holds typed text", async ({
  page,
}) => {
  await page.goto("/?preview=1");
  await page.getByRole("button", { name: /^Temporary access for/ }).first().click();
  const dialog = page.getByRole("dialog");
  await dialog.locator("textarea").first().fill("read one thing then stop");
  for (let i = 0; i < 5; i++) {
    await page.keyboard.press("Escape");
    await page.waitForTimeout(60);
  }
  await expect(dialog).toBeVisible();
  await expect(dialog.locator("textarea").first()).toHaveValue(
    "read one thing then stop",
  );
  if (!(await dialog.locator("[data-discard]").isVisible()))
    await page.keyboard.press("Escape");
  await dialog.getByRole("button", { name: "Discard" }).click();
  await expect(dialog).toHaveCount(0);
});
