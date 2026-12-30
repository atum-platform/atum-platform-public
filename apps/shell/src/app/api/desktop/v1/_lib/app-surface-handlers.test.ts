// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const actorUserId = "44444444-4444-4444-8444-444444444444";

const state = vi.hoisted(() => ({
  registrationAvailable: true,
  registrationError: false,
  removeMoonConnection: false,
  connectionRequired: false,
  connectionAvailable: true,
  linkStateResult: { state: "never_linked" } as { state: string } | { error: string },
  attemptStateResult: { browserStep: "idle" } as { browserStep: string } | { error: string },
  authorizeUrl: "https://moon.example.test/connect" as string | null,
  serviceRoleClient: {} as Record<string, unknown> | null,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-registration", async () => ({
  ...await vi.importActual<typeof import("@/lib/app-registration")>("@/lib/app-registration"),
  resolveAppRegistration: async (slug: string) => {
    if (state.registrationError) return { status: "temporarily_unavailable" };
    if (!state.registrationAvailable) return { status: "feature_unavailable" };
    const fixture = (await import("@/lib/__tests__/registration-fixture")).registrationFixture(slug);
    if (state.removeMoonConnection && slug === "moon" && fixture.status === "ready") {
      return { ...fixture, registration: { ...fixture.registration, connection: null } };
    }
    return fixture;
  },
}));
vi.mock("@/lib/account-membership", () => ({ accountMembershipEnabled: () => false }));
vi.mock("@/lib/account-membership-access", () => ({ accountMembershipAccess: async () => "active" }));
vi.mock("@/lib/supabase/config", () => ({
  getSupabaseConfig: () => ({ url: "https://atum.invalid", anonKey: "anon-key" }),
}));
vi.mock("@supabase/supabase-js", () => ({
  createClient: () => ({
    auth: {
      getUser: async (token: string) => token === "valid-user-token"
        ? {
          data: {
            user: {
              id: actorUserId,
              email: "owner@example.test",
              email_confirmed_at: "2026-08-01T00:00:00Z",
              phone: null,
              phone_confirmed_at: null,
            },
          },
          error: null,
        }
        : { data: { user: null }, error: { code: "bad_jwt", message: "invalid token" } },
    },
  }),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => state.serviceRoleClient }));
vi.mock("@/lib/app-match", () => ({
  registrationAuthorizeUrl: () => state.authorizeUrl,
}));
vi.mock("@/lib/app-link-state", () => ({
  readAppConnectionState: async () => "error" in state.linkStateResult ? state.linkStateResult : {
    ...state.linkStateResult,
    connectionRequired: state.connectionRequired,
    available: state.connectionAvailable,
    readiness: state.linkStateResult.state === "linked" ? "ready" : "not_linked",
  },
}));
vi.mock("@/lib/app-link-attempt-state", () => ({
  readAppLinkAttemptState: async () => state.attemptStateResult,
}));

import { handleAppConnectStatus } from "./app-surface-handlers";
import { bypassesBrowserSession } from "@/middleware";

function request(path: string, init: RequestInit & { bearer?: string | null } = {}) {
  const { bearer = "valid-user-token", ...rest } = init;
  return new Request(`https://atum.test${path}`, {
    ...rest,
    headers: {
      ...(bearer === null ? {} : { authorization: `Bearer ${bearer}` }),
      ...(rest.body === undefined ? {} : { "content-type": "application/json" }),
      ...(rest.headers as Record<string, string> | undefined),
    },
  });
}

beforeEach(() => {
  state.registrationAvailable = true;
  state.registrationError = false;
  state.removeMoonConnection = false;
  process.env.ATUM_LINK_INITIATION_ENABLED = "true";
  process.env.ATUM_CLAIM_REDEMPTION_URL = "https://atum.example/link/claim";
  delete process.env.NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED;
  delete process.env.ATUM_ANDY_CANARY_USER_IDS;
  state.connectionRequired = false;
  state.connectionAvailable = true;
  state.linkStateResult = { state: "never_linked" };
  state.attemptStateResult = { browserStep: "idle" };
  state.authorizeUrl = "https://moon.example.test/connect";
  // No `atum.apps` row: the identity lookup falls back to the bundled entries, as for the legacy apps.
  state.serviceRoleClient = { schema: () => ({ from: () => {
    const query = { select: () => query, eq: () => query, maybeSingle: async () => ({ data: null, error: null }) };
    return query;
  } }) };
});

