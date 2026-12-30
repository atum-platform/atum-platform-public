// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { appRegistrationDigest, appRegistrations, configuredAppRegistration } from "../app-registration";
import { listAgentSources } from "../agent-sources";
import {
  APP_REGISTRY_LISTING_FRESH_MS,
  APP_REGISTRY_LISTING_STALE_MS,
  agentSourceRegistrations,
  listRegisteredApps,
  resetAppRegistryListingCache,
} from "../app-registry";
import { flushAppRegistryShadow, resetAppRegistryShadow } from "../app-registry-shadow";
import { resetCatalogOmissionLog } from "../app-catalog-omission";
import { resolveMemberIdentityApps } from "../app-connections";
import { catalogFixture } from "./app-registry-catalog-fixture";

/** Plug-and-play B4: `listRegisteredApps` (plan 2.5, "Listing (P1-6)"). */

let warn: { mock: { calls: unknown[][] }; mockRestore: () => void };
beforeEach(() => {
  resetAppRegistryListingCache();
  resetCatalogOmissionLog();
  resetAppRegistryShadow();
  warn = vi.spyOn(console, "warn").mockImplementation(() => {});
});
afterEach(() => warn.mockRestore());
const lines = () => warn.mock.calls.map(call => String(call[0]));

describe("listRegisteredApps: mode off", () => {
  it("returns exactly the bundled entries, in bundled order, and makes no database call", async () => {
    const f = catalogFixture({ mode: "off" });
    delete f.environment.ATUM_APP_REGISTRY_MODE;
    delete f.environment.ATUM_APP_REGISTRATIONS_JSON;
    const listing = await listRegisteredApps(f.service, f.environment);
    expect(listing).toEqual({
      status: "ready", mode: "off", source: "bundled", unavailable: 0,
      apps: appRegistrations({}).map(entry => ({ slug: entry.specialist.id, appId: entry.appId, resolution: null })),
    });
    expect(f.calls).toEqual([]);
    expect(f.tableReads).toEqual([]);
  });

  it("is unavailable, never empty, when the bundled data cannot be read", async () => {
    const f = catalogFixture({ mode: "off" });
    f.environment.ATUM_APP_REGISTRATIONS_JSON = "not json";
    expect(await listRegisteredApps(f.service, f.environment)).toEqual({ status: "unavailable", mode: "off", reason: "lookup_failed" });
  });

  it("fails closed on an invalid mode", async () => {
    const f = catalogFixture({ mode: "enforced" });
    expect(await listRegisteredApps(f.service, f.environment)).toEqual({ status: "unavailable", mode: "invalid", reason: "registry_mode_invalid" });
    expect(f.calls).toEqual([]);
  });
});

