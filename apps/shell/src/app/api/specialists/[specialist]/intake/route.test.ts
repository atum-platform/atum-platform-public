// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

const USER_ID = "33333333-3333-4333-8333-333333333333";
const SUBJECT_ID = `ps_${"a".repeat(43)}`;

const state = vi.hoisted(() => ({
  runtimeUnavailable: false,
  directIntake: false,
  resolution: { ok: true, subjectId: `ps_${"a".repeat(43)}`, installationId: "55555555-5555-4555-8555-555555555555", linked: true } as
    | { ok: true; subjectId: string; installationId: string | null; linked: boolean }
    | { ok: false; error: "linked_subject_unavailable" },
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/provider-http", async () => ({
  ...await vi.importActual<typeof import("@/lib/provider-http")>("@/lib/provider-http"),
  providerFetch: (url: URL, init: RequestInit) => fetch(url, init),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({}) }));
vi.mock("@/lib/app-registration", () => ({
  resolveAppRegistration: async () => ({ status: "ready", registration: {
    intake_profile: state.directIntake ? "atum.app-intake-direct/1" : undefined, specialist: {},
  } }),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: { id: USER_ID } } }) } }),
}));
vi.mock("@/lib/specialists/linked-subject", () => ({
  resolveLinkedSpecialistSubject: async () => state.resolution,
}));
vi.mock("@/lib/specialists/server", () => ({
  getSpecialistServiceConfig: () => {
    if (state.runtimeUnavailable) throw new Error("app_runtime_unavailable");
    return { kind: "remote", baseUrl: new URL("https://provider.example"), token: "token", registration: {} };
  },
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));

import { GET, POST } from "./route";

const context = { params: Promise.resolve({ specialist: "moon" }) };

describe("specialist intake linked identity", () => {
  beforeEach(() => {
    state.runtimeUnavailable = false;
    state.directIntake = false;
    state.resolution = { ok: true, subjectId: SUBJECT_ID, installationId: "55555555-5555-4555-8555-555555555555", linked: true };
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify({ ok: true }), {
      status: 200,
      headers: { "content-type": "application/json" },
    })));
  });

  it.each(["moon", "atlas"])("projects the settled pairwise subject for %s into status and intake calls", async (specialist) => {
    const context = { params: Promise.resolve({ specialist }) };
    expect((await GET(new NextRequest("https://atum.test/api/specialists/moon/intake"), context)).status).toBe(200);
    const statusUrl = new URL(String(vi.mocked(fetch).mock.calls[0]![0]));
    expect(statusUrl.searchParams.get("user_id")).toBe(SUBJECT_ID);

    expect((await POST(new NextRequest("https://atum.test/api/specialists/moon/intake", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ preferred_name: "Moon user" }),
    }), context)).status).toBe(200);
    const body = JSON.parse(String(vi.mocked(fetch).mock.calls[1]![1]?.body));
    expect(body).toEqual({ preferred_name: "Moon user", user_id: SUBJECT_ID });
    expect(JSON.stringify(body)).not.toContain(USER_ID);
  });

  it.each(["moon", "atlas"])("does not call %s when link authority cannot be read", async (specialist) => {
    const context = { params: Promise.resolve({ specialist }) };
    state.resolution = { ok: false, error: "linked_subject_unavailable" };
    const response = await GET(new NextRequest("https://atum.test/api/specialists/moon/intake"), context);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "linked_subject_unavailable" });
    expect(fetch).not.toHaveBeenCalled();
  });
  it("returns an upgrade action before reading answers on the direct-only version", async () => {
    state.directIntake = true;
    const post = new NextRequest("https://atum.test/api/specialists/moon/intake", {
      method: "POST", body: JSON.stringify({ birth_city: "Fixture City" }),
    });
    for (const response of [await GET(new NextRequest(post.url), context), await POST(post, context)]) {
      expect(response.status).toBe(409);
      expect(await response.json()).toEqual({ error: "direct_intake_required", action: "upgrade_client" });
    }
    expect(post.bodyUsed).toBe(false);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("returns retryable unavailability when runtime authority cannot be read", async () => {
    state.runtimeUnavailable = true;
    const get = await GET(new NextRequest("https://atum.test/api/specialists/atlas/intake"), context);
    const post = await POST(new NextRequest("https://atum.test/api/specialists/atlas/intake", {
      method: "POST", body: JSON.stringify({ preferred_name: "Owner" }),
    }), context);
    for (const response of [get, post]) {
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
    }
    expect(fetch).not.toHaveBeenCalled();
  });
});
