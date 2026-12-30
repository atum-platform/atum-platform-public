// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

const USER_ID = "50000000-0000-4000-8000-000000000001";
const MOON_APP_ID = "00000000-0000-4000-8000-000000000002";
const state = vi.hoisted(() => ({
  authAvailable: true,
  serviceAvailable: true,
  user: { id: "50000000-0000-4000-8000-000000000001" } as { id: string } | null,
  getUser: vi.fn(),
  rpc: vi.fn(),
  removeMoonConnection: false,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-registration", async () => ({
  ...await vi.importActual<typeof import("@/lib/app-registration")>("@/lib/app-registration"),
  resolveAppRegistration: async (slug: string) => {
    const fixture = (await import("@/lib/__tests__/registration-fixture")).registrationFixture(slug);
    if (state.removeMoonConnection && slug === "moon" && fixture.status === "ready") {
      return { ...fixture, registration: { ...fixture.registration, connection: null } };
    }
    return fixture;
  },
}));
vi.mock("@/lib/supabase/config", () => ({
  getSupabaseConfig: () => ({ url: "https://supabase.test", anonKey: "test-anon" }),
}));
vi.mock("@supabase/ssr", () => ({
  createServerClient: () => ({ auth: { getUser: async () => ({ data: { user: null } }) } }),
}));
vi.mock("@/lib/desktop-http", () => ({
  authorizeDesktop: async (request: Request) => request.headers.get('authorization') === 'Bearer verified'
    ? { userId: '50000000-0000-4000-8000-000000000002' }
    : { response: Response.json({ error: { code: 'unauthorized' } }, { status: 401 }) },
  desktopJson: (body: unknown) => Response.json(body, { headers: { 'cache-control': 'no-store' } }),
  desktopError: (_request: Request, code: string) => Response.json({ error: { code } }, { status: code === 'forbidden' ? 403 : 503 }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => state.authAvailable
    ? { auth: { getUser: state.getUser } }
    : null,
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => state.serviceAvailable
    ? { schema: () => ({ rpc: state.rpc, from: () => {
      // No `atum.apps` row: the identity lookup falls back to the bundled entries.
      const query = { select: () => query, eq: () => query, maybeSingle: async () => ({ data: null, error: null }) };
      return query;
    } }) }
    : null,
}));

import { POST } from "./route";
import { middleware } from "@/middleware";

function request(origin: string | null = "https://atum.example", body?: unknown) {
  const headers = new Headers();
  if (origin !== null) headers.set("origin", origin);
  if (body !== undefined) headers.set("content-type", "application/json");
  return new Request("https://atum.example/api/identity/apps/moon/disconnect", {
    method: "POST",
    headers,
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

function context(app = "moon") {
  return { params: Promise.resolve({ app }) };
}

describe("member app disconnect", () => {
  beforeEach(() => {
    process.env.ATUM_MOON_MATCH_ENABLED = "true";
    process.env.ATUM_MOON_MATCH_COHORT_USER_IDS = USER_ID;
    state.authAvailable = true;
    state.serviceAvailable = true;
    state.user = { id: USER_ID };
    state.removeMoonConnection = false;
    state.getUser.mockReset().mockImplementation(async () => ({ data: { user: state.user } }));
    state.rpc.mockReset().mockResolvedValue({ data: { state: "unlinked" }, error: null });
  });

  afterEach(() => {
    delete process.env.ATUM_MOON_MATCH_ENABLED;
    delete process.env.ATUM_MOON_MATCH_COHORT_USER_IDS;
  });

  it('uses the verified Desktop token subject even when another browser user is signed in', async () => {
    const incoming = new NextRequest('https://atum.example/api/identity/apps/moon/disconnect', {
      method: 'POST', headers: { authorization: 'Bearer verified' },
    });
    const boundary = await middleware(incoming);
    expect(boundary.headers.get('location')).toBeNull();
    expect(boundary.headers.get('x-middleware-next')).toBe('1');
    expect((await POST(incoming, context())).status).toBe(200);
    expect(state.getUser).not.toHaveBeenCalled();
    expect(state.rpc).toHaveBeenCalledWith('member_disconnect_app_account', {
      target_user_id: '50000000-0000-4000-8000-000000000002', target_app_id: MOON_APP_ID,
    });
  });

  it('never falls back to cookies after a rejected Desktop token', async () => {
    const incoming = new NextRequest('https://atum.example/api/identity/apps/moon/disconnect', {
      method: 'POST', headers: { authorization: 'Bearer rejected' },
    });
    expect((await middleware(incoming)).headers.get('x-middleware-next')).toBe('1');
    expect((await POST(incoming, context())).status).toBe(401);
    expect(state.getUser).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("binds the disconnect to the authenticated member and allowlisted app", async () => {
    const response = await POST(request("https://atum.example", {
      target_user_id: "50000000-0000-4000-8000-000000000099",
      target_app_id: "50000000-0000-4000-8000-000000000098",
      reason: "client_chosen",
      link_epoch: 999,
    }), context());
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(await response.json()).toEqual({ state: "unlinked" });
    expect(state.rpc).toHaveBeenCalledWith("member_disconnect_app_account", {
      target_user_id: USER_ID,
      target_app_id: MOON_APP_ID,
    });
  });

  it("returns the sanitized idempotent never-linked state", async () => {
    state.rpc.mockResolvedValue({
      data: {
        state: "never_linked",
        pairwise_subject: `ps_${"a".repeat(43)}`,
        link_epoch: 9,
      },
      error: null,
    });
    expect(await (await POST(request(), context())).json()).toEqual({ state: "never_linked" });
  });

  it.each([null, "https://evil.test"])(
    "rejects a non-same-origin mutation before reading identity or authority (%s)",
    async (origin) => {
      const response = await POST(request(origin), context());
      expect(response.status).toBe(403);
      expect(await response.json()).toEqual({ error: "invalid_request" });
      expect(state.getUser).not.toHaveBeenCalled();
      expect(state.rpc).not.toHaveBeenCalled();
    },
  );

  it("requires a server-confirmed authenticated user", async () => {
    state.user = null;
    const response = await POST(request(), context());
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual({ error: "unauthorized" });
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("conceals unknown apps but permits owner withdrawal for Moon and Andy outside rollout", async () => {
    expect((await POST(request(), context("constructor"))).status).toBe(404);
    expect(state.rpc).not.toHaveBeenCalled();
    process.env.ATUM_MOON_MATCH_COHORT_USER_IDS = "50000000-0000-4000-8000-000000000002";
    expect((await POST(request(), context())).status).toBe(200);
    expect((await POST(request(), context("andy"))).status).toBe(200);
  });

  it("maps inactive membership but hides every other database reason", async () => {
    state.rpc.mockResolvedValue({
      data: { state: "unavailable", reason: "membership_inactive" },
      error: null,
    });
    const inactive = await POST(request(), context());
    expect(inactive.status).toBe(403);
    expect(await inactive.json()).toEqual({ error: "membership_inactive" });

    state.rpc.mockResolvedValue({
      data: { state: "unavailable", reason: "multiple_authoritative_links" },
      error: null,
    });
    const unavailable = await POST(request(), context());
    expect(unavailable.status).toBe(503);
    expect(await unavailable.json()).toEqual({ error: "temporarily_unavailable" });
  });

  it("allows an existing linked member to withdraw after a successor removes connection, while concealing never_linked (P1-4, G7)", async () => {
    state.removeMoonConnection = true;
    state.rpc.mockImplementation(async (name: string) => {
      if (name === "app_link_state") return { data: { state: "linked" }, error: null };
      if (name === "member_disconnect_app_account") return { data: { state: "unlinked" }, error: null };
      return { data: null, error: { message: "unexpected" } };
    });
    const withdraw = await POST(request(), context("moon"));
    expect(withdraw.status).toBe(200);
    expect(await withdraw.json()).toEqual({ state: "unlinked" });
    expect(state.rpc).toHaveBeenCalledWith("member_disconnect_app_account", {
      target_user_id: USER_ID,
      target_app_id: MOON_APP_ID,
    });

    // If the member was never linked and connection is null, return 404 without calling disconnect.
    state.rpc.mockReset().mockResolvedValue({ data: { state: "never_linked" }, error: null });
    const neverLinked = await POST(request(), context("moon"));
    expect(neverLinked.status).toBe(404);
    expect(state.rpc).not.toHaveBeenCalledWith("member_disconnect_app_account", expect.anything());
  });

  it("fails closed on malformed RPC data, thrown calls, or missing configuration", async () => {
    state.rpc.mockResolvedValue({ data: { state: "linked" }, error: null });
    expect((await POST(request(), context())).status).toBe(503);
    state.rpc.mockRejectedValue(new Error("offline"));
    expect((await POST(request(), context())).status).toBe(503);
    state.serviceAvailable = false;
    expect((await POST(request(), context())).status).toBe(503);
    state.serviceAvailable = true;
    state.authAvailable = false;
    expect((await POST(request(), context())).status).toBe(503);
  });
});