describe("listRegisteredApps: mode enforce", () => {
  it("reads disabled links afresh without putting the owner state in the shared listing", async () => {
    const f = catalogFixture();
    const river = f.add("river");
    river.app = { ...river.app, status: "disabled", active_version_id: null };
    const userId = "65200000-0000-4000-8000-000000000001";
    const inventory = () => resolveMemberIdentityApps(userId, f.service, f.environment);
    expect(await listRegisteredApps(f.service, f.environment)).toMatchObject({ status: "ready", apps: [] });
    for (const state of ["linked", "unlinked"]) {
      f.state.rpc.app_owner_link_states = () => ({ data: [{ app_id: river.appId, state }], error: null });
      expect(await inventory()).toEqual({ status: "ready", apps: state === "linked"
        ? [{ appId: river.appId, slug: "river", displayName: "App river", state }] : [] });
    }
    f.state.rpc.app_owner_link_states = () => ({ data: null, error: { message: "offline" } });
    expect(await inventory()).toEqual({ status: "temporarily_unavailable" });
    expect(f.rpcNames()).toEqual(["app_registry_active", ...Array(3).fill("app_owner_link_states")]);
  });

  it("serves database-only apps from one verified snapshot, in (roster_order, app_id) order", async () => {
    const f = catalogFixture();
    f.add("zeta", { rosterOrder: 1 });
    f.add("alpha", { rosterOrder: 3 });
    f.add("beta", { rosterOrder: 1 });
    const listing = await listRegisteredApps(f.service, f.environment);
    if (listing.status !== "ready") throw new Error("listing unavailable");
    // zeta and beta share roster_order 1; app_id breaks the tie (zeta was added first: lower id).
    expect(listing.apps.map(app => app.slug)).toEqual(["zeta", "beta", "alpha"]);
    expect(listing.source).toBe("snapshot");
    expect(listing.unavailable).toBe(0);
    for (const app of listing.apps) {
      expect(app.resolution).toMatchObject({ status: "ready", mode: "enforce", appId: app.appId,
        verified: { source: "db_approval", approval: { keyId: "reg-list-a", generation: 1 } } });
    }
    // One snapshot read; no per-slug resolution and no table read.
    expect(f.rpcNames()).toEqual(["app_registry_active"]);
    expect(f.tableReads).toEqual([]);
  });

  it("never appends a bundled entry by slug: a bundled-only app is not listed", async () => {
    const moon = configuredAppRegistration("moon", {})!;
    const f = catalogFixture({ bundled: [moon] });
    f.add("river");
    const listing = await listRegisteredApps(f.service, f.environment);
    expect(listing.status === "ready" && listing.apps.map(app => app.slug)).toEqual(["river"]);
  });

  it("keeps 100 of 100 verified apps, and 100 of 101 with a catalog_budget_exceeded line and no throw", async () => {
    const f = catalogFixture();
    for (let index = 1; index <= 100; index += 1) f.add(`app${String(index).padStart(3, "0")}`, { rosterOrder: index });
    const hundred = await listRegisteredApps(f.service, f.environment);
    expect(hundred.status === "ready" && hundred.apps.length).toBe(100);
    expect(lines().some(line => line.includes("catalog_budget_exceeded"))).toBe(false);

    resetAppRegistryListingCache();
    // The new app sorts first by roster order, so the last of the hundred is cut.
    f.add("app000", { rosterOrder: 0 });
    const over = await listRegisteredApps(f.service, f.environment);
    if (over.status !== "ready") throw new Error("listing unavailable");
    expect(over.apps.length).toBe(100);
    expect(over.apps[0]!.slug).toBe("app000");
    expect(over.apps.at(-1)!.slug).toBe("app099");
    expect(lines()).toContain("[apps] catalog_budget_exceeded count=101 limit=100");

    // Placeholders the caller will append share the budget.
    const reserved = await listRegisteredApps(f.service, f.environment, { reserve: 5 });
    expect(reserved.status === "ready" && reserved.apps.length).toBe(95);
    expect(lines()).toContain("[apps] catalog_budget_exceeded count=101 limit=95");
    const last = f.apps.get("app100")!.appId;
    const promoted = await listRegisteredApps(f.service, f.environment, { rosterOrder: id => id === last ? 0 : undefined });
    expect(promoted.status === "ready" && promoted.apps[0]!.slug).toBe("app100");
    const other = await listRegisteredApps(f.service, f.environment);
    expect(other.status === "ready" && other.apps.some(app => app.appId === last)).toBe(false);
  });

  it("omits a refused row and counts a row lost to a failed read as unavailable", async () => {
    const f = catalogFixture();
    f.add("healthy");
    f.add("withdrawn");
    f.add("mismatched");
    f.withdraw("withdrawn");
    // A served launch that differs from the verified declaration: temporarily unavailable.
    f.apps.get("mismatched")!.served.launch = { ...f.apps.get("mismatched")!.served.launch!, path: "/elsewhere" };
    const listing = await listRegisteredApps(f.service, f.environment);
    if (listing.status !== "ready") throw new Error("listing unavailable");
    expect(listing.apps.map(app => app.slug)).toEqual(["healthy"]);
    expect(listing.unavailable).toBe(1);
    expect(lines()).toContain("[apps] catalog_omitted app=withdrawn reason=registry_approval_withdrawn");
    expect(lines()).toContain("[apps] catalog_omitted app=mismatched reason=declaration_mismatch");
  });

  it("serves one snapshot per listing: a pin change during the cache period is not mixed in", async () => {
    let now = 1_000_000;
    const clock = () => now;
    const f = catalogFixture();
    const river = f.add("river");
    const first = await listRegisteredApps(f.service, f.environment, { clock });
    const pinned = first.status === "ready" ? first.apps[0]!.resolution!.appVersionId : null;
    // The pin moves to a new version under a new approval while the snapshot is fresh.
    river.version = { ...river.version, id: "00020000-0000-4000-8000-000000009999" };
    river.app = { ...river.app, active_version_id: river.version.id };
    (river.declarations as Record<string, unknown>).app_version_id = river.version.id;
    river.served.launch = { ...river.served.launch!, app_version_id: river.version.id };
    river.served.network = { ...river.served.network!, app_version_id: river.version.id };
    f.approve("river");
    now += APP_REGISTRY_LISTING_FRESH_MS - 1;
    const cached = await listRegisteredApps(f.service, f.environment, { clock });
    expect(cached.status === "ready" && cached.source).toBe("cached");
    expect(cached.status === "ready" && cached.apps[0]!.resolution!.appVersionId).toBe(pinned);
    expect(f.activeReads()).toBe(1);
    // After the cache period the new pin is served, read once.
    now += 1;
    const refreshed = await listRegisteredApps(f.service, f.environment, { clock });
    expect(refreshed.status === "ready" && refreshed.apps[0]!.resolution!.appVersionId).toBe("00020000-0000-4000-8000-000000009999");
    expect(f.activeReads()).toBe(2);
  });

  it("drops a withdrawn app once the 15-second cache period has passed", async () => {
    let now = 5_000_000;
    const clock = () => now;
    const f = catalogFixture();
    f.add("river");
    f.add("delta");
    expect((await listRegisteredApps(f.service, f.environment, { clock })).status).toBe("ready");
    f.withdraw("river");
    now += 1_000;
    const within = await listRegisteredApps(f.service, f.environment, { clock });
    expect(within.status === "ready" && within.apps.map(app => app.slug).sort()).toEqual(["delta", "river"]);
    now += APP_REGISTRY_LISTING_FRESH_MS;
    const after = await listRegisteredApps(f.service, f.environment, { clock });
    expect(after.status === "ready" && after.apps.map(app => app.slug)).toEqual(["delta"]);
  });

  it("serves the last snapshot up to 60 seconds old during an outage, then is unavailable", async () => {
    let now = 9_000_000;
    const clock = () => now;
    const f = catalogFixture();
    f.add("river");
    expect((await listRegisteredApps(f.service, f.environment, { clock })).status).toBe("ready");
    f.state.activeError = { message: "database-private" };
    now += APP_REGISTRY_LISTING_FRESH_MS + 1;
    const stale = await listRegisteredApps(f.service, f.environment, { clock });
    expect(stale.status === "ready" && stale.source).toBe("stale");
    expect(stale.status === "ready" && stale.apps.map(app => app.slug)).toEqual(["river"]);
    now = 9_000_000 + APP_REGISTRY_LISTING_STALE_MS;
    expect((await listRegisteredApps(f.service, f.environment, { clock })).status).toBe("ready");
    now += 1;
    expect(await listRegisteredApps(f.service, f.environment, { clock }))
      .toEqual({ status: "unavailable", mode: "enforce", reason: "lookup_failed" });
    // A thrown read is the same outage.
    f.state.activeError = null;
    f.state.activeThrows = true;
    resetAppRegistryListingCache();
    expect((await listRegisteredApps(f.service, f.environment, { clock })).status).toBe("unavailable");
  });

  it("keys the cache by trust generation: a new trust configuration reads afresh", async () => {
    const f = catalogFixture();
    f.add("river");
    await listRegisteredApps(f.service, f.environment);
    await listRegisteredApps(f.service, f.environment);
    expect(f.activeReads()).toBe(1);
    const trust = JSON.parse(f.environment.ATUM_APP_REGISTRY_TRUST!);
    f.environment.ATUM_APP_REGISTRY_TRUST = JSON.stringify({ ...trust, revoked_approvals: [f.apps.get("river")!.approval!.approval_id] });
    const revoked = await listRegisteredApps(f.service, f.environment);
    expect(f.activeReads()).toBe(2);
    expect(revoked.status === "ready" && revoked.apps).toEqual([]);
  });

  it("checks stale age after a slow failed read, not at request start", async () => {
    const f = catalogFixture();
    f.add("river");
    await listRegisteredApps(f.service, f.environment, { clock: () => 0 });
    f.state.activeThrows = true;
    const times = [59_999, 60_001];
    expect((await listRegisteredApps(f.service, f.environment, { clock: () => times.shift()! })).status).toBe("unavailable");
  });

  it("never serves a shadow or different project snapshot across a mode switch or outage", async () => {
    const f = catalogFixture({ mode: "shadow" });
    f.add("river");
    await listRegisteredApps(f.service, f.environment);
    f.state.activeThrows = true;
    f.environment.ATUM_APP_REGISTRY_MODE = "enforce";
    expect((await listRegisteredApps(f.service, f.environment)).status).toBe("unavailable");
    f.state.activeThrows = false;
    expect((await listRegisteredApps(f.service, f.environment)).status).toBe("ready");
    const trust = JSON.parse(f.environment.ATUM_APP_REGISTRY_TRUST!);
    f.environment.ATUM_APP_REGISTRY_TRUST = JSON.stringify({ ...trust, project: "other-project" });
    f.state.activeThrows = true;
    expect((await listRegisteredApps(f.service, f.environment)).status).toBe("unavailable");
    expect(f.activeReads()).toBe(4);
  });

  it("is unavailable with an invalid trust configuration, and makes no read", async () => {
    const f = catalogFixture();
    f.environment.ATUM_APP_REGISTRY_TRUST = "{}";
    expect(await listRegisteredApps(f.service, f.environment)).toEqual({ status: "unavailable", mode: "enforce", reason: "registry_trust_config_invalid" });
    expect(f.calls).toEqual([]);
  });

  it("counts an unnameable row as a failed read, never a silent drop", async () => {
    const f = catalogFixture();
    f.add("river");
    f.state.rpc = {};
    const service = f.service as unknown as { schema: () => { rpc: (name: string) => Promise<{ data: unknown; error: unknown }> } };
    const original = service.schema;
    (f.service as unknown as { schema: unknown }).schema = () => {
      const inner = original();
      return { ...inner, rpc: async (name: string, args?: unknown) => {
        const result = await (inner.rpc as (n: string, a?: unknown) => Promise<{ data: unknown; error: unknown }>)(name, args);
        return name === "app_registry_active" ? { ...result, data: [...(result.data as unknown[]), { app: { slug: "Bad Slug" } }] } : result;
      } };
    };
    const listing = await listRegisteredApps(f.service, f.environment);
    expect(listing.status === "ready" && [listing.apps.length, listing.unavailable]).toEqual([1, 1]);
  });
});

