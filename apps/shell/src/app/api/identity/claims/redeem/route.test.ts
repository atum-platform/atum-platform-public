// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  user: { id: "50000000-0000-4000-8000-000000000001" } as { id: string } | null,
  rpc: { data: null as unknown, error: null as { message: string } | null },
  lastArgs: null as Record<string, unknown> | null,
  cookie: undefined as string | undefined,
  initiationCookie: undefined as string | undefined,
}));

vi.mock("server-only", () => ({}));
vi.mock("next/headers", () => ({
  cookies: async () => ({ get: (name: string) => {
    const value = name === "atum_link_initiation" ? state.initiationCookie : state.cookie;
    return value === undefined ? undefined : { value };
  } }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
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

import {
  CLAIM_PROFILE,
  decodeBindingKey,
  mintCsrfToken,
  openClaimReturnHandoff,
  sealClaimBinding,
} from "@/lib/claims";
import { POST } from "./route";
import { sealLinkInitiationBinding } from "@/lib/link-initiation";

const CLAIM_ID = "50000000-0000-4000-8000-000000000021";
const USER_ID = "50000000-0000-4000-8000-000000000001";
const OTHER_USER_ID = "50000000-0000-4000-8000-000000000002";
let csrf = "";

function bind(overrides: Partial<{ claim_id: string; user_id: string | null; issued_at: number }> = {}) {
  const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!;
  csrf = mintCsrfToken();
  state.cookie = sealClaimBinding(
    { claim_id: CLAIM_ID, user_id: null, csrf, issued_at: Date.now(), ...overrides },
    key,
  );
}

function post(body: unknown, headers: Record<string, string> = {}) {
  return new Request("https://atum.example/api/identity/claims/redeem", {
    method: "POST",
    headers: {
      origin: "https://atum.example",
      "content-type": "application/json",
      "x-atum-claim-csrf": csrf,
      ...headers,
    },
    body: JSON.stringify(body),
  });
}

function redeemBody(overrides: Record<string, unknown> = {}) {
  return {
    profile: CLAIM_PROFILE,
    claim_id: CLAIM_ID,
    confirmation: true,
    idempotency_key: "moon-redeem-0001",
    ...overrides,
  };
}

describe("claim.redeem", () => {
  beforeEach(() => {
    delete process.env.ATUM_LINK_INITIATION_ENABLED;
    process.env.ATUM_CLAIM_BINDING_KEY = Buffer.alloc(32, 5).toString("base64url");
    state.user = { id: USER_ID };
    state.rpc = {
      data: {
        claim_id: CLAIM_ID,
        installation_id: "50000000-0000-4000-8000-000000000031",
        link_id: "50000000-0000-4000-8000-000000000041",
        pairwise_subject: `ps_${"a".repeat(43)}`,
        redeemed_at: "2026-08-18T00:05:00.000Z",
        replay: false,
      },
      error: null,
    };
    state.lastArgs = null;
    state.initiationCookie = undefined;
    bind();
  });

  it("redeems a possession-bound claim for the authenticated user", async () => {
    const response = await POST(post(redeemBody()));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      profile: CLAIM_PROFILE,
      claim_id: CLAIM_ID,
      status: "redeemed",
      installation_id: "50000000-0000-4000-8000-000000000031",
      redeemed_at: "2026-08-18T00:05:00.000Z",
    });
    expect(state.lastArgs?.target_user_id).toBe(USER_ID);
    expect(state.lastArgs).not.toHaveProperty("target_initiation_id");
  });

  it("passes the sealed initiating account into the same redemption transaction", async () => {
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!;
    state.initiationCookie = sealLinkInitiationBinding({
      initiation_id: "60000000-0000-4000-8000-000000000020",
      user_id: USER_ID,
      app_id: "00000000-0000-4000-8000-000000000002",
      issued_at: Date.now(),
    }, key);
    expect((await POST(post(redeemBody()))).status).toBe(200);
    expect(state.lastArgs?.target_initiation_id).toBe("60000000-0000-4000-8000-000000000020");
  });

  it("rejects a tampered initiation cookie before calling redemption authority", async () => {
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    state.initiationCookie = "tampered";
    expect((await POST(post(redeemBody()))).status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });

  it("rejects an initiation sealed for a different signed-in account", async () => {
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!;
    state.initiationCookie = sealLinkInitiationBinding({
      initiation_id: "60000000-0000-4000-8000-000000000020",
      user_id: OTHER_USER_ID,
      app_id: "00000000-0000-4000-8000-000000000002",
      issued_at: Date.now(),
    }, key);
    expect((await POST(post(redeemBody()))).status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });

  it("derives the user from the session and ignores any body-supplied identity", async () => {
    const response = await POST(post({ ...redeemBody(), user_id: OTHER_USER_ID }));
    expect(response.status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });

  it("never leaks the pairwise subject or link id to the browser", async () => {
    const body = await (await POST(post(redeemBody()))).json();
    expect(JSON.stringify(body)).not.toContain("ps_");
    expect(body.link_id).toBeUndefined();
  });

  it("clears the single-purpose binding after a completed redemption", async () => {
    const response = await POST(post(redeemBody()));
    expect(response.cookies.get("atum_claim_binding")?.value).toBe("");
    expect(response.cookies.get("atum_link_initiation")).toBeUndefined();
  });

  it("mints a short-lived HttpOnly return handoff without widening the claims body", async () => {
    const response = await POST(post(redeemBody()));
    const cookie = response.cookies.get("atum_claim_return");
    expect(cookie?.httpOnly).toBe(true);
    expect(cookie?.sameSite).toBe("strict");
    expect(cookie?.path).toBe("/api/identity/claims/complete");
    expect(cookie?.maxAge).toBe(600);
    const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!;
    expect(openClaimReturnHandoff(cookie?.value, key)).toMatchObject({
      claim_id: CLAIM_ID,
      user_id: USER_ID,
      csrf,
      consumed: false,
    });
    expect(await response.json()).not.toHaveProperty("return_uri");
  });

  it("fails closed on a substituted claim id", async () => {
    const response = await POST(post(redeemBody({ claim_id: "50000000-0000-4000-8000-000000000099" })));
    expect(response.status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });

  it("fails closed on a missing, stale, or account-swapped binding", async () => {
    state.cookie = undefined;
    expect((await POST(post(redeemBody()))).status).toBe(400);
    bind({ issued_at: Date.now() - 20 * 60_000 });
    expect((await POST(post(redeemBody()))).status).toBe(400);
    bind({ user_id: OTHER_USER_ID });
    expect((await POST(post(redeemBody()))).status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });

  it("fails closed without a matching CSRF token", async () => {
    const response = await POST(post(redeemBody(), { "x-atum-claim-csrf": mintCsrfToken() }));
    expect(response.status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });

  it("refuses a cross-site redemption before reading the session", async () => {
    const response = await POST(post(redeemBody(), { origin: "https://evil.test" }));
    expect(response.status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });

  it("requires an authenticated Atum session", async () => {
    state.user = null;
    expect((await POST(post(redeemBody()))).status).toBe(401);
    expect(state.lastArgs).toBeNull();
  });

  it("requires an explicit confirmation", async () => {
    expect((await POST(post(redeemBody({ confirmation: false })))).status).toBe(400);
    expect(state.lastArgs).toBeNull();
  });

  it("maps membership, theft, and conflict failures to their stable codes", async () => {
    state.rpc = { data: null, error: { message: "account_membership_inactive" } };
    expect((await (await POST(post(redeemBody()))).json()).error).toBe("membership_inactive");
    bind();
    state.rpc = { data: null, error: { message: "claim_already_redeemed" } };
    expect((await (await POST(post(redeemBody()))).json()).error).toBe("claim_already_redeemed");
    bind();
    state.rpc = { data: null, error: { message: "installation_link_conflict" } };
    expect((await (await POST(post(redeemBody()))).json()).error).toBe("link_conflict");
  });
});
