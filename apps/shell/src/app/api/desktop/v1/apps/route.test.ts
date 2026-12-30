// @vitest-environment node
import { createHash } from "node:crypto";
import { beforeEach, describe, expect, it, vi } from "vitest";

/**
 * Before-and-after contract for `GET /api/desktop/v1/apps` (plug-and-play B4, plan 2.5).
 *
 * With `ATUM_APP_REGISTRY_MODE` unset (`off`) the route enumerates through
 * `listRegisteredApps`, which returns exactly the bundled entries in the same order, so
 * the response bytes are unchanged. The pinned body digests below were produced by the
 * pre-B4 route (enumerating `appRegistrations()` directly) and are asserted unchanged
 * against the B4 route. The route's own error policy is pinned too: any app that is
 * `temporarily_unavailable` or `forbidden` fails the whole response.
 */

const ACTOR = "44444444-4444-4444-8444-444444444444";
const state = vi.hoisted(() => ({
  outcome: {} as Record<string, string>,
  calls: [] as { app: string; resolved: unknown; publishedIcons: unknown }[],
  service: {} as unknown,
}));

vi.mock("server-only", () => ({}));
vi.mock("../_lib/app-surface-handlers", () => ({
  withActor: async (_request: Request, handler: (actor: string) => Promise<Response>) => handler(ACTOR),
}));
vi.mock("@/lib/rate-limit", () => ({ consumeAppSurface: async () => ({ allowed: true, retryAfterSeconds: 0 }) }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => state.service }));
vi.mock("@/lib/app-manifest", async () => ({
  ...await vi.importActual<typeof import("@/lib/app-manifest")>("@/lib/app-manifest"),
  // A deterministic projection per slug: this contract pins enumeration, order and error policy.
  resolveAppCatalogEntry: async (input: { app: string; userId: string; resolved?: unknown; publishedIcons?: unknown }) => {
    state.calls.push({ app: input.app, resolved: input.resolved, publishedIcons: input.publishedIcons });
    const outcome = state.outcome[input.app] ?? "ready";
    if (outcome !== "ready" && outcome !== "internal") return { status: outcome };
    return { status: "ready", registered: { runtimeKind: outcome === "internal" ? "internal" : "remote" },
      catalog: { app: input.app, app_id: `id-${input.app}`, user: input.userId, link: { mode: "none", state: "never_linked" } } };
  },
}));

import { GET } from "./route";
import { appRegistrations } from "@/lib/app-registration";
import { resetAppRegistryListingCache } from "@/lib/app-registry";

const sha256 = (text: string) => createHash("sha256").update(text, "utf8").digest("hex");
const get = () => GET(new Request("https://atum.test/api/desktop/v1/apps"));

beforeEach(() => {
  state.outcome = {};
  state.calls = [];
  state.service = {};
  resetAppRegistryListingCache();
  delete process.env.ATUM_APP_REGISTRY_MODE;
  delete process.env.ATUM_APP_REGISTRATIONS_JSON;
});

describe("GET /api/desktop/v1/apps (mode off): unchanged bytes", () => {
  it.each([undefined, "off"] as const)("enumerates exactly the bundled entries, in bundled order, and serves the same body (%s)", async mode => {
    if (mode) process.env.ATUM_APP_REGISTRY_MODE = mode;
    const rpc = vi.fn();
    state.service = { schema: () => ({ rpc }) };
    const response = await get();
    expect(response.status).toBe(200);
    const body = await response.text();
    expect(state.calls.map(call => call.app)).toEqual(appRegistrations().map(entry => entry.specialist.id));
    // Off never hands over a listing resolution or a batched icon read.
    expect(state.calls.every(call => call.resolved === undefined && call.publishedIcons === undefined)).toBe(true);
    expect(sha256(body)).toBe(EXPECTED_OFF_BODY_SHA256);
    expect(rpc).not.toHaveBeenCalled();
  });

  it("omits internal runtimes and other refusals, as before", async () => {
    state.outcome = { andy: "internal", troly: "feature_unavailable", ben: "not_found" };
    const response = await get();
    expect(response.status).toBe(200);
    expect(sha256(await response.text())).toBe(EXPECTED_PARTIAL_BODY_SHA256);
  });

  it.each([["temporarily_unavailable", 503], ["forbidden", 403]] as const)(
    "keeps its own error policy: one %s app fails the whole response", async (outcome, status) => {
      state.outcome = { moon: outcome };
      const response = await get();
      expect(response.status).toBe(status);
      expect((await response.json()).error.code).toBe(outcome);
    },
  );

  it("is temporarily unavailable when the bundled data cannot be read, and without a service client", async () => {
    process.env.ATUM_APP_REGISTRATIONS_JSON = "not json";
    expect((await get()).status).toBe(503);
    delete process.env.ATUM_APP_REGISTRATIONS_JSON;
    state.service = null;
    expect((await get()).status).toBe(503);
  });
});

describe("GET /api/desktop/v1/apps (mode enforce)", () => {
  it("lists a database-only app from the verified snapshot and hands its resolution over; a lost row fails the response", async () => {
    const { catalogFixture } = await import("@/lib/__tests__/app-registry-catalog-fixture");
    const f = catalogFixture();
    f.add("river", { rosterOrder: 2 });
    f.add("delta", { rosterOrder: 1 });
    for (const key of ["ATUM_APP_REGISTRY_MODE", "ATUM_APP_REGISTRY_TRUST", "ATUM_APP_REGISTRATIONS_JSON"]) process.env[key] = f.environment[key];
    state.service = f.service;
    try {
      const response = await get();
      expect(response.status).toBe(200);
      expect((await response.json()).apps.map((app: { app: string }) => app.app)).toEqual(["delta", "river"]);
      expect(state.calls.map(call => [call.app, (call.resolved as { status: string; mode: string }).mode])).toEqual([["delta", "enforce"], ["river", "enforce"]]);
      expect(f.activeReads()).toBe(1);
      // This route's own policy: a snapshot row lost to a failed read fails the whole response.
      resetAppRegistryListingCache();
      f.apps.get("river")!.served.launch = { ...f.apps.get("river")!.served.launch!, path: "/elsewhere" };
      expect((await get()).status).toBe(503);
    } finally {
      delete process.env.ATUM_APP_REGISTRY_TRUST;
    }
  });

  it("is temporarily unavailable when the registry listing is, and with an invalid mode", async () => {
    process.env.ATUM_APP_REGISTRY_MODE = "enforce";
    // No trust configuration: the listing cannot verify anything.
    expect((await get()).status).toBe(503);
    process.env.ATUM_APP_REGISTRY_MODE = "Enforce";
    expect((await get()).status).toBe(503);
    expect(state.calls).toEqual([]);
    delete process.env.ATUM_APP_REGISTRY_MODE;
  });
});

// Produced by the bundled `appRegistrations()` loop with this same harness across all seven
// bundled entries (troly, moon, andy, skinexa, ben, taylor, nobitax) and unchanged after B4.
const EXPECTED_OFF_BODY_SHA256 = "e61e81fb12e4e80cd667213c4ab9b53a6216379de50fbb3eaafd7de4b25c8484";
const EXPECTED_PARTIAL_BODY_SHA256 = "578ecf470f2e10f3d7560de86e442df329424eeaa8f93929d2e51b6294276211";