describe("listRegisteredApps: mode shadow", () => {
  it("serves the bundled listing and records what the snapshot would have listed", async () => {
    const info = vi.spyOn(console, "info").mockImplementation(() => {});
    const f = catalogFixture({ mode: "shadow" });
    const river = f.add("river");
    f.add("lake");
    // The bundle names river: the bundled rule resolves it from the same rows. lake is database-only.
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([river.registration]);
    const listing = await listRegisteredApps(f.service, f.environment);
    expect(listing).toMatchObject({ status: "ready", mode: "shadow", source: "bundled",
      apps: [{ slug: "river", appId: river.appId, resolution: { mode: "shadow", verified: null } }] });
    expect(listing.status === "ready" && listing.apps.length).toBe(1);
    expect(f.activeReads()).toBe(1);
    // lake would be listed by the registry and is not by the bundle: one immediate mismatch line.
    const mismatch = lines().filter(line => line.startsWith("[app-registry] shadow_mismatch"));
    expect(mismatch).toHaveLength(1);
    expect(JSON.parse(mismatch[0]!.slice("[app-registry] shadow_mismatch ".length))).toMatchObject({
      slug: "lake", entry_point: "list", bundled: { status: "not_found" },
      db: { status: "ready", source: "db_approval", key_id: "reg-list-a", generation: 1 },
    });
    // A cached snapshot does not repeat the comparison.
    await listRegisteredApps(f.service, f.environment);
    expect(f.activeReads()).toBe(1);
    flushAppRegistryShadow();
    const counts = JSON.parse(String(info.mock.calls.at(-1)?.[0]).slice("[app-registry] shadow_counts ".length)).counts;
    expect(counts).toEqual(expect.arrayContaining([
      { slug: "river", entry_point: "list", equal: true, count: 1 },
      { slug: "lake", entry_point: "list", equal: false, count: 1 },
    ]));
    info.mockRestore();
  });
});

