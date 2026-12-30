// @vitest-environment node
import { authenticateInboundApp } from "../app-credential-auth";
import { afterEach, expect, it, vi } from "vitest";
import { POST as conversation } from "@/app/api/platform/conversations/route";
import { POST as messages } from "@/app/api/platform/messages/route";
import { POST as memory } from "@/app/api/platform/memory/route";
import { POST as redeem } from "@/app/api/platform/apps/launch/redeem/route";
import { POST as session } from "@/app/api/platform/apps/launch/session/route";
import { sha256Hex } from "../app-credentials";
import { authenticateClaimApp } from "../claims/server";

const serviceClient = vi.hoisted(() => vi.fn());
vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: serviceClient }));

it("keeps claim credentials and Bot API tokens out of the legacy write and launch scopes", async () => {
  const claim = "c".repeat(43);
  const token = "atum_ABCDEF123456:" + "t".repeat(43);
  const appId = "65200000-0000-4000-8000-000000000001";
  const version = "65200000-0000-4000-8000-000000000002";
  const service = { schema: () => ({ from: (table: string) => {
    const filters: Record<string, string> = {};
    const query = {
      select: () => query, update: () => query,
      eq: (key: string, value: string) => { filters[key] = value; return query; },
      maybeSingle: async () => ({ data: table === "apps" ? { slug: "cedar", status: "active", active_version_id: version }
        : filters.direction === "app_to_platform" && filters.secret_hash === sha256Hex(claim)
          ? { app_id: appId, id: "claim", scopes: ["identity.claim.create"], not_before: "2025-01-01T00:00:00Z" } : null }),
    };
    return query;
  } }) } as never;
  expect(await authenticateClaimApp(service, claim, "identity.claim.create")).toEqual({ appId, appVersionId: version });
  expect(await authenticateClaimApp(service, token, "identity.claim.create")).toBe("unauthorized");
  serviceClient.mockReturnValue(service);
  for (const bearer of [token, claim]) {
    const request = () => new Request("https://atum.example/api/platform", {
      method: "POST", headers: { authorization: "Bearer " + bearer },
      body: JSON.stringify({ user_id: appId, specialist: "moon", content: "probe" }),
    });
    for (const post of [messages, memory, redeem, session]) expect((await post(request())).status).toBe(401);
    expect((await conversation(request())).status).toBe(bearer === claim ? 403 : 401);
  }
});

afterEach(() => vi.unstubAllEnvs());

it("accepts deploy overlap only on a confirmed miss in the credential inventory", async () => {
  const bearer = "overlap-fixture";
  vi.stubEnv("ATUM_APP_SERVICE_CREDENTIALS", JSON.stringify({ moon: { app_to_platform: [bearer] } }));
  const active = { id: "cred", app_id: "app", scopes: ["messages.write"], not_before: "2020-01-01T00:00:00Z",
    apps: { slug: "moon", status: "active" } };
  async function check(data: unknown, error: unknown = null) {
    const query = {
      schema: () => query, from: () => query, select: () => query, eq: () => query,
      update: () => query, maybeSingle: async () => ({ data, error }),
    };
    return authenticateInboundApp(query as never, bearer, "messages.write");
  }
  expect(await check(null)).toEqual({ appId: "moon", source: "directional" });
  expect(await check(active)).toMatchObject({ appId: "moon", source: "database" });
  expect(await check(null, { code: "unavailable" })).toBeNull();
  expect(await check({ ...active, revoked_at: "2025-01-01T00:00:00Z" })).toBeNull();
  expect(await check({ ...active, apps: { slug: "moon", status: "disabled" } })).toBeNull();
  expect(await check({ ...active, scopes: ["launch.redeem"] })).toBeNull();
});
