// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  user: { id: "50000000-0000-4000-8000-000000000002" } as { id: string } | null,
  claimCookie: "",
  initiationCookie: "",
  signOut: vi.fn(async () => ({ error: null as Error | null })),
}));

vi.mock("server-only", () => ({}));
vi.mock("next/headers", () => ({
  cookies: async () => ({
    get: (name: string) => {
      const value = name === "atum_claim_binding" ? state.claimCookie : state.initiationCookie;
      return value ? { value } : undefined;
    },
  }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({
    auth: {
      getUser: async () => ({ data: { user: state.user } }),
      signOut: state.signOut,
    },
  }),
}));

import {
  CLAIM_BINDING_COOKIE,
  decodeBindingKey,
  mintCsrfToken,
  openClaimBinding,
  sealClaimBinding,
} from "@/lib/claims";
import { sealLinkInitiationBinding } from "@/lib/link-initiation";
import { POST } from "./route";

const CURRENT_USER_ID = "50000000-0000-4000-8000-000000000002";
const INITIATING_USER_ID = "50000000-0000-4000-8000-000000000001";
const CLAIM_ID = "50000000-0000-4000-8000-000000000021";
let csrf = "";

function request(presentedCsrf = csrf) {
  return new Request("https://atum.example/api/identity/claims/account-switch", {
    method: "POST",
    headers: {
      origin: "https://atum.example",
      "x-atum-claim-csrf": presentedCsrf,
    },
  });
}

function bindClaim(userId: string | null = CURRENT_USER_ID, issuedAt = Date.now()) {
  const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!;
  csrf = mintCsrfToken();
  state.claimCookie = sealClaimBinding({
    claim_id: CLAIM_ID,
    user_id: userId,
    csrf,
    issued_at: issuedAt,
  }, key);
}

describe("claim account switch", () => {
  beforeEach(() => {
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    process.env.ATUM_CLAIM_BINDING_KEY = Buffer.alloc(32, 7).toString("base64url");
    state.user = { id: CURRENT_USER_ID };
    state.signOut.mockReset();
    state.signOut.mockResolvedValue({ error: null });
    bindClaim();
    state.initiationCookie = sealLinkInitiationBinding({
      initiation_id: "60000000-0000-4000-8000-000000000020",
      user_id: INITIATING_USER_ID,
      app_id: "00000000-0000-4000-8000-000000000002",
      issued_at: Date.now(),
    }, decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!);
  });

  it.each([CURRENT_USER_ID, null])(
    "rebinds possession from %s to the sealed initiating account and signs out locally",
    async (boundUserId) => {
      bindClaim(boundUserId);
      const response = await POST(request());
      expect(response.status).toBe(204);
      expect(state.signOut).toHaveBeenCalledWith({ scope: "local" });
      const rebound = openClaimBinding(
        response.cookies.get(CLAIM_BINDING_COOKIE)?.value,
        decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!,
      );
      expect(rebound).toMatchObject({
        claim_id: CLAIM_ID,
        user_id: INITIATING_USER_ID,
        csrf,
      });
      expect(response.cookies.get("atum_link_initiation")).toBeUndefined();
    },
  );

  it("rejects a missing or mismatched possession proof before signing out", async () => {
    expect((await POST(request("x".repeat(43)))).status).toBe(400);
    expect(state.signOut).not.toHaveBeenCalled();
  });

  it("rejects cross-site requests before reading or changing the session", async () => {
    const crossSite = new Request("https://atum.example/api/identity/claims/account-switch", {
      method: "POST",
      headers: {
        origin: "https://attacker.example",
        "x-atum-claim-csrf": csrf,
      },
    });
    expect((await POST(crossSite)).status).toBe(400);
    expect(state.signOut).not.toHaveBeenCalled();
  });

  it("rejects a possession binding owned by an unrelated third account", async () => {
    bindClaim("50000000-0000-4000-8000-000000000003");
    expect((await POST(request())).status).toBe(400);
    expect(state.signOut).not.toHaveBeenCalled();
  });

  it("preserves the original possession deadline instead of refreshing its lifetime", async () => {
    bindClaim(CURRENT_USER_ID, Date.now() - 14 * 60_000);
    const response = await POST(request());
    expect(response.status).toBe(204);
    expect(response.cookies.get(CLAIM_BINDING_COOKIE)?.maxAge).toBeLessThanOrEqual(60);
  });

  it("rejects a switch when the current session already owns the initiation", async () => {
    state.user = { id: INITIATING_USER_ID };
    expect((await POST(request())).status).toBe(400);
    expect(state.signOut).not.toHaveBeenCalled();
  });

  it("does not rebind possession when local sign-out fails", async () => {
    state.signOut.mockResolvedValueOnce({ error: new Error("offline") });
    const response = await POST(request());
    expect(response.status).toBe(503);
    expect(response.cookies.get(CLAIM_BINDING_COOKIE)).toBeUndefined();
  });
});
