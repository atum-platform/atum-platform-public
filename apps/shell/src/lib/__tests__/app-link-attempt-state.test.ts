// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { expireAppLinkInitiations, readAppLinkAttemptState } from "../app-link-attempt-state";

const USER_ID = "60000000-0000-4000-8000-000000000001";
const APP_ID = "00000000-0000-4000-8000-000000000002";

function service(result: { data: unknown; error: { message?: string } | null }) {
  return { schema: () => ({ rpc: vi.fn(async () => result) }) };
}

describe("app-link attempt state", () => {
  it.each(["idle", "in_progress", "incomplete"])("accepts the sanitized %s browser step", async (browserStep) => {
    await expect(readAppLinkAttemptState(
      USER_ID,
      service({ data: { browser_step: browserStep }, error: null }) as never,
      APP_ID,
    )).resolves.toEqual({ browserStep });
  });

  it("rejects unknown or malformed state instead of treating it as idle", async () => {
    await expect(readAppLinkAttemptState(
      USER_ID,
      service({ data: { browser_step: "expired", initiation_id: USER_ID }, error: null }) as never,
      APP_ID,
    )).resolves.toEqual({ error: "attempt_state_unavailable" });
  });

  it("validates identifier-free expiry metrics", async () => {
    const metrics = {
      expired_total: 2,
      ticket_unopened_desktop: 1,
      ticket_unopened_browser: 0,
      browser_incomplete_desktop: 1,
      browser_incomplete_browser: 0,
      oldest_age_seconds: 1801,
    };
    await expect(expireAppLinkInitiations(
      service({ data: metrics, error: null }) as never,
    )).resolves.toEqual(metrics);
  });

  it("rejects partial expiry telemetry", async () => {
    await expect(expireAppLinkInitiations(
      service({ data: { expired_total: 1 }, error: null }) as never,
    )).rejects.toThrow("app_link_initiation_expiry_invalid_response");
  });
});
