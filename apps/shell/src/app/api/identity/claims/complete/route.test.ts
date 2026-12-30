// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  user: { id: "50000000-0000-4000-8000-000000000001" } as { id: string } | null,
  cookie: undefined as string | undefined,
  rpc: { data: "https://moon.example.test/atum/linked" as unknown, error: null as { message: string } | null },
  args: null as Record<string, unknown> | null,
}));

vi.mock("server-only", () => ({}));
vi.mock("next/headers", () => ({
  cookies: async () => ({ get: () => state.cookie === undefined ? undefined : { value: state.cookie } }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (_name: string, args: Record<string, unknown>) => {
        state.args = args;
        return state.rpc;
      },
    }),
  }),
}));

import { decodeBindingKey, openClaimReturnHandoff, sealClaimReturnHandoff } from "@/lib/claims";
import { POST } from "./route";

const CLAIM_ID = "50000000-0000-4000-8000-000000000021";
const USER_ID = "50000000-0000-4000-8000-000000000001";
const CSRF = "c".repeat(43);

function bind(overrides: Partial<{
  claim_id: string;
  user_id: string;
  csrf: string;
  consumed: boolean;
  issued_at: number;
}> = {}) {
  const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!;
  state.cookie = sealClaimReturnHandoff({
    claim_id: CLAIM_ID,
    user_id: USER_ID,
    csrf: CSRF,
    consumed: false,
    issued_at: Date.now(),
    ...overrides,
  }, key);
}

function post(overrides: { origin?: string; csrf?: string; body?: unknown } = {}) {
  return new Request("https://atum.example/api/identity/claims/complete", {
    method: "POST",
    headers: {
      origin: overrides.origin ?? "https://atum.example",
      "content-type": "application/json",
      "x-atum-claim-csrf": overrides.csrf ?? CSRF,
    },
    body: JSON.stringify(overrides.body ?? { claim_id: CLAIM_ID }),
  });
}

describe("claim return disclosure", () => {
  beforeEach(() => {
    process.env.ATUM_CLAIM_BINDING_KEY = Buffer.alloc(32, 6).toString("base64url");
    state.user = { id: USER_ID };
    state.rpc = { data: "https://moon.example.test/atum/linked", error: null };
    state.args = null;
    bind();
  });

  it("discloses the live registered URI once with automatic-navigation authority", async () => {
    const response = await POST(post());
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      claim_id: CLAIM_ID,
      status: "redeemed",
      return_uri: "https://moon.example.test/atum/linked",
      auto: true,
    });
    expect(state.args).toEqual({ target_claim_id: CLAIM_ID, target_user_id: USER_ID });
    const key = decodeBindingKey(process.env.ATUM_CLAIM_BINDING_KEY)!;
    expect(openClaimReturnHandoff(response.cookies.get("atum_claim_return")?.value, key))
      .toMatchObject({ claim_id: CLAIM_ID, user_id: USER_ID, consumed: true });
    expect(response.cookies.get("atum_claim_return")?.sameSite).toBe("strict");
  });

  it("keeps a consumed handoff manual-only", async () => {
    bind({ consumed: true });
    const response = await POST(post());
    expect((await response.json()).auto).toBe(false);
    expect(response.cookies.get("atum_claim_return")).toBeUndefined();
  });

  it("rejects cross-site, substituted, stale, CSRF-mismatched, and account-swapped requests", async () => {
    expect((await POST(post({ origin: "https://evil.test" }))).status).toBe(400);
    expect((await POST(post({ body: { claim_id: "50000000-0000-4000-8000-000000000099" } }))).status).toBe(400);
    bind({ issued_at: Date.now() - 11 * 60_000 });
    expect((await POST(post())).status).toBe(400);
    bind();
    expect((await POST(post({ csrf: "x".repeat(43) }))).status).toBe(400);
    bind({ user_id: "50000000-0000-4000-8000-000000000002" });
    expect((await POST(post())).status).toBe(400);
  });

  it("fails closed when the URI is deregistered, malformed, or unavailable", async () => {
    state.rpc = { data: null, error: null };
    expect((await POST(post())).status).toBe(409);
    state.rpc = { data: "https://evil.test/#fragment", error: null };
    expect((await POST(post())).status).toBe(409);
    state.rpc = { data: null, error: { message: "database unavailable" } };
    expect((await POST(post())).status).toBe(409);
  });

  it("requires the original authenticated Atum account", async () => {
    state.user = null;
    expect((await POST(post())).status).toBe(401);
  });
});