describe("agentSourceRegistrations (plan 2.6, B6)", () => {
  const moon = configuredAppRegistration("moon", {})!;

  it("falls back to the bundled value when the table is empty, unreadable or there is no client", async () => {
    const f = catalogFixture({ bundled: [moon] });
    const bundled = [{ appId: moon.appId, specialist: { id: "moon" }, agentSources: moon.agentSources }];
    for (const mode of ["shadow", "enforce"]) {
      const env = { ...f.environment, ATUM_APP_REGISTRY_MODE: mode };
      expect(await agentSourceRegistrations(null, env)).toEqual(bundled);
      f.state.rpc.app_agent_sources_read = () => ({ data: [], error: null });
      expect(await agentSourceRegistrations(f.service, env)).toEqual(bundled);
      f.state.rpc.app_agent_sources_read = () => ({ data: null, error: { message: "private" } });
      expect(await agentSourceRegistrations(f.service, env)).toEqual(bundled);
    }
  });

  it("stays bundled-only in off with zero DB calls", async () => {
    const f = catalogFixture({ bundled: [moon] });
    const river = f.add("river");
    const sources = moon.agentSources!.map(source => ({ ...source, revision: source.revision + 1 }));
    f.state.rpc.app_agent_sources_read = () => ({ data: [
      { app_id: river.appId, app_version_id: river.version.id, sources },
    ], error: null });
    expect(await agentSourceRegistrations(f.service, { ...f.environment, ATUM_APP_REGISTRY_MODE: "off" }))
      .toEqual([{ appId: moon.appId, specialist: { id: "moon" }, agentSources: moon.agentSources }]);
    expect(f.calls).toEqual([]);
  });

  it("reads DB sources bound to the exact resolved pin in shadow and enforce, using only a matching bundle on version mismatch", async () => {
    const f = catalogFixture({ bundled: [moon] });
    const river = f.add("river");
    const sources = moon.agentSources!.map(source => ({ ...source, revision: source.revision + 1 }));
    f.state.rpc.app_agent_sources_read = () => ({ data: [
      { app_id: moon.appId, app_version_id: null, sources },
      { app_id: river.appId, app_version_id: river.version.id, sources },
      { app_id: "00000000-0000-4000-8000-0000000000ff", sources: [{ id: "x" }] },
    ], error: null });

    // In enforce: river matches its verified DB pin; invalid moon row is refused without reviving bundled moon.
    expect(await agentSourceRegistrations(f.service, f.environment)).toEqual([
      { appId: river.appId, specialist: { id: "river" }, agentSources: sources },
    ]);
    expect(lines()).toContain("[apps] agent_sources_row_invalid");

    // Version mismatch on river refuses the DB row too.
    f.state.rpc.app_agent_sources_read = () => ({ data: [
      { app_id: river.appId, app_version_id: "00000000-0000-4000-8000-ffffffffffff", sources },
    ], error: null });
    expect(await agentSourceRegistrations(f.service, f.environment)).toEqual([
      { appId: moon.appId, specialist: { id: "moon" }, agentSources: moon.agentSources },
    ]);

    // In shadow: a bundled app whose DB row matches the exact active pin uses the DB row; a DB-only app is excluded.
    const moonEntry = f.add("moon");
    moonEntry.appId = moon.appId;
    moonEntry.app.id = moon.appId;
    moonEntry.version.app_id = moon.appId;
    moonEntry.version.manifest_digest = appRegistrationDigest(moon);
    f.state.rpc.app_agent_sources_read = () => ({ data: [
      { app_id: moon.appId, app_version_id: moonEntry.version.id, sources },
      { app_id: river.appId, app_version_id: river.version.id, sources },
    ], error: null });
    expect(await agentSourceRegistrations(f.service, { ...f.environment, ATUM_APP_REGISTRY_MODE: "shadow" }))
      .toEqual([{ appId: moon.appId, specialist: { id: "moon" }, agentSources: sources }]);

    // The row is stale. Only the bundled template matching the served Moon document can be used.
    f.state.rpc.app_agent_sources_read = () => ({ data: [
      { app_id: moon.appId, app_version_id: "00000000-0000-4000-8000-eeeeeeeeeeee", sources },
    ], error: null });
    expect(await agentSourceRegistrations(f.service, { ...f.environment, ATUM_APP_REGISTRY_MODE: "shadow" }))
      .toEqual([{ appId: moon.appId, specialist: { id: "moon" }, agentSources: moon.agentSources }]);

    // Malformed rows cannot be mistaken for a valid older version.
    for (const rows of [
      [{ app_id: moon.appId, app_version_id: "00000000-0000-4000-0000-eeeeeeeeeeee", sources }],
      [{ app_id: moon.appId, app_version_id: moonEntry.version.id, sources: [{ id: "x" }] }],
      Array(2).fill({ app_id: moon.appId, app_version_id: moonEntry.version.id, sources }),
    ]) {
      f.state.rpc.app_agent_sources_read = () => ({ data: rows, error: null });
      expect(await agentSourceRegistrations(f.service, { ...f.environment, ATUM_APP_REGISTRY_MODE: "shadow" }))
        .toEqual([]);
    }

    // Identity outage throws unavailable; withdrawal drops DB-only river in enforce.
    f.state.rpc.app_agent_sources_read = () => ({ data: [
      { app_id: river.appId, app_version_id: river.version.id, sources },
    ], error: null });
    f.state.identityError = { message: "private" };
    await expect(agentSourceRegistrations(f.service, f.environment)).rejects.toThrow("agent_sources_unavailable");
    f.state.identityError = null;
    f.withdraw("river");
    expect(await agentSourceRegistrations(f.service, f.environment)).toEqual([
      { appId: moon.appId, specialist: { id: "moon" }, agentSources: moon.agentSources },
    ]);
  });

  it("composes with listAgentSources for DB hit, version mismatch, and bundled fallback", async () => {
    const owner = { issuer: "https://mas.test/", subject: "OWNER", principal: "34200000-0000-4000-8000-000000000001" };
    const agent = "34200000-0000-4000-8000-000000000002";
    const f = catalogFixture({ bundled: [moon] });
    const moonEntry = f.add("moon");
    moonEntry.appId = moon.appId;
    moonEntry.app.id = moon.appId;
    moonEntry.version.app_id = moon.appId;
    moonEntry.version.manifest_digest = appRegistrationDigest(moon);
    const dbSources = moon.agentSources!.map(source => ({ ...source, revision: source.revision + 5 }));

    const snapshot = {
      profile: "atum.agent-source-authorities/1",
      ownerPrincipal: owner.principal,
      agentPrincipal: agent,
      gateRevision: 1,
      gates: { google: true, folders: true, messages: true, browser: true, location: true, team_spaces: true },
      authorities: [
        { resolver: "google_owner", availability: "available", connectionRef: `google:${owner.principal}`, scopeRef: `google:${owner.principal}`, authorityRevision: 1 },
        { resolver: "matrix_owner", availability: "available", connectionRef: `matrix:${owner.principal}`, scopeRef: `matrix-owner:${owner.principal}`, authorityRevision: 1 },
        { resolver: "conversation", availability: "available", connectionRef: `matrix:${owner.principal}`, scopeRef: `matrix-room:${"a".repeat(64)}`, authorityRevision: 1 },
        { resolver: "agent_home", availability: "available", connectionRef: "home:34200000-0000-4000-8000-000000000004", scopeRef: "home:34200000-0000-4000-8000-000000000004", authorityRevision: 1 },
        { resolver: "mac_home", availability: "available", deviceServiceId: "34200000-0000-4000-8000-000000000003", connectionRef: "device:34200000-0000-4000-8000-000000000003", scopeRef: "home:34200000-0000-4000-8000-000000000004", authorityRevision: 1 },
        { resolver: "matrix_owner_room", integrationRef: "moon", appId: moon.appId, roomId: "!moon:matrix.test", botUserId: "@app-moon:matrix.test", availability: "available", connectionRef: `matrix:${owner.principal}`, scopeRef: `matrix-room:${"b".repeat(64)}`, authorityRevision: 2 },
      ],
    };
    const project = (mode: string) => listAgentSources({
      rpc: async () => snapshot,
      verifyAppRoom: async () => true,
      registrations: () => agentSourceRegistrations(f.service, { ...f.environment, ATUM_APP_REGISTRY_MODE: mode }),
    }, owner, agent);

    // 1. DB hit in shadow uses the DB revision (revision + 5).
    f.state.rpc.app_agent_sources_read = () => ({ data: [{ app_id: moon.appId, app_version_id: moonEntry.version.id, sources: dbSources }], error: null });
    const hit = await project("shadow");
    expect(hit.admission.sources.find(item => item.descriptor.id === `app:${moon.appId}:chat`)?.descriptor.revision)
      .toBe(moon.agentSources![0]!.revision + 5);

    // 2. Version mismatch uses the matching bundled revision, never the stale row.
    f.state.rpc.app_agent_sources_read = () => ({ data: [{ app_id: moon.appId, app_version_id: "00000000-0000-4000-8000-ffffffffffff", sources: dbSources }], error: null });
    const mismatch = await project("shadow");
    expect(mismatch.admission.sources.find(item => item.descriptor.id === `app:${moon.appId}:chat`)?.descriptor.revision)
      .toBe(moon.agentSources![0]!.revision);

    // 3. Empty DB falls back to bundled Moon revision.
    f.state.rpc.app_agent_sources_read = () => ({ data: [], error: null });
    const fallback = await project("shadow");
    expect(fallback.admission.sources.find(item => item.descriptor.id === `app:${moon.appId}:chat`)?.descriptor.revision)
      .toBe(moon.agentSources![0]!.revision);
  });
});
