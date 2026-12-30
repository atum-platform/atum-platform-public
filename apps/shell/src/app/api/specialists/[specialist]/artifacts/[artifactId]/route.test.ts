// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  user: { id: "33333333-3333-4333-8333-333333333333" } as { id: string } | null,
  specialist: "moon",
  runtimeUnavailable: false,
  authority: { subjectId: `ps_${"a".repeat(43)}`, installationId: "55555555-5555-4555-8555-555555555555" } as {
    subjectId: string;
    installationId: string;
  } | null,
  enabled: ["panel.artifact", "panel.embed"] as string[],
  upstreamStatus: 200,
  returnedId: "artifact-1",
  linkedSubject: `ps_${"b".repeat(43)}`,
  subjectAvailable: true,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/provider-http", async () => ({
  ...await vi.importActual<typeof import("@/lib/provider-http")>("@/lib/provider-http"),
  providerFetch: (url: URL, init: RequestInit) => fetch(url, init),
}));
vi.mock("@/lib/actions/resource-authority", () => ({
  resolveActionResourceAuthority: async () => state.authority,
}));
vi.mock("@/lib/specialists/config", () => ({
  getSpecialistConfig: () => ({ id: state.specialist, protocolCapabilities: state.enabled }),
}));
vi.mock("@/lib/specialists/capabilities", () => ({
  negotiateSpecialistCapabilities: () => ({ version: 1, enabled: state.enabled }),
}));
vi.mock("@/lib/specialists/server", () => ({
  getSpecialistServiceConfig: () => {
    if (state.runtimeUnavailable) throw new Error("app_runtime_unavailable");
    return {
    kind: "remote",
    baseUrl: new URL("https://moon.example"),
    token: "service-token",
    specialist: { id: state.specialist, protocolCapabilities: state.enabled },
    registration: { artifactAccess: state.specialist === "andy" ? "action_resource" : "linked_subject" },
  };
  },
  specialistEndpoint: (baseUrl: URL, pathname: string) => new URL(pathname, baseUrl),
}));
vi.mock("@/lib/specialists/embed", () => ({
  sanitizeArtifactEmbeds: (artifacts: unknown[]) => artifacts,
}));
vi.mock("@/lib/specialists/linked-subject", () => ({
  resolveLinkedSpecialistSubject: async () => state.subjectAvailable
    ? { ok: true, subjectId: state.linkedSubject, installationId: "66666666-6666-4666-8666-666666666666", linked: true }
    : { ok: false, error: "linked_subject_unavailable" },
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({
    auth: { getUser: async () => ({ data: { user: state.user } }) },
  }),
}));

import { GET } from "./route";

const context = {
  params: Promise.resolve({ specialist: "moon", artifactId: "artifact-1" }),
};

describe("specialist artifact by-ID proxy", () => {
  beforeEach(() => {
    state.user = { id: "33333333-3333-4333-8333-333333333333" };
    state.runtimeUnavailable = false;
    state.specialist = "moon";
    state.authority = { subjectId: `ps_${"a".repeat(43)}`, installationId: "55555555-5555-4555-8555-555555555555" };
    state.enabled = ["panel.artifact", "panel.embed"];
    state.upstreamStatus = 200;
    state.returnedId = "artifact-1";
    state.linkedSubject = `ps_${"b".repeat(43)}`;
    state.subjectAvailable = true;
    vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify({
      artifact: {
        artifact_id: state.returnedId,
        type: "reading",
        title: "Natal chart",
        url: "https://moon.example/s/report",
        status: "ready",
      },
    }), {
      status: state.upstreamStatus,
      headers: { "atum-protocol-version": "0", "content-type": "application/json" },
    })));
  });

  it("returns temporary unavailability when runtime authority cannot be read", async () => {
    state.runtimeUnavailable = true;
    const response = await GET(new Request("http://atum.test"), context);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
    expect(fetch).not.toHaveBeenCalled();
  });

  it("rejects an unauthenticated shell user", async () => {
    state.user = null;
    expect((await GET(new Request("http://atum.test"), context)).status).toBe(401);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("rejects a resource when the server did not negotiate artifact access", async () => {
    state.enabled = [];
    expect((await GET(new Request("http://atum.test"), context)).status).toBe(403);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("preserves upstream ownership misses as 404", async () => {
    state.upstreamStatus = 404;
    expect((await GET(new Request("http://atum.test"), context)).status).toBe(404);
  });

  it("fails closed when the specialist returns a different resource ID", async () => {
    state.returnedId = "artifact-2";
    expect((await GET(new Request("http://atum.test"), context)).status).toBe(502);
  });

  it("returns an exact private no-store response", async () => {
    const result = await GET(new Request("http://atum.test"), context);
    expect(result.status).toBe(200);
    expect(result.headers.get("cache-control")).toBe("private, no-store");
    expect((await result.json()).artifact.artifact_id).toBe("artifact-1");
    expect(fetch).toHaveBeenCalledWith(
      expect.objectContaining({ pathname: "/api/atum/artifacts/artifact-1" }),
      expect.objectContaining({ cache: "no-store" }),
    );
  });

  it("uses Moon's pairwise linked subject instead of the Atum user ID", async () => {
    expect((await GET(new Request("http://atum.test"), context)).status).toBe(200);
    const [url] = vi.mocked(fetch).mock.calls[0]!;
    expect(new URL(String(url)).searchParams.get("user_id")).toBe(state.linkedSubject);
    expect(String(url)).not.toContain(state.user!.id);
  });

  it("does not call Moon when link authority cannot be read", async () => {
    state.subjectAvailable = false;
    expect((await GET(new Request("http://atum.test"), context)).status).toBe(503);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("binds Andy artifacts to receipt-derived pairwise authority without a platform user ID", async () => {
    state.specialist = "andy";
    const andyContext = { params: Promise.resolve({ specialist: "andy", artifactId: "artifact-1" }) };
    const result = await GET(new Request("http://atum.test"), andyContext);
    expect(result.status).toBe(200);
    const [url, init] = vi.mocked(fetch).mock.calls[0]!;
    expect(new URL(String(url)).searchParams.has("user_id")).toBe(false);
    const headers = new Headers(init?.headers);
    expect(headers.get("atum-subject-id")).toBe(`ps_${"a".repeat(43)}`);
    expect(headers.get("atum-installation-id")).toBe("55555555-5555-4555-8555-555555555555");
  });

  it("does not call Andy when the exact receipt resource has no live authority", async () => {
    state.specialist = "andy";
    state.authority = null;
    const andyContext = { params: Promise.resolve({ specialist: "andy", artifactId: "artifact-1" }) };
    expect((await GET(new Request("http://atum.test"), andyContext)).status).toBe(404);
    expect(fetch).not.toHaveBeenCalled();
  });
});
