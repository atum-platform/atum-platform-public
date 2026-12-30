import { chromium, expect, type FullConfig } from "@playwright/test";

// webServer's /login probe compiles only that page. Compile the authenticated
// shell and its startup reads before any spec starts its interaction timers.
// Keep this context disposable: specs must still exercise their own login.
export default async function globalSetup(config: FullConfig) {
  const started = Date.now();
  const baseURL = config.projects[0]?.use.baseURL;
  if (!baseURL) throw new Error("Shell E2E warmup requires a baseURL");
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage({ baseURL });
    // Same bounded compilation budget as the Next webServer readiness probe;
    // this does not change test/assertion timeouts or retry failed interactions.
    const readinessTimeout = 120_000;
    page.setDefaultTimeout(readinessTimeout);
    page.setDefaultNavigationTimeout(readinessTimeout);
    await page.goto("/login");
    await page.getByRole("textbox", { name: "Email" }).fill("atum-alice@example.test");
    await page.getByRole("textbox", { name: "Mật khẩu" }).fill("Atum-test-alice-2026!");
    // Install the listener before login; await it immediately so a failed
    // startup read cannot become an unhandled rejection during navigation.
    const startupPaths = ["/api/assistant/profile", "/api/contacts", "/api/conversations"];
    const [responses] = await Promise.all([
      Promise.all(startupPaths.map((path) => page.waitForResponse((response) => {
        return response.request().method() === "GET"
          && new URL(response.url()).pathname === path;
      }, { timeout: readinessTimeout }))),
      page.getByRole("button", { name: "Đăng nhập", exact: true }).click(),
    ]);
    for (const response of responses) {
      if (!response.ok()) {
        throw new Error(`Shell E2E warmup ${new URL(response.url()).pathname} returned ${response.status()}`);
      }
    }
    await expect(page.getByRole("button", { name: /^Đã xác minh Moon\b/ }).first())
      .toBeVisible({ timeout: readinessTimeout });
    console.log(`E2E_WARMUP_OK elapsed_ms=${Date.now() - started} shell and startup reads ready; fresh contexts for specs`);
  } finally {
    await browser.close();
  }
}
