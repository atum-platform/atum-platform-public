// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  enabled: true,
  authorizeUrl: "https://moon.example/atum/connect" as string | null,
  user: { id: "50000000-0000-4000-8000-000000000001" } as { id: string } | null,
  candidate: { status: "available" } as { status: string } | { error: string },
  lifecycle: { state: "never_linked" } as { state: string } | { error: string },
  service: {} as Record<string, unknown>,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-match", () => ({
  MOON_APP_ID: "00000000-0000-4000-8000-000000000002",
  appMatchEnabled: () => state.enabled,
  resolveMoonConnectAuthorizeUrl: async () => ({ status: "ready", authorizeUrl: state.authorizeUrl }),
  readAppMatchCandidate: async () => state.candidate,
}));
vi.mock("@/lib/app-link-state", () => ({
  readAppLinkState: async () => state.lifecycle,
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => state.service }));

import { POST } from "./route";

describe("Moon connect handoff route", () => {
  beforeEach(() => {
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    process.env.ATUM_CLAIM_REDEMPTION_URL = "https://atum.example/link/claim";
    state.enabled = true;
    state.authorizeUrl = "https://moon.example/atum/connect";
    state.user = { id: "50000000-0000-4000-8000-000000000001" };
    state.candidate = { status: "available" };
    state.lifecycle = { state: "never_linked" };
    state.service = { schema: () => ({ rpc: async () => ({ data: { initiation_id: "60000000-0000-4000-8000-000000000020" }, error: null }) }) };
  });

  it("returns only the fixed Moon sign-in handoff for a matched user", async () => {
    const response = await POST();
    expect(response.status).toBe(200);
    expect((await response.json()).authorize_url).toMatch(/^https:\/\/atum\.example\/link\/start\?t=/u);
  });

  it("never falls back to an unbound provider URL", async () => {
    delete process.env.ATUM_LINK_INITIATION_ENABLED;
    const response = await POST();
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "link_start_unavailable" });
  });

  it("does not offer the handoff to an unmatched user", async () => {
    state.candidate = { status: "none" };
    const response = await POST();
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "match_not_available" });
  });

  it("lets a previously unlinked user reconnect despite a stale match candidate", async () => {
    state.candidate = { status: "none" };
    state.lifecycle = { state: "unlinked" };
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    process.env.ATUM_CLAIM_REDEMPTION_URL = "https://atum.example/link/claim";
    state.service = { schema: () => ({ rpc: async () => ({
      data: { initiation_id: "60000000-0000-4000-8000-000000000020" }, error: null,
    }) }) };
    const response = await POST();
    expect(response.status).toBe(200);
    expect((await response.json()).authorize_url).toMatch(/^https:\/\/atum\.example\/link\/start\?t=/u);
  });

  it("does not bypass match discovery for an already linked user", async () => {
    state.candidate = { status: "none" };
    state.lifecycle = { state: "linked" };
    const response = await POST();
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: "match_not_available" });
  });

  it("fails closed when reconnect lifecycle state is unavailable", async () => {
    state.candidate = { status: "none" };
    state.lifecycle = { error: "link_state_unavailable" };
    expect((await POST()).status).toBe(503);
  });

  it("lets a dismissed user recover from the Moon app entrypoint", async () => {
    state.candidate = { status: "dismissed" };
    const response = await POST();
    expect(response.status).toBe(200);
    expect((await response.json()).authorize_url).toMatch(/^https:\/\/atum\.example\/link\/start\?t=/u);
  });

  it("fails closed before reading candidate state when the fixed URL is absent", async () => {
    state.authorizeUrl = null;
    expect((await POST()).status).toBe(503);
  });

  it("returns an Atum-origin initiation bounce when public binding is enabled", async () => {
    process.env.ATUM_LINK_INITIATION_ENABLED = "true";
    process.env.ATUM_CLAIM_REDEMPTION_URL = "https://atum.example/link/claim";
    state.service = { schema: () => ({ rpc: async () => ({
      data: { initiation_id: "60000000-0000-4000-8000-000000000020" }, error: null,
    }) }) };
    const body = await (await POST()).json() as { authorize_url: string };
    expect(body.authorize_url).toMatch(/^https:\/\/atum\.example\/link\/start\?t=/u);
    expect(body.authorize_url).not.toContain("moon.example");
    delete process.env.ATUM_LINK_INITIATION_ENABLED;
    delete process.env.ATUM_CLAIM_REDEMPTION_URL;
  });
});
