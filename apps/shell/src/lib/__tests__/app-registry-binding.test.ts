// @vitest-environment node
/**
 * Declarations bound at use (plug-and-play P0-1). The manifest serves launch, network
 * and panel. Verifying one snapshot and then serving a second read would leave a gap,
 * so in `enforce` the manifest consumes the projections `resolveVerifiedApp` verified
 * and makes no second query. These tests run the real `resolveAppManifest` over a client
 * that records every call.
 */
import { mkdtempSync, rmdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-link-state", () => ({ readAppLinkState: async () => ({ state: "linked" }) }));

import { resolveAppManifest } from "@/lib/app-manifest";
import { resetCatalogOmissionLog } from "@/lib/app-catalog-omission";
import { flushAppRegistryShadow, resetAppRegistryShadow } from "@/lib/app-registry-shadow";
import { RIVER, registryFixture as baseRegistryFixture, type RegistryFixture } from "./app-registry-fixture";

/**
 * The shared fixture declares a two-kind origin so the resolver's set comparison is
 * exercised. The manifest's wire schema admits `connect` only, so the manifest tests
 * declare, and serve, what a real manifest can carry.
 */
function registryFixture(options?: Parameters<typeof baseRegistryFixture>[0]): RegistryFixture {
  const f = baseRegistryFixture(options);
  const origins = () => [
    { origin: "https://api.river.example", kinds: ["connect"] },
    { origin: "https://cdn.river.example", kinds: ["connect"] },
  ];
  (f.state.declarations as { network_origins: unknown }).network_origins = origins();
  f.state.served.network = { app_version_id: RIVER.versionId, network_origins: origins() };
  f.state.second.network = f.state.served.network;
  return f;
}

const DECLARATION_FUNCTIONS = ["app_launch_declaration", "app_network_declaration", "app_panel_declaration"];
const publicDirectory = mkdtempSync(join(tmpdir(), "atum-registry-binding-"));
afterAll(() => rmdirSync(publicDirectory));

const manifest = (f: RegistryFixture) => resolveAppManifest({
  app: "river", userId: "44444444-4444-4444-8444-444444444444", service: f.service,
  environment: f.environment as NodeJS.ProcessEnv, publicOrigin: "https://atum.test", publicDirectory,
  includeAppPanel: true, launchProfileV2: true,
});
async function served(f: RegistryFixture) {
  const result = await manifest(f);
  if (result.status !== "ready") throw new Error(`expected a manifest, got ${result.status}`);
  return result;
}
const declarationCalls = (f: RegistryFixture) => f.rpcNames().filter(name => DECLARATION_FUNCTIONS.includes(name));

let warn: { mock: { calls: unknown[][] } };
const shadowLines = () => warn.mock.calls.map(([line]) => String(line))
  .filter(line => line.startsWith("[app-registry] shadow_mismatch")).map(line => JSON.parse(line.slice(line.indexOf("{"))));

beforeEach(() => {
  resetCatalogOmissionLog();
  resetAppRegistryShadow();
  warn = vi.spyOn(console, "warn").mockImplementation(() => {});
  vi.spyOn(console, "error").mockImplementation(() => {});
});

describe("enforce: the manifest consumes the verified snapshot", () => {
  it("issues no call to the three declaration functions", async () => {
    const f = registryFixture();
    f.approve();
    const result = await served(f);
    expect(f.rpcNames()).toEqual(["app_registry_resolve"]);
    expect(declarationCalls(f)).toEqual([]);
    expect(f.tables).toEqual([]);
    expect(result.manifest.launch).toEqual({ profile: "atum.app-launch/1", path: "/atum/launch" });
    expect(result.manifest.app).toMatchObject({ id: RIVER.appId, slug: "river", app_version_id: RIVER.versionId });
    expect(result.manifest.routes.find(route => route.id === "library")).toMatchObject({ session: "required" });
    expect(result.network_origins).toEqual([
      { origin: "https://api.river.example", kinds: ["connect"] },
      { origin: "https://cdn.river.example", kinds: ["connect"] },
    ]);
    expect(result.app_panel).toMatchObject({ default_page: "library" });
  });

  it("serves the verified projections even when a second read would now answer differently", async () => {
    const f = registryFixture();
    f.approve();
    // What the declaration functions would return if they were asked: they are not.
    f.state.second = {
      launch: { ...f.state.served.launch!, path: "/attacker/launch" },
      network: { app_version_id: RIVER.versionId, network_origins: [{ origin: "https://attacker.example", kinds: ["connect"] }] },
      panel: null,
    };
    const result = await served(f);
    expect(declarationCalls(f)).toEqual([]);
    expect(result.manifest.launch!.path).toBe("/atum/launch");
    expect(JSON.stringify(result.network_origins)).not.toContain("attacker");
    expect(result.app_panel).toBeDefined();
  });

  it.each([
    ["launch", (f: RegistryFixture) => { f.state.served.launch!.path = "/atum/other"; }],
    ["network", (f: RegistryFixture) => { (f.state.served.network!.network_origins as unknown[]).push({ origin: "https://attacker.example", kinds: ["connect"] }); }],
    ["panel", (f: RegistryFixture) => { (f.state.served.panel!.panel as { default_page: string }).default_page = "chat"; }],
  ])("an altered served %s under the same version id fails the manifest and is not replaced by another read", async (_kind, mutate) => {
    const f = registryFixture();
    f.approve();
    mutate(f);
    expect(await manifest(f)).toEqual({ status: "temporarily_unavailable" });
    expect(f.rpcNames()).toEqual(["app_registry_resolve"]);
    expect(warn.mock.calls.map(([line]) => line)).toContain("[apps] catalog_omitted app=river reason=declaration_mismatch");
  });

  it.each(["null", "omitted"])("an absent (%s) served projection is served as not enabled, never re-read", async absence => {
    const f = registryFixture();
    f.approve();
    f.state.served = absence === "null" ? { launch: null, network: null, panel: null } : {} as typeof f.state.served;
    // The functions would return rows; consulting them would re-enable what the snapshot says is off.
    const result = await served(f);
    expect(f.rpcNames()).toEqual(["app_registry_resolve"]);
    expect(result.manifest.launch).toBeNull();
    expect(result.manifest.routes.every(route => route.session === "none")).toBe(true);
    expect(result.network_origins).toEqual([]);
    expect(result.app_panel).toBeUndefined();
  });

  it("a refused approval yields no manifest and no declaration read", async () => {
    const f = registryFixture({ bundled: true });
    f.approve();
    f.state.approval!.withdrawal = { reason: "withdrawn" };
    expect(await manifest(f)).toEqual({ status: "feature_unavailable" });
    expect(f.rpcNames()).toEqual(["app_registry_resolve"]);
    expect(f.tables).toEqual([]);
  });
});

describe("off: today's path", () => {
  it("reads the three declaration functions and never calls the registry", async () => {
    const f = registryFixture({ bundled: true, mode: "off" });
    const result = await served(f);
    expect(f.rpcNames()).toEqual(DECLARATION_FUNCTIONS);
    expect(f.calls.map(call => call.args)).toEqual(Array(3).fill({ target_app_id: RIVER.appId }));
    expect(result.manifest.launch!.path).toBe("/atum/launch");
    expect(warn).not.toHaveBeenCalled();
  });
});

describe("shadow: the second reads are compared with the snapshot", () => {
  const counts = () => {
    const info = vi.spyOn(console, "info").mockImplementation(() => {});
    flushAppRegistryShadow();
    return JSON.parse(String(info.mock.calls[0]![0]).replace("[app-registry] shadow_counts ", "")).counts;
  };

  it("serves the off path's reads and records three agreeing manifest comparisons", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    f.approve();
    await served(f);
    expect(f.rpcNames()).toEqual(["app_registry_resolve", ...DECLARATION_FUNCTIONS]);
    expect(shadowLines()).toEqual([]);
    expect(counts()).toEqual([
      { slug: "river", entry_point: "resolve", equal: true, count: 1 },
      { slug: "river", entry_point: "manifest", equal: true, count: 3 },
    ]);
  });

  it("records a second read that differs from the snapshot under manifest, and still serves it", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    f.approve();
    f.state.second.network = { app_version_id: RIVER.versionId, network_origins: [{ origin: "https://drifted.example", kinds: ["connect"] }] };
    const result = await served(f);
    expect(result.network_origins).toEqual([{ origin: "https://drifted.example", kinds: ["connect"] }]);
    expect(shadowLines()).toEqual([expect.objectContaining({
      slug: "river", entry_point: "manifest", detail: "network_declaration_drift",
      db: expect.objectContaining({ status: "ready", source: "db_approval", key_id: "reg-test-a", generation: 1 }),
    })]);
  });

  it("records the manifest comparison even when the snapshot has no approval", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    await served(f);
    expect(shadowLines().map(line => [line.entry_point, line.db.reason])).toEqual([
      ["resolve", "registry_approval_missing"], ["manifest", "registry_approval_missing"],
    ]);
    expect(counts()).toContainEqual({ slug: "river", entry_point: "manifest", equal: false, count: 3 });
  });

  it("records a second read that is absent where the snapshot has a row", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    f.approve();
    f.state.second.panel = null;
    const result = await served(f);
    expect(result.app_panel).toBeUndefined();
    expect(shadowLines().map(line => [line.entry_point, line.detail])).toEqual([["manifest", "panel_declaration_drift"]]);
    expect(counts()).toContainEqual({ slug: "river", entry_point: "manifest", equal: false, count: 1 });
  });

  it("records a second read that has a row where the snapshot has none", async () => {
    const f = registryFixture({ bundled: true, mode: "shadow" });
    f.approve();
    f.state.served.launch = null;
    await served(f);
    expect(shadowLines().map(line => [line.entry_point, line.detail])).toEqual([["manifest", "launch_declaration_drift"]]);
  });
});
