import { defineConfig, devices } from "@playwright/test";

function configuredPort(name: string, fallback: number) {
  const value = process.env[name];
  if (value === undefined || value === "") return fallback;
  if (!/^\d+$/.test(value)) {
    throw new Error(`${name} must contain only decimal digits`);
  }
  const port = Number(value);
  if (!Number.isInteger(port) || port < 1 || port > 65_535) {
    throw new Error(`${name} must be an integer from 1 through 65535`);
  }
  return port;
}

const moonPort = configuredPort("ATUM_E2E_MOON_PORT", 3013);
const shellPort = configuredPort("ATUM_E2E_SHELL_PORT", 3012);

export default defineConfig({
  testDir: "./test/e2e",
  testMatch: "*.spec.ts",
  globalSetup: "./test/e2e/global-setup.ts",
  fullyParallel: false,
  workers: 1,
  retries: 0,
  timeout: 90_000,
  expect: { timeout: 30_000 },
  use: {
    baseURL: `http://127.0.0.1:${shellPort}`,
    trace: "retain-on-failure",
  },
  projects: [{ name: "chromium", use: { ...devices["Desktop Chrome"] } }],
  webServer: [
    {
      command: "node test/e2e/moon-stub.mjs",
      url: `http://127.0.0.1:${moonPort}/health`,
      env: { PORT: String(moonPort) },
      reuseExistingServer: false,
      timeout: 30_000,
    },
    {
      command: `pnpm exec next dev --webpack --hostname 127.0.0.1 --port ${shellPort}`,
      url: `http://127.0.0.1:${shellPort}/login`,
      env: { NEXT_DIST_DIR: ".next-e2e" },
      reuseExistingServer: false,
      timeout: 120_000,
    },
  ],
});
