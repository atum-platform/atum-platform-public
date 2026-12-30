// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  app: { appId: "50000000-0000-4000-8000-000000000010", appVersionId: "50000000-0000-4000-8000-000000000011" } as
    | { appId: string; appVersionId: string }
    | string,
  rpc: { data: null as unknown, error: null as { message: string } | null },
  lastArgs: null as Record<string, unknown> | null,
  lastName: "",
  redemptionUrl: "https://atum.example/link/claim" as string | undefined,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/claims/server", async () => {
  const actual = await vi.importActual<typeof import("@/lib/claims/server")>("@/lib/claims/server");
  return { ...actual, authenticateClaimApp: async () => state.app };
});
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.lastName = name;
        state.lastArgs = args;
        return state.rpc;
      },
    }),
  }),
}));

import { CLAIM_PROFILE, claimTokenHash } from "@/lib/claims";
import { POST } from "./route";

const REF = "A".repeat(43);

function post(body: unknown) {
  return new Request("https://atum.example/api/platform/identity/claims", {
    method: "POST",
    headers: { authorization: "Bearer moon-secret", "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

function createBody(overrides: Record<string, unknown> = {}) {
  return {
    profile: CLAIM_PROFILE,
    external_account_ref_hash: REF,
    idempotency_key: "moon-create-0001",
    ttl_seconds: 600,
    return_uri: "https://moon.example/linked",
    ...overrides,
  };
}

describe("claim.create", () => {
  beforeEach(() => {
    state.app = { appId: "50000000-0000-4000-8000-000000000010", appVersionId: "50000000-0000-4000-8000-000000000011" };
    state.rpc = {
      data: {
        claim_id: "50000000-0000-4000-8000-000000000021",
        expires_at: "2026-08-18T00:10:00.000Z",
        replay: false,
      },
      error: null,
    };
    state.lastArgs = null;
    state.lastName = "";
    state.redemptionUrl = "https://atum.example/link/claim";
    vi.stubEnv("ATUM_CLAIM_REDEMPTION_URL",state.redemptionUrl);
    vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED","true");
    vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED","true");
    vi.stubEnv("ATUM_LINK_INITIATION_ENABLED","true");
  });
  afterEach(()=>vi.unstubAllEnvs());

  it("binds the new profile's provider attempt into the claim and idempotency digest", async () => {
    const link_attempt="L".repeat(43);
    const response=await POST(post(createBody({profile:"atum.claims/2",link_attempt})));
    expect(response.status).toBe(201);
    expect((await response.json()).profile).toBe("atum.claims/2");
    expect(state.lastName).toBe("create_bound_app_claim");
    expect(state.lastArgs?.candidate_link_attempt_hash).toBe(claimTokenHash(link_attempt));
    expect(JSON.stringify(state.lastArgs)).not.toContain(link_attempt);
    const digest=state.lastArgs?.canonical_request_digest;
    await POST(post(createBody({profile:"atum.claims/2",link_attempt:"X".repeat(43)})));
    expect(state.lastArgs?.canonical_request_digest).not.toBe(digest);
    await POST(post(createBody()));
    expect(state.lastName).toBe("create_app_claim");
    expect(state.lastArgs).not.toHaveProperty("candidate_link_attempt_hash");
  });

  it("does not accept bound claims while Matrix linking is disabled", async () => {
    vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED","false");
    expect((await POST(post(createBody({profile:"atum.claims/2",link_attempt:"L".repeat(43)})))).status).toBe(403);
    expect(state.lastArgs).toBeNull();
  });

  it("returns the raw token exactly once, with a clean redemption URI", async () => {
    const response = await POST(post(createBody()));
    expect(response.status).toBe(201);
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    const body = await response.json();
    expect(body.profile).toBe(CLAIM_PROFILE);
    expect(body.status).toBe("pending");
    expect(body.claim_token).toMatch(/^[A-Za-z0-9_-]{43}$/u);
    expect(body.redemption_uri).toBe("https://atum.example/link/claim");
    expect(body.redemption_uri).not.toContain("#");
  });

  it("hands the database only a token digest, never the token", async () => {
    const response = await POST(post(createBody()));
    const body = await response.json();
    expect(state.lastArgs?.candidate_token_hash).toMatch(/^[0-9a-f]{64}$/u);
    expect(JSON.stringify(state.lastArgs)).not.toContain(body.claim_token);
  });

  it("attributes the claim to the credential's app and active version", async () => {
    await POST(post(createBody()));
    expect(state.lastArgs?.target_app_id).toBe("50000000-0000-4000-8000-000000000010");
    expect(state.lastArgs?.target_app_version_id).toBe("50000000-0000-4000-8000-000000000011");
  });

  it("returns replay metadata without recoverable token material", async () => {
    state.rpc = {
      data: { claim_id: "50000000-0000-4000-8000-000000000021", expires_at: "2026-08-18T00:10:00.000Z", replay: true },
      error: null,
    };
    const response = await POST(post(createBody()));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      profile: CLAIM_PROFILE,
      claim_id: "50000000-0000-4000-8000-000000000021",
      expires_at: "2026-08-18T00:10:00.000Z",
      token_returned: false,
    });
  });

  it("rejects an unauthenticated or under-scoped caller", async () => {
    state.app = "unauthorized";
    expect((await POST(post(createBody()))).status).toBe(401);
    state.app = "insufficient_scope";
    expect((await POST(post(createBody()))).status).toBe(403);
  });

  it("maps a database idempotency collision to the stable wire code", async () => {
    state.rpc = { data: null, error: { message: "claim_idempotency_conflict" } };
    const response = await POST(post(createBody()));
    expect(response.status).toBe(409);
    expect((await response.json()).error).toBe("idempotency_conflict");
  });

  it("refuses an unregistered return address before touching claim state", async () => {
    const response = await POST(post(createBody({ return_uri: "https://moon.example/linked#x" })));
    expect(response.status).toBe(400);
    expect((await response.json()).error).toBe("return_uri_not_allowed");
    expect(state.lastArgs).toBeNull();
  });

  it("fails closed when no redemption entry point is configured", async () => {
    delete process.env.ATUM_CLAIM_REDEMPTION_URL;
    const response = await POST(post(createBody()));
    expect(response.status).toBe(503);
    expect(state.lastArgs).toBeNull();
  });

  it("rejects an oversized body without parsing it", async () => {
    const request = new Request("https://atum.example/api/platform/identity/claims", {
      method: "POST",
      headers: { authorization: "Bearer moon-secret" },
      body: JSON.stringify(createBody({ idempotency_key: "a".repeat(20_000) })),
    });
    expect((await POST(request)).status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });
});
