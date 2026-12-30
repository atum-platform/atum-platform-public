// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  user: { id: "50000000-0000-4000-8000-000000000001" } as { id: string } | null,
  claimCookie: undefined as string | undefined,
  initiationCookie: undefined as string | undefined,
  rpc: { data: null as unknown, error: null as { message: string } | null },
  rpcName: null as string | null,
  rpcArgs: null as Record<string, unknown> | null,
}));

vi.mock("server-only", () => ({}));
vi.mock("next/headers", () => ({
  cookies: async () => ({
    get: (name: string) => {
      const value = name === "atum_link_initiation" ? state.initiationCookie : state.claimCookie;
      return value === undefined ? undefined : { value };
    },
  }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.rpcName = name;
        state.rpcArgs = args;
        return state.rpc;
      },
    }),
  }),
}));

import {
  decodeBindingKey,
  mintCsrfToken,
  openClaimReturnHandoff,
  sealClaimBinding,
} from "@/lib/claims";
import { sealLinkInitiationBinding } from "@/lib/link-initiation";
import { POST } from "./route";

const CLAIM_ID = "50000000-0000-4000-8000-000000000021";
const USER_ID = "50000000-0000-4000-8000-000000000001";
const OTHER_USER_ID = "50000000-0000-4000-8000-000000000002";
const APP_ID = "00000000-0000-4000-8000-000000000002";
const INITIATION_ID = "60000000-0000-4000-8000-000000000020";
let csrf = "";

function bind(initiationUser = USER_ID) {
  const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!;
  csrf = mintCsrfToken();
  state.claimCookie = sealClaimBinding({
    claim_id: CLAIM_ID,
    user_id: null,
    csrf,
    issued_at: Date.now(),
  }, key);
  state.initiationCookie = sealLinkInitiationBinding({
    initiation_id: INITIATION_ID,
    user_id: initiationUser,
    app_id: APP_ID,
    issued_at: Date.now(),
  }, key);
}

function request(headers: Record<string, string> = {}) {
  return new Request("https://atum.example/api/identity/claims/auto-connect", {
    method: "POST",
    headers: { origin: "https://atum.example", "x-atum-claim-csrf": csrf, ...headers },
  });
}

describe("Atum-origin claim auto-connect", () => {
  beforeEach(() => {
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    process.env.ATUM_CLAIM_BINDING_KEY = Buffer.alloc(32, 5).toString("base64url");
    state.user = { id: USER_ID };
    state.rpc = {
      data: {
        claim_id: CLAIM_ID,
        installation_id: "50000000-0000-4000-8000-000000000031",
        redeemed_at: "2026-08-28T00:05:00.000Z",
      },
      error: null,
    };
    state.rpcName = null;
    state.rpcArgs = null;
    bind();
  });

  it("derives all authority from the session and sealed bindings", async () => {
    const response = await POST(request());
    expect(response.status).toBe(200);
    expect(state.rpcName).toBe("autocomplete_app_claim");
    expect(state.rpcArgs).toMatchObject({
      target_claim_id: CLAIM_ID,
      target_user_id: USER_ID,
      target_initiation_id: INITIATION_ID,
      silent_window_seconds: 600,
    });
    expect(state.rpcArgs).not.toHaveProperty("confirmation");
    expect(response.cookies.get("atum_claim_binding")?.value).toBe("");
    expect(response.cookies.get("atum_link_initiation")?.value).toBe("");
    const handoff = response.cookies.get("atum_claim_return");
    expect(openClaimReturnHandoff(
      handoff?.value,
      decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!,
    )).toMatchObject({ claim_id: CLAIM_ID, user_id: USER_ID, csrf });
  });

  it("falls back without touching claim authority when initiation is absent or malformed", async () => {
    state.initiationCookie = undefined;
    expect(await (await POST(request())).json()).toEqual({ status: "not_eligible" });
    state.initiationCookie = "tampered";
    const malformed = await POST(request());
    expect(malformed.status).toBe(409);
    expect(malformed.cookies.get("atum_link_initiation")?.value).toBe("");
    expect(malformed.cookies.get("atum_link_initiation_present")?.value).toBe("");
    expect(state.rpcName).toBeNull();
  });

  it("routes an account mismatch to account-switch recovery", async () => {
    bind(OTHER_USER_ID);
    const response = await POST(request());
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ status: "wrong_account" });
    expect(state.rpcName).toBeNull();
  });

  it("maps a database freshness refusal to explicit-consent fallback", async () => {
    state.rpc = { data: null, error: { message: "link_initiation_not_eligible" } };
    const response = await POST(request());
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ status: "not_eligible" });
    expect(response.cookies.get("atum_claim_binding")).toBeUndefined();
  });

  it("rejects cross-site and invalid-CSRF requests before the database", async () => {
    expect((await POST(request({ origin: "https://evil.test" }))).status).toBe(400);
    expect((await POST(request({ "x-atum-claim-csrf": "x".repeat(43) }))).status).toBe(400);
    expect(state.rpcName).toBeNull();
  });

  it("requires the authenticated initiating account", async () => {
    state.user = null;
    expect((await POST(request())).status).toBe(401);
    expect(state.rpcName).toBeNull();
  });
});
