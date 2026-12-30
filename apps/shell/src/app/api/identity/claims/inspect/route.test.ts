// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  rpc: { data: null as unknown, error: null as { message: string } | null },
  user: null as { id: string } | null,
  authError: null as { name?: string; message?: string } | null,
  authRejects: false,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({ schema: () => ({ rpc: async () => state.rpc }) }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => {
    if (state.authRejects) throw new Error("auth transport failed");
    return { data: { user: state.user }, error: state.authError };
  } } }),
}));

import { CLAIM_BINDING_COOKIE, CLAIM_PROFILE, decodeBindingKey, openClaimBinding } from "@/lib/claims";
import { POST } from "./route";

const TOKEN = "T".repeat(43);
const CLAIM_ID = "50000000-0000-4000-8000-000000000021";

function post(body: unknown, headers: Record<string, string> = {}) {
  return new Request("https://atum.example/api/identity/claims/inspect", {
    method: "POST",
    headers: { origin: "https://atum.example", "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
  });
}

describe("claim.inspect", () => {
  beforeEach(() => {
    process.env.ATUM_CLAIM_BINDING_KEY = Buffer.alloc(32, 3).toString("base64url");
    state.rpc = {
      data: {
        claim_id: CLAIM_ID,
        expires_at: "2026-08-18T00:10:00.000Z",
        app_slug: "moon",
        app_display_name: "Moon",
      },
      error: null,
    };
    state.user = null;
    state.authError = null;
    state.authRejects = false;
  });

  it("returns server-owned registry metadata for a live pending claim", async () => {
    const response = await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }));
    expect(response.status).toBe(200);
    expect(response.headers.get("referrer-policy")).toBe("no-referrer");
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(await response.json()).toEqual({
      profile: CLAIM_PROFILE,
      claim_id: CLAIM_ID,
      status: "pending",
      expires_at: "2026-08-18T00:10:00.000Z",
      app: { slug: "moon", display_name: "Moon" },
    });
  });

  it("establishes an HttpOnly SameSite=Lax possession binding for the exact claim", async () => {
    const response = await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }));
    const cookie = response.cookies.get(CLAIM_BINDING_COOKIE);
    expect(cookie?.httpOnly).toBe(true);
    expect(cookie?.sameSite).toBe("lax");
    const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY);
    const binding = openClaimBinding(cookie?.value, key!);
    expect(binding?.claim_id).toBe(CLAIM_ID);
    expect(binding?.user_id).toBeNull();
    expect(binding?.csrf).toBe(response.headers.get("x-atum-claim-csrf"));
  });

  it("locks the binding to the account already signed in at inspection", async () => {
    state.user = { id: "50000000-0000-4000-8000-000000000001" };
    const response = await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }));
    const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY);
    const binding = openClaimBinding(response.cookies.get(CLAIM_BINDING_COOKIE)?.value, key!);
    expect(binding?.user_id).toBe(state.user.id);
  });

  it("keeps a missing session anonymous but fails retryably when auth cannot establish session state", async () => {
    state.authError = { name: "AuthSessionMissingError", message: "Auth session missing!" };
    const anonymous = await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }));
    expect(anonymous.status).toBe(200);

    state.authError = { name: "AuthRetryableFetchError", message: "network unavailable" };
    const unavailable = await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }));
    expect(unavailable.status).toBe(503);
    expect(unavailable.cookies.get(CLAIM_BINDING_COOKIE)).toBeUndefined();

    state.authError = null;
    state.authRejects = true;
    expect((await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }))).status).toBe(503);
  });

  it("never echoes the raw claim token back to the browser", async () => {
    const response = await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }));
    const serialized = `${JSON.stringify(await response.json())}${response.cookies.get(CLAIM_BINDING_COOKIE)?.value}`;
    expect(serialized).not.toContain(TOKEN);
  });

  it("collapses unknown, terminal, and malformed tokens into one response class", async () => {
    state.rpc = { data: null, error: null };
    const unknown = await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }));
    const malformed = await POST(post({ profile: CLAIM_PROFILE, claim_token: "nope" }));
    expect(unknown.status).toBe(404);
    expect(malformed.status).toBe(404);
    expect((await unknown.json()).error).toBe("claim_not_found");
    expect((await malformed.json()).error).toBe("claim_not_found");
  });

  it("sets no binding when nothing resolved", async () => {
    state.rpc = { data: null, error: null };
    const response = await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }));
    expect(response.cookies.get(CLAIM_BINDING_COOKIE)).toBeUndefined();
  });

  it("refuses a cross-site exchange", async () => {
    const response = await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }, { origin: "https://evil.test" }));
    expect(response.status).toBe(404);
    expect(response.cookies.get(CLAIM_BINDING_COOKIE)).toBeUndefined();
  });

  it("rejects a foreign profile with the explicit upgrade code", async () => {
    const response = await POST(post({ profile: "atum.claims/2", claim_token: TOKEN }));
    expect(response.status).toBe(426);
  });

  it("fails closed without a binding key rather than exchanging unbound", async () => {
    delete process.env.ATUM_CLAIM_BINDING_KEY;
    expect((await POST(post({ profile: CLAIM_PROFILE, claim_token: TOKEN }))).status).toBe(503);
  });
});
