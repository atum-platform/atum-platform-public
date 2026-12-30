// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

const state = vi.hoisted(() => ({
  rpc: { data: null as unknown, error: null as { message: string } | null },
  calls: 0,
  args: null as unknown,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-registration", async () => ({
  ...await vi.importActual<typeof import("@/lib/app-registration")>("@/lib/app-registration"),
  resolveAppRegistration: async (slug: string) => (await import("@/lib/__tests__/registration-fixture")).registrationFixture(slug),
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({ schema: () => ({ rpc: async (_name: string, args: unknown) => {
    state.calls += 1;
    state.args = args;
    return state.rpc;
  } }) }),
}));

import { LINK_INITIATION_COOKIE, openLinkInitiationBinding } from "@/lib/link-initiation";
import { GET } from "./route";

const TICKET = "T".repeat(43);
const ATTEMPT = "A".repeat(43);
const USER_ID = "60000000-0000-4000-8000-000000000001";
const APP_ID = "00000000-0000-4000-8000-000000000002";

describe("Atum app-link start bounce", () => {
  beforeEach(() => {
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    process.env.ATUM_CLAIM_BINDING_KEY = Buffer.alloc(32, 9).toString("base64url");
    state.calls = 0;
    state.args = null;
    state.rpc = { data: {
      initiation_id: "60000000-0000-4000-8000-000000000020",
      user_id: USER_ID,
      app_id: APP_ID,
      app_slug: "moon",
    }, error: null };
  });
  afterEach(() => {
    delete process.env.ATUM_LINK_INITIATION_ENABLED;
    delete process.env.ATUM_CLAIM_BINDING_KEY;
    vi.unstubAllEnvs();
  });

  it("consumes the ticket, seals identity, then 303s to a clean Moon URL", async () => {
    const response = await GET(new NextRequest(`https://atum.example/link/start?t=${TICKET}&a=${ATTEMPT}`));
    expect(response.status).toBe(303);
    expect(response.headers.get("location")).toBe(`https://moon.atumplatform.com/atum/lien-ket?attempt=${ATTEMPT}`);
    expect(response.headers.get("location")).not.toContain(TICKET);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const cookie = response.cookies.get(LINK_INITIATION_COOKIE);
    expect(cookie?.httpOnly).toBe(true);
    expect(cookie?.sameSite).toBe("lax");
    expect(openLinkInitiationBinding(
      cookie?.value,
      Buffer.from(process.env.ATUM_CLAIM_BINDING_KEY!, "base64url"),
    )).toMatchObject({ user_id: USER_ID, app_id: APP_ID });
  });

  it("binds Andy to its own approved authorization endpoint", async () => {
    state.rpc.data = { initiation_id: "60000000-0000-4000-8000-000000000020", user_id: USER_ID,
      app_id: "00000000-0000-4000-8000-000000000003", app_slug: "andy" };
    const response = await GET(new NextRequest(`https://atum.example/link/start?t=${TICKET}&a=${ATTEMPT}`));
    expect(response.status).toBe(303);
    expect(response.headers.get("location")).toBe(`https://andy.atumplatform.com/atum/connect?attempt=${ATTEMPT}`);
  });

  it("binds Matrix tickets without granting authority to a browser cookie", async () => {
    vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "true");
    vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED", "true");
    state.rpc.data = { initiation_id: "60000000-0000-4000-8000-000000000020", principal: USER_ID,
      user_id: null, app_id: APP_ID, app_slug: "moon" };
    const response = await GET(new NextRequest(`https://atum.example/link/start?t=${TICKET}&a=${ATTEMPT}`));
    expect(response.status).toBe(303);
    expect(new URL(response.headers.get("location")!).searchParams.get("claim_profile")).toBe("atum.claims/2");
    expect(state.args).toMatchObject({ allow_principal: true });
    expect(response.cookies.get("atum_link_initiation_m")?.maxAge).toBe(0);
    expect(response.cookies.get("atum_matrix_link_hint")?.value).toBe("1");
    expect(response.cookies.get(LINK_INITIATION_COOKIE)?.maxAge).toBe(0);
  });

  it("collapses an unknown or replayed ticket without redirecting", async () => {
    state.rpc = { data: null, error: null };
    const response = await GET(new NextRequest(`https://atum.example/link/start?t=${TICKET}&a=${ATTEMPT}`));
    expect(response.status).toBe(410);
    expect(response.headers.get("location")).toBeNull();
  });

  it("passes the flag-off gate before the database consumes a principal ticket", async () => {
    vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED", "true");
    vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED", "false");
    state.rpc = { data: null, error: null };
    const response = await GET(new NextRequest(`https://atum.example/link/start?t=${TICKET}&a=${ATTEMPT}`));
    expect(response.status).toBe(410);
    expect(state.args).toMatchObject({ allow_principal: false });
    expect(response.cookies.get("atum_link_initiation_m")).toBeUndefined();
  });

  it("leaves the old route dark and performs no RPC when the flag is off", async () => {
    process.env.ATUM_LINK_INITIATION_ENABLED = "false";
    expect((await GET(new NextRequest(`https://atum.example/link/start?t=${TICKET}&a=${ATTEMPT}`))).status).toBe(404);
    expect(state.calls).toBe(0);
  });

  it("requires the separate attempt token before consuming a ticket", async () => {
    expect((await GET(new NextRequest(`https://atum.example/link/start?t=${TICKET}`))).status).toBe(410);
    expect(state.calls).toBe(0);
  });

  it("rejects a malformed attempt before consuming a ticket", async () => {
    expect((await GET(new NextRequest(
      `https://atum.example/link/start?t=${TICKET}&a=too-short`,
    ))).status).toBe(410);
    expect(state.calls).toBe(0);
  });
});
