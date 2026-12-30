// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const USER_ID = "33333333-3333-4333-8333-333333333333";
const SUBJECT_ID = `ps_${"a".repeat(43)}`;

const state = vi.hoisted(() => ({
  specialist: "moon",
  runtimeUnavailable: false,
  resolutionCalls: 0,
  resolution: { ok: true, subjectId: `ps_${"a".repeat(43)}`, installationId: "55555555-5555-4555-8555-555555555555", linked: true } as
    | { ok: true; subjectId: string; installationId: string | null; linked: boolean }
    | { ok: false; error: "linked_subject_unavailable" },
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/provider-http", async () => ({
  ...await vi.importActual<typeof import("@/lib/provider-http")>("@/lib/provider-http"),
  providerFetch: (url: URL, init: RequestInit) => fetch(url, init),
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: { id: USER_ID } } }) } }),
}));
vi.mock("@/lib/specialists/linked-subject", () => ({
  resolveLinkedSpecialistSubject: async () => {
    state.resolutionCalls += 1;
    return state.resolution;
  },
}));
vi.mock("@/lib/specialists/config", () => ({
  getSpecialistConfig: () => ({ id: state.specialist }),
}));
vi.mock("@/lib/specialists/capabilities", () => ({
  negotiateSpecialistCapabilities: () => ({ enabled: ["panel.artifact", "panel.embed"] }),
}));
vi.mock("@/lib/specialists/server", () => ({
  getSpecialistServiceConfig: () => {
    if (state.runtimeUnavailable) throw new Error("app_runtime_unavailable");
    return { kind: "remote", baseUrl: new URL("https://provider.example"), token: "token" };
  },
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));
vi.mock("@/lib/specialists/embed", () => ({
  sanitizeArtifactEmbeds: (artifacts: unknown[]) => artifacts,
}));

import { GET } from "./route";

function context() {
  return { params: Promise.resolve({ specialist: state.specialist }) };
}

describe("specialist artifact listing identity", () => {
  beforeEach(() => {
    state.runtimeUnavailable = false;
    state.specialist = "moon";
    state.resolutionCalls = 0;
    state.resolution = { ok: true, subjectId: SUBJECT_ID, installationId: "55555555-5555-4555-8555-555555555555", linked: true };
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify({ artifacts: [] }), {
      status: 200,
      headers: { "atum-protocol-version": "0", "content-type": "application/json" },
    })));
  });

  it("lists Moon artifacts under the settled pairwise subject", async () => {
    expect((await GET(new Request("https://atum.test"), context())).status).toBe(200);
    expect(state.resolutionCalls).toBe(1);
    const [url] = vi.mocked(fetch).mock.calls[0]!;
    expect(new URL(String(url)).searchParams.get("user_id")).toBe(SUBJECT_ID);
  });

  it("does not call Moon when link authority is unavailable", async () => {
    state.resolution = { ok: false, error: "linked_subject_unavailable" };
    expect((await GET(new Request("https://atum.test"), context())).status).toBe(503);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("uses the same settled pairwise subject for Andy listing", async () => {
    state.specialist = "andy";
    expect((await GET(new Request("https://atum.test"), context())).status).toBe(200);
    expect(state.resolutionCalls).toBe(1);
    const [url] = vi.mocked(fetch).mock.calls[0]!;
    expect(new URL(String(url)).searchParams.get("user_id")).toBe(SUBJECT_ID);
  });
  it("reports runtime authority outages as temporary", async () => {
    state.runtimeUnavailable = true;
    const response = await GET(new Request("https://atum.test"), context());
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
    expect(fetch).not.toHaveBeenCalled();
  });
});
