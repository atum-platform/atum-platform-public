// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ authorized: true, fails: false, service: {} as object | null, calls: 0 }));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/cron-auth", () => ({ isAuthorizedCronRequest: () => state.authorized }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => state.service }));
vi.mock("@/lib/app-submissions/cleanup", () => ({
  runAppSubmissionCleanup: async () => {
    state.calls += 1;
    if (state.fails) throw new Error("unavailable");
    return { expired: 1, missing: 0, failure_windows_deleted: 2, deleted_objects: 3 };
  },
}));

import { GET, POST } from "./route";

describe("app submission quarantine cleanup cron", () => {
  beforeEach(() => { state.authorized = true; state.fails = false; state.service = {}; state.calls = 0; });

  it("refuses without the cron secret", async () => {
    state.authorized = false;
    const denied = await GET(new Request("https://atum.test/api/cron/app-submission-cleanup"));
    expect(denied.status).toBe(401);
    expect(denied.headers.get("cache-control")).toBe("no-store");
    expect(state.calls).toBe(0);
  });

  it("runs the sweep and reports counts only", async () => {
    for (const handler of [GET, POST]) {
      const response = await handler(new Request("https://atum.test/api/cron/app-submission-cleanup"));
      expect(response.status).toBe(200);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.json()).toEqual({ expired: 1, missing: 0, failure_windows_deleted: 2, deleted_objects: 3 });
    }
  });

  it("is unavailable without a client or when the sweep fails", async () => {
    for (const service of [null, {}]) {
      state.service = service;
      state.fails = true;
      const response = await GET(new Request("https://atum.test/api/cron/app-submission-cleanup"));
      expect(response.status).toBe(503);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(state.calls).toBe(service ? 1 : 0);
    }
  });
});
