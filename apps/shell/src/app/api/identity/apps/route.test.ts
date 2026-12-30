// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const COOKIE_USER_ID = "50000000-0000-4000-8000-000000000001";
const DESKTOP_USER_ID = "50000000-0000-4000-8000-000000000002";
const MOON_APP_ID = "00000000-0000-4000-8000-000000000002";
const RAW_TOKEN = "desktop-secret-token";
const state = vi.hoisted(() => ({
  authAvailable: true,
  serviceAvailable: true,
  cookieUser: { id: "50000000-0000-4000-8000-000000000001" } as { id: string } | null,
  cookieGetUser: vi.fn(),
  authorizeDesktop: vi.fn(),
  desktopError: vi.fn(),
  desktopAuthorization: {
    userId: "50000000-0000-4000-8000-000000000002",
    token: "desktop-secret-token",
    identity: { email: null, email_confirmed_at: null, phone: null, phone_confirmed_at: null },
  } as Record<string, unknown>,
  serviceFactory: vi.fn(),
  rpc: vi.fn(),
  removeMoonConnection: false,
  unavailableSlugs: new Set<string>(),
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-registration", async () => ({
  ...await vi.importActual<typeof import("@/lib/app-registration")>("@/lib/app-registration"),
  resolveAppRegistration: async (slug: string) => {
    if (state.unavailableSlugs.has(slug)) {
      return { status: "feature_unavailable" as const };
    }
    const fixture = (await import("@/lib/__tests__/registration-fixture")).registrationFixture(slug);
    if (state.removeMoonConnection && slug === "moon" && fixture.status === "ready") {
      return { ...fixture, registration: { ...fixture.registration, connection: null } };
    }
    return fixture;
  },
}));
vi.mock("@/lib/desktop-http", () => ({
  authorizeDesktop: state.authorizeDesktop.mockImplementation(async () => state.desktopAuthorization),
  desktopError: state.desktopError.mockImplementation((_request: Request, code: string) => {
    const status = code === "not_found" ? 404
      : code === "forbidden" ? 403
        : code === "internal_error" ? 500 : 503;
    return Response.json({
      error: {
        code,
        message_key: `messaging.error.${code}`,
        retryable: code === "temporarily_unavailable",
        request_id: "req_test",
      },
    }, { status, headers: { "cache-control": "no-store, max-age=0" } });
  }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => state.authAvailable
    ? { auth: { getUser: state.cookieGetUser.mockImplementation(async () => ({ data: { user: state.cookieUser } })) } }
    : null,
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: state.serviceFactory.mockImplementation(() => state.serviceAvailable
    ? { schema: () => ({ rpc: state.rpc, from: () => ({
      select: () => ({ in: async (_column: string, ids: string[]) => ({
        data: appRegistrations().filter(entry => ids.includes(entry.appId))
          .map(entry => ({ id: entry.appId, slug: entry.specialist.id, display_name: entry.specialist.name })),
        error: null,
      }) }),
    }) }) }
    : null),
}));

import { appRegistrations } from "@/lib/app-registration";
import { GET } from "./route";

/** The bundled entries with a connection lane: what the mode `off` listing makes connectable. */
const connectableApps = () => appRegistrations().filter(app => app.connection !== null)
  .map(app => ({ slug: app.specialist.id, appId: app.appId, displayName: app.specialist.name }));

function request(authorization?: string) {
  const headers = new Headers();
  if (authorization !== undefined) headers.set("authorization", authorization);
  return new Request("https://atum.example/api/identity/apps", { headers });
}

describe("member app inventory", () => {
  beforeEach(() => {
    process.env.ATUM_MOON_MATCH_ENABLED = "true";
    process.env.ATUM_MOON_MATCH_COHORT_USER_IDS = `${COOKIE_USER_ID},${DESKTOP_USER_ID}`;
    state.authAvailable = true;
    state.serviceAvailable = true;
    state.cookieUser = { id: COOKIE_USER_ID };
    state.desktopAuthorization = {
      userId: DESKTOP_USER_ID,
      token: RAW_TOKEN,
      identity: { email: null, email_confirmed_at: null, phone: null, phone_confirmed_at: null },
    };
    state.cookieGetUser.mockClear();
    state.authorizeDesktop.mockClear();
    state.desktopError.mockClear();
    state.serviceFactory.mockClear();
    state.removeMoonConnection = false;
    state.unavailableSlugs = new Set<string>();
    state.rpc.mockReset().mockResolvedValue({ data: connectableApps().map(app => ({
      app_id: app.appId, state: "linked",
    })), error: null });
  });

  afterEach(() => {
    delete process.env.ATUM_MOON_MATCH_ENABLED;
    delete process.env.ATUM_MOON_MATCH_COHORT_USER_IDS;
  });

  it.each(["never_linked", "linked", "unlinked"] as const)(
    "returns only public connection states to the authenticated browser owner",
    async (linkState) => {
      state.rpc.mockResolvedValue({ data: connectableApps().map(app => ({
        app_id: app.appId, state: linkState, pairwise_subject: "private", link_epoch: 7,
      })), error: null });
      const response = await GET(request());
      expect(response.status).toBe(200);
      expect(response.headers.get("cache-control")).toBe("private, no-store");
      expect(response.headers.get("content-type")).toContain("application/json");
      // Registration can grow; every entry must expose only public fields and
      // resolve its state for the authenticated owner, never another account.
      expect(await response.json()).toEqual(connectableApps().map(app => ({
        app_id: app.slug, display_name: app.displayName, state: linkState,
      })));
      expect(state.rpc).toHaveBeenCalledWith("app_owner_link_states", { target_user_id: COOKIE_USER_ID });
    },
  );

  it("uses the verified desktop subject and never falls back to a valid cookie", async () => {
    const response = await GET(request(`Bearer ${RAW_TOKEN}`));
    expect(response.status).toBe(200);
    expect(state.authorizeDesktop).toHaveBeenCalledOnce();
    expect(state.authorizeDesktop).toHaveBeenCalledWith(expect.any(Request));
    expect(state.cookieGetUser).not.toHaveBeenCalled();
    expect(state.rpc).toHaveBeenCalledWith("app_owner_link_states", { target_user_id: DESKTOP_USER_ID });
    await expect(response.json()).resolves.toEqual(connectableApps().map(app => ({
      app_id: app.slug, display_name: app.displayName, state: "linked",
    })));
    expect(state.rpc).toHaveBeenCalledOnce();
  });

  it.each(["Basic credentials", "", "Bearer malformed token"])(
    "keeps a present malformed Authorization value in the desktop lane: %j",
    async (authorization) => {
      state.desktopAuthorization = {
        response: Response.json({
          error: {
            code: "unauthorized",
            message_key: "messaging.error.unauthorized",
            retryable: false,
            request_id: "req_test",
          },
        }, { status: 401, headers: { "cache-control": "no-store, max-age=0" } }),
      };
      const response = await GET(request(authorization));
      expect(response.status).toBe(401);
      expect(state.cookieGetUser).not.toHaveBeenCalled();
      expect(state.serviceFactory).not.toHaveBeenCalled();
      expect(state.rpc).not.toHaveBeenCalled();
      await expect(response.json()).resolves.toMatchObject({ error: { code: "unauthorized" } });
    },
  );

  it("returns structured desktop auth unavailability without querying service data", async () => {
    state.desktopAuthorization = {
      response: Response.json({
        error: {
          code: "auth_unavailable",
          message_key: "messaging.error.auth_unavailable",
          retryable: true,
          request_id: "req_test",
        },
      }, { status: 503 }),
    };
    const response = await GET(request(`Bearer ${RAW_TOKEN}`));
    expect(response.status).toBe(503);
    expect(state.serviceFactory).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("requires a server-confirmed authenticated cookie user when Authorization is absent", async () => {
    state.cookieUser = null;
    const response = await GET(request());
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual({ error: "unauthorized" });
    expect(state.authorizeDesktop).not.toHaveBeenCalled();
    expect(state.serviceFactory).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("lets an owner inspect existing connections after a matching cohort is removed", async () => {
    process.env.ATUM_MOON_MATCH_COHORT_USER_IDS = COOKIE_USER_ID;
    const response = await GET(request(`Bearer ${RAW_TOKEN}`));
    expect(response.status).toBe(200);
    expect(state.cookieGetUser).not.toHaveBeenCalled();
    expect(state.rpc).toHaveBeenCalledWith("app_owner_link_states", { target_user_id: DESKTOP_USER_ID });
  });

  it("uses desktop envelopes for all Bearer post-auth failures", async () => {
    state.serviceAvailable = false;
    const unavailable = await GET(request(`Bearer ${RAW_TOKEN}`));
    expect(unavailable.status).toBe(503);
    await expect(unavailable.json()).resolves.toMatchObject({
      error: { code: "temporarily_unavailable" },
    });

    state.serviceAvailable = true;
    state.rpc.mockResolvedValue({
      data: { state: "unavailable", reason: "membership_inactive" },
      error: null,
    });
    const inactive = await GET(request(`Bearer ${RAW_TOKEN}`));
    expect(inactive.status).toBe(403);
    await expect(inactive.json()).resolves.toMatchObject({ error: { code: "forbidden" } });

    state.rpc.mockResolvedValue({
      data: { state: "unavailable", reason: "identity_inconsistent" },
      error: null,
    });
    const inconsistent = await GET(request(`Bearer ${RAW_TOKEN}`));
    expect(inconsistent.status).toBe(503);
    await expect(inconsistent.json()).resolves.toMatchObject({
      error: { code: "temporarily_unavailable" },
    });
    expect(state.cookieGetUser).not.toHaveBeenCalled();
  });

  it("turns an unexpected Bearer-lane exception into structured internal_error only", async () => {
    state.serviceFactory.mockImplementationOnce(() => {
      throw new Error("alignment detail must not escape");
    });
    const response = await GET(request(`Bearer ${RAW_TOKEN}`));
    expect(response.status).toBe(500);
    await expect(response.json()).resolves.toEqual({
      error: {
        code: "internal_error",
        message_key: "messaging.error.internal_error",
        retryable: false,
        request_id: "req_test",
      },
    });
  });

  it("preserves the cookie lane's existing unexpected-exception boundary", async () => {
    state.serviceFactory.mockImplementationOnce(() => {
      throw new Error("existing cookie error boundary");
    });
    await expect(GET(request())).rejects.toThrow("existing cookie error boundary");
  });

  it("keeps inactive membership distinct without leaking other authority reasons", async () => {
    state.rpc.mockResolvedValue({
      data: { state: "unavailable", reason: "membership_inactive" },
      error: null,
    });
    expect(await (await GET(request())).json()).toEqual({ error: "membership_inactive" });

    state.rpc.mockResolvedValue({
      data: { state: "unavailable", reason: "identity_inconsistent" },
      error: null,
    });
    const response = await GET(request());
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
  });

  it("keeps an existing linked app visible even after a successor sets connection: null (P1-4, G7)", async () => {
    state.removeMoonConnection = true;
    state.rpc.mockResolvedValue({ data: [{ app_id: MOON_APP_ID, state: "linked" }], error: null });
    const linkedResponse = await GET(request());
    expect(linkedResponse.status).toBe(200);
    const linkedBody = await linkedResponse.json();
    expect(linkedBody).toContainEqual({ app_id: "moon", display_name: "Moon", state: "linked" });

    // When the member is never_linked and the selected successor has connection: null, omit moon.
    state.rpc.mockResolvedValue({ data: [], error: null });
    const unlinkedResponse = await GET(request());
    expect(unlinkedResponse.status).toBe(200);
    const unlinkedBody = await unlinkedResponse.json();
    expect(unlinkedBody.some((item: { app_id: string }) => item.app_id === "moon")).toBe(false);
  });

  it("includes a disabled link and omits its installation after unlink", async () => {
    state.unavailableSlugs = new Set(["moon"]);
    for (const link of ["linked", "unlinked"]) {
      state.rpc.mockResolvedValue({ data: [{ app_id: MOON_APP_ID, state: link }], error: null });
      const response = await GET(request());
      expect(response.status).toBe(200);
      expect((await response.json()).some((item: { app_id: string }) => item.app_id === "moon")).toBe(link === "linked");
    }
    state.rpc.mockResolvedValue({ data: null, error: { message: "db outage" } });
    expect((await GET(request())).status).toBe(503);
  });

  it("fails closed when either cookie auth or service data authority is unavailable", async () => {
    state.serviceAvailable = false;
    expect((await GET(request())).status).toBe(503);
    state.serviceAvailable = true;
    state.authAvailable = false;
    expect((await GET(request())).status).toBe(503);
  });
});
