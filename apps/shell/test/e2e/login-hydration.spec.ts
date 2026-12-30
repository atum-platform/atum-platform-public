import { expect, test } from "@playwright/test";

test("login waits for hydration before accepting language or credential input", async ({ page }) => {
  let release!: () => void;
  const hydration = new Promise<void>((resolve) => { release = resolve; });
  // Hold the actual client component, leaving the server-rendered login visible.
  await page.route("**/_next/static/chunks/app/login/page.js*", async (route) => {
    const response = await route.fetch();
    await hydration;
    await route.fulfill({ response });
  });
  try {
    await page.goto("/login", { waitUntil: "commit" });
    const english = page.getByRole("button", { name: "English", exact: true });
    await expect(english).toBeVisible();
    await expect(english).toBeDisabled();
    await expect(page.getByRole("textbox", { name: "Email" })).toBeEnabled();
    await expect(page.getByLabel("Mật khẩu", { exact: true })).toBeEnabled();
    await expect(page.getByRole("button", { name: "Đăng nhập", exact: true })).toBeDisabled();
    await expect(page.getByRole("button", { name: "Đăng nhập với Google", exact: true })).toBeDisabled();
    release();
    // A single normal click must wait for readiness and change the locale.
    await english.click();
    await expect(page.getByRole("button", { name: "Tiếng Việt", exact: true })).toBeVisible();
    await page.getByRole("textbox", { name: "Email" }).fill("hydration@example.test");
    await page.getByLabel("Password", { exact: true }).fill("hydration-password");
    await expect(page.getByRole("textbox", { name: "Email" })).toHaveValue("hydration@example.test");
    await expect(page.getByRole("button", { name: "Sign in", exact: true })).toBeEnabled();
    await page.getByRole("button", { name: "Tiếng Việt", exact: true }).click();
    await expect(english).toBeVisible();
  } finally {
    release();
    await page.unrouteAll({ behavior: "wait" });
  }
});
