// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  app: { appId: "50000000-0000-4000-8000-000000000010", appVersionId: "50000000-0000-4000-8000-000000000011" } as
    | { appId: string; appVersionId: string }
    | string,
  rpc: { data: null as unknown, error: null as { message: string } | null },
  lastArgs: null as Record<string, unknown> | null,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/claims/server", async () => {
  const actual = await vi.importActual<typeof import("@/lib/claims/server")>("@/lib/claims/server");
  return { ...actual, authenticateClaimApp: async () => state.app };
});
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (_name: string, args: Record<string, unknown>) => {
        state.lastArgs = args;
        return state.rpc;
      },
    }),
  }),
}));

import { CLAIM_PROFILE } from "@/lib/claims";
import { POST } from "./route";

const CLAIM_ID = "50000000-0000-4000-8000-000000000021";

function post(body: unknown) {
  return new Request("https://atum.example/api/platform/identity/claims/revoke", {
    method: "POST",
    headers: { authorization: "Bearer moon-secret", "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

function revokeBody(overrides: Record<string, unknown> = {}) {
  return {
    profile: CLAIM_PROFILE,
    claim_id: CLAIM_ID,
    idempotency_key: "moon-revoke-0001",
    reason: "user_cancelled",
    ...overrides,
  };
}

describe("claim.revoke", () => {
  beforeEach(() => {
    state.app = { appId: "50000000-0000-4000-8000-000000000010", appVersionId: "50000000-0000-4000-8000-000000000011" };
    state.rpc = { data: { claim_id: CLAIM_ID, revoked_at: "2026-08-18T00:03:00.000Z" }, error: null };
    state.lastArgs = null;
  });

  it("terminalizes a pending claim for its issuing app", async () => {
    const response = await POST(post(revokeBody()));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      profile: CLAIM_PROFILE,
      claim_id: CLAIM_ID,
      status: "revoked",
      revoked_at: "2026-08-18T00:03:00.000Z",
    });
    expect(state.lastArgs?.target_app_id).toBe("50000000-0000-4000-8000-000000000010");
  });

  it("requires the revoke scope specifically", async () => {
    state.app = "insufficient_scope";
    expect((await POST(post(revokeBody()))).status).toBe(403);
    expect(state.lastArgs).toBeNull();
  });

  it("rejects an unenumerated revocation reason", async () => {
    expect((await POST(post(revokeBody({ reason: "operator_override" })))).status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });

  it("reports a redeemed claim as already redeemed rather than revoking it", async () => {
    state.rpc = { data: null, error: { message: "claim_already_redeemed" } };
    const response = await POST(post(revokeBody()));
    expect(response.status).toBe(409);
    expect((await response.json()).error).toBe("claim_already_redeemed");
  });

  it("reports an unknown claim without confirming another app's state", async () => {
    state.rpc = { data: null, error: { message: "claim_not_found" } };
    const response = await POST(post(revokeBody()));
    expect(response.status).toBe(404);
    expect(await response.text()).not.toContain("50000000-0000-4000-8000-000000000010");
  });
});