describe("desktop app connect status", () => {
  it("keeps the connect status route out of browser-session middleware and returns JSON 401 without a token", async () => {
    expect(bypassesBrowserSession("/api/desktop/v1/apps/moon/connect/status")).toBe(true);
    const response = await handleAppConnectStatus(request("/x", { bearer: null, headers: { "x-request-id": "req_desktop_1" } }), "moon");
    expect(response.status).toBe(401);
    expect(response.headers.get("content-type")).toBe("application/json; charset=utf-8");
    expect(response.headers.get("cache-control")).toBe("no-store, max-age=0");
    expect(await response.json()).toMatchObject({ error: { code: "unauthorized", request_id: "req_desktop_1" } });
  });

  it("refuses unknown apps and fails closed when the service role client is unavailable", async () => {
    expect((await handleAppConnectStatus(request("/x"), "nope")).status).toBe(404);
    state.serviceRoleClient = null;
    expect((await handleAppConnectStatus(request("/x"), "moon")).status).toBe(503);
  });

  it.each(["never_linked", "linked", "unlinked"])(
    "returns only the authoritative %s lifecycle state",
    async (linkState) => {
      state.linkStateResult = { state: linkState };
      const response = await handleAppConnectStatus(request("/x"), "moon");
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({
        status: linkState,
        browser_step: "idle",
        connection_required: false,
        available: true,
        connect_available: true,
        readiness: linkState === "linked" ? "ready" : "not_linked",
      });
    },
  );

  it("reports an expired unconsumed initiation as an incomplete browser step", async () => {
    state.linkStateResult = { state: "unlinked" };
    state.attemptStateResult = { browserStep: "incomplete" };
    expect(await (await handleAppConnectStatus(request("/x"), "moon")).json()).toEqual({
      status: "unlinked",
      browser_step: "incomplete",
      connection_required: false,
      available: true,
      connect_available: true,
      readiness: "not_linked",
    });
  });

  it("fails closed instead of collapsing unavailable attempt or lifecycle state", async () => {
    state.attemptStateResult = { error: "attempt_state_unavailable" };
    expect((await handleAppConnectStatus(request("/x"), "moon")).status).toBe(503);
    state.attemptStateResult = { browserStep: "idle" };
    state.linkStateResult = { error: "link_state_unavailable" };
    expect((await handleAppConnectStatus(request("/x"), "moon")).status).toBe(503);
    state.linkStateResult = { error: "membership_inactive" };
    expect((await handleAppConnectStatus(request("/x"), "moon")).status).toBe(403);
  });

  it("keeps connect_available false without initiation binding and marks unapproved apps unavailable", async () => {
    delete process.env.ATUM_LINK_INITIATION_ENABLED;
    expect((await (await handleAppConnectStatus(request("/x"), "moon")).json()).connect_available).toBe(false);
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    state.registrationAvailable = false;
    expect((await (await handleAppConnectStatus(request("/x"), "andy")).json()).available).toBe(false);
    state.registrationAvailable = true;
    expect((await (await handleAppConnectStatus(request("/x"), " MOON ")).json()).connect_available).toBe(true);
  });

  it("uses the same public status for the existing Andy cohort", async () => {
    process.env.NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED = "true";
    process.env.ATUM_ANDY_CANARY_USER_IDS = actorUserId;
    expect((await (await handleAppConnectStatus(request("/x"), "andy")).json()).available).toBe(true);
  });

  it("pre-checks the slug by identity: 503 on a failed read, and a database-only app is known (plan 2.6, B4)", async () => {
    const river = { id: "13800000-0000-4000-8000-0000000000aa", slug: "river", status: "disabled", active_version_id: null };
    const tableState = { error: null as unknown };
    state.serviceRoleClient = { schema: () => ({ from: () => {
      const filters: Record<string, unknown> = {};
      const query = { select: () => query, eq: (column: string, value: unknown) => { filters[column] = value; return query; },
        maybeSingle: async () => tableState.error ? { data: null, error: tableState.error }
          : { data: filters.slug === "river" ? river : null, error: null } };
      return query;
    } }) };
    tableState.error = { message: "private" };
    expect((await handleAppConnectStatus(request("/x"), "moon")).status).toBe(503);
    tableState.error = null;
    // Unknown to the database and the bundle.
    expect((await handleAppConnectStatus(request("/x"), "nowhere")).status).toBe(404);
    // The inactive owner read can report a settled link but cannot authorize a connection.
    state.linkStateResult = { state: "linked" };
    const inactive = await handleAppConnectStatus(request("/x"), "river");
    expect(inactive.status).toBe(200);
    expect(await inactive.json()).toMatchObject({ status: "linked", available: false, connect_available: false });
    // An actual owner-read failure must stay distinct from never_linked.
    state.linkStateResult = { error: "link_state_unavailable" };
    expect((await handleAppConnectStatus(request("/x"), "river")).status).toBe(503);
    // When the app remains active but the version cannot be served, show the existing link.
    Object.assign(river, { status: "active", active_version_id: "13800000-0000-4000-8000-0000000000ab" });
    state.registrationAvailable = false;
    state.linkStateResult = { state: "linked" };
    const linked = await handleAppConnectStatus(request("/x"), "river");
    expect(linked.status).toBe(200);
    expect(await linked.json()).toMatchObject({ status: "linked", available: false, connect_available: false });
    // ...and with no link there is nothing to show.
    state.linkStateResult = { state: "never_linked" };
    expect((await handleAppConnectStatus(request("/x"), "river")).status).toBe(404);
  });

  it("resolves before admitting version-sensitive reads and preserves linked visibility when connection is removed (P1-4, P2 G7)", async () => {
    // Active app without connection (ben) when DB version is unavailable -> 404 (never peeks at unpinned staged).
    state.registrationAvailable = false;
    expect((await handleAppConnectStatus(request("/x"), "ben")).status).toBe(404);

    // Selected successor removes connection on moon: never_linked gets 404, existing linked member gets 200 with connect_available: false.
    state.registrationAvailable = true;
    state.removeMoonConnection = true;
    state.linkStateResult = { state: "never_linked" };
    expect((await handleAppConnectStatus(request("/x"), "moon")).status).toBe(404);

    state.linkStateResult = { state: "linked" };
    const linkedResponse = await handleAppConnectStatus(request("/x"), "moon");
    expect(linkedResponse.status).toBe(200);
    expect(await linkedResponse.json()).toMatchObject({
      status: "linked",
      connect_available: false,
      browser_step: "idle",
    });
  });
});
