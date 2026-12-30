// @vitest-environment node
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { configuredAppRegistration } from "../app-registration";
import { resetCatalogOmissionLog } from "../app-catalog-omission";
import { resetAppManifestIconCache } from "../app-manifest";
import { resetAppRegistryListingCache } from "../app-registry";
import { matrixAppWorkspace } from "../matrix-app-workspace";
import {
  ROSTER_PLACEHOLDER_APPS,
  ROSTER_PLACEHOLDERS_FRESH_MS,
  readRosterPlaceholders,
  resetRosterPlaceholderCache,
  rosterPlaceholderApps,
  rosterPlaceholderCount,
  rosterPlaceholderIconDigests,
} from "../roster-placeholders";
import { rosterPolicyKey, type RosterPolicy } from "../roster-policy";
import { catalogFixture, uuidFor } from "./app-registry-catalog-fixture";

const PUBLIC_ORIGIN = "https://atum.example";
const PUBLIC_DIR = fileURLToPath(new URL("../../../public", import.meta.url));
const ICON_SHA = "a".repeat(64);
const ICON_PATH = `/api/matrix/v1/look-assets/${ICON_SHA}`;

function policyFor(appIds: readonly string[], state: "coming_soon" | "available" = "coming_soon"): RosterPolicy {
  return {
    audience: "public",
    entries: new Map(appIds.map((id, index) => [
      rosterPolicyKey("app", id),
      {
        entry_kind: "app" as const,
        entry_id: id,
        roster_default: true,
        roster_order: 10 + index,
        roster_state: state,
      },
    ])),
  };
}

function dbRow(overrides: Record<string, unknown> = {}) {
  return {
    app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001",
    slug: "vneid",
    placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1101",
    name: { vi: "VNeID DB", en: "VNeID DB" },
    avatar_src: "/specialists/vneid.png",
    updated_at: "2026-12-15T00:00:00+00:00",
    ...overrides,
  };
}

function mockService(responder: () => Promise<{ data: unknown; error: unknown }> | { data: unknown; error: unknown }) {
  const rpc = vi.fn(async (name: string) => {
    if (name !== "app_catalog_placeholders_read") throw new Error(`unexpected rpc ${name}`);
    return await responder();
  });
  return {
    rpc,
    service: { schema: () => ({ rpc }) } as never,
  };
}

let warnings: string[];

beforeEach(() => {
  warnings = [];
  resetRosterPlaceholderCache();
  resetAppRegistryListingCache();
  resetCatalogOmissionLog();
  resetAppManifestIconCache();
  vi.spyOn(console, "warn").mockImplementation((...args) => { warnings.push(args.map(String).join(" ")); });
});

describe("readRosterPlaceholders (Plug-and-Play B6)", () => {
  it("keeps ROSTER_PLACEHOLDER_APPS in exact parity with scripts/seed-app-registry-catalog-data.mjs", async () => {
    const repoRoot = fileURLToPath(new URL("../../../../..", import.meta.url));
    const { stdout } = await promisify(execFile)(process.execPath, [
      "scripts/seed-app-registry-catalog-data.mjs",
      "--operator", "parity-check",
    ], { cwd: repoRoot });
    const plan = JSON.parse(stdout) as { placeholders: Array<{ payload: unknown }> };
    const fromShell = ROSTER_PLACEHOLDER_APPS.map(row => ({
      app_id: row.app_id,
      slug: row.app,
      placeholder_version_id: row.app_version_id,
      name: { vi: row.name.vi, en: row.name.en },
      avatar_src: row.avatarSrc,
    }));
    expect(plan.placeholders.map(entry => entry.payload)).toEqual(fromShell);
  });

  it("skips DB reads in off (and unset) mode and returns ROSTER_PLACEHOLDER_APPS unchanged", async () => {
    const { service, rpc } = mockService(() => ({ data: [dbRow()], error: null }));
    for (const env of [{}, { ATUM_APP_REGISTRY_MODE: "off" }]) {
      const result = await readRosterPlaceholders(service, env);
      expect(result).toEqual({ source: "bundled", rows: ROSTER_PLACEHOLDER_APPS });
    }
    expect(rpc).not.toHaveBeenCalled();
  });

  it("reads DB rows in shadow and enforce, caches for the TTL window, and deduplicates concurrent reads", async () => {
    let now = 1_000_000;
    let release!: () => void;
    const gate = new Promise<void>(resolve => { release = resolve; });
    const row = dbRow({
      app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a2001",
      slug: "db-future",
      placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a2101",
      name: { vi: "Tương lai", en: "Future DB" },
      avatar_src: ICON_PATH,
    });
    const { service, rpc } = mockService(async () => {
      await gate;
      return { data: [row], error: null };
    });

    const enforceEnv = { ATUM_APP_REGISTRY_MODE: "enforce" };
    const firstPromise = readRosterPlaceholders(service, enforceEnv, { clock: () => now });
    const concurrentPromise = readRosterPlaceholders(service, enforceEnv, { clock: () => now });
    release();
    const [first, concurrent] = await Promise.all([firstPromise, concurrentPromise]);
    expect(rpc).toHaveBeenCalledTimes(1);
    expect(first.source).toBe("database");
    expect(concurrent).toEqual(first);
    expect(first.rows).toEqual([{
      app: "db-future",
      app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a2001",
      app_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a2101",
      name: { vi: "Tương lai", en: "Future DB" },
      avatarSrc: ICON_PATH,
    }]);

    // Cached within TTL
    now += ROSTER_PLACEHOLDERS_FRESH_MS - 1;
    const cached = await readRosterPlaceholders(service, enforceEnv, { clock: () => now });
    expect(cached.source).toBe("database_cached");
    expect(rpc).toHaveBeenCalledTimes(1);

    // Refreshed after TTL expires
    now += 2;
    const refreshed = await readRosterPlaceholders(service, enforceEnv, { clock: () => now });
    expect(refreshed.source).toBe("database");
    expect(rpc).toHaveBeenCalledTimes(2);

    // Shadow uses its own cache key and also reads from DB
    const shadow = await readRosterPlaceholders(service, { ATUM_APP_REGISTRY_MODE: "shadow" }, { clock: () => now });
    expect(shadow.source).toBe("database");
    expect(rpc).toHaveBeenCalledTimes(3);
  });

  it("falls back to ROSTER_PLACEHOLDER_APPS when the table is empty or the read fails", async () => {
    const env = { ATUM_APP_REGISTRY_MODE: "enforce" };
    const empty = mockService(() => ({ data: [], error: null }));
    expect(await readRosterPlaceholders(empty.service, env)).toEqual({
      source: "fallback_empty",
      rows: ROSTER_PLACEHOLDER_APPS,
    });
    expect(warnings).toContain("[apps] catalog_placeholders_empty fallback=bundled");

    resetRosterPlaceholderCache();
    warnings = [];
    const errored = mockService(() => ({ data: null, error: { message: "private" } }));
    expect(await readRosterPlaceholders(errored.service, env)).toEqual({
      source: "fallback_error",
      rows: ROSTER_PLACEHOLDER_APPS,
    });
    expect(warnings).toContain("[apps] catalog_placeholders_read_failed fallback=bundled");

    // Failed reads are not cached so recovery takes effect on the next call
    const threw = mockService(() => { throw new Error("network"); });
    expect(await readRosterPlaceholders(threw.service, env)).toEqual({
      source: "fallback_error",
      rows: ROSTER_PLACEHOLDER_APPS,
    });
    expect(await readRosterPlaceholders(null, env)).toEqual({
      source: "fallback_error",
      rows: ROSTER_PLACEHOLDER_APPS,
    });
  });

  it("clears a synchronous read failure and never serves expired rows after an error or malformed refresh", async () => {
    let now = 0;
    const env = { ATUM_APP_REGISTRY_MODE: "enforce" };
    const read = (service: never) => readRosterPlaceholders(service, env, { clock: () => now });
    const broken = { schema: () => { throw new Error("unavailable"); } } as never;
    expect((await read(broken)).source).toBe("fallback_error");
    const good = mockService(() => ({ data: [dbRow()], error: null }));
    expect((await read(good.service)).source).toBe("database");
    now += 15_000;
    expect((await read(broken)).rows).toBe(ROSTER_PLACEHOLDER_APPS);
    const malformed = mockService(() => ({ data: [dbRow({ slug: "1future" })], error: null }));
    expect((await read(malformed.service)).rows).toEqual([]);
  });

  it("rejects malformed and colliding DB rows fail-closed", async () => {
    const env = { ATUM_APP_REGISTRY_MODE: "enforce" };
    const valid = dbRow();
    const structurallyMalformed = [
      null,
      "not-an-object",
      dbRow({ app_id: "not-a-uuid", slug: "bad1" }),
      dbRow({ slug: "1future" }),
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-0b7e-0d5c2f9a1010", slug: "wrong-variant" }),
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1010", placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1010", slug: "same-id" }),
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1011", placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1111", slug: "Bad_Slug" }),
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1012", placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1112", slug: "missing-en", name: { vi: "Chỉ VI" } }),
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1013", placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1113", slug: "blank-name", name: { vi: "   ", en: "Ok" } }),
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1014", placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1114", slug: "external-url", avatar_src: "https://evil.example/icon.png" }),
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1015", placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1115", slug: "traversal", avatar_src: "/specialists/..foo.png" }),
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1016", placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1116", slug: "extra-key", extra: true }),
    ];
    const colliding = [
      // Duplicate slug and cross-colliding app_id/version_id against `valid`
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1017", placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1117", slug: "vneid" }),
      dbRow({ app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1101", placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1118", slug: "cross-collision" }),
    ];

    const mixed = mockService(() => ({ data: [valid, ...structurallyMalformed, ...colliding], error: null }));
    const result = await readRosterPlaceholders(mixed.service, env);
    expect(result.source).toBe("database");
    expect(result.rows).toHaveLength(1);
    expect(result.rows[0]?.app).toBe("vneid");
    expect(warnings.filter(line => line === "[apps] catalog_placeholder_row_invalid")).toHaveLength(
      structurallyMalformed.length + colliding.length,
    );

    // Non-empty DB with ONLY malformed rows fails closed to [] (never revives bundled rows)
    resetRosterPlaceholderCache();
    const allBad = mockService(() => ({ data: structurallyMalformed, error: null }));
    const emptyResult = await readRosterPlaceholders(allBad.service, env);
    expect(emptyResult).toEqual({ source: "database", rows: [] });
  });
});

describe("rosterPlaceholderApps + rosterPlaceholderCount metadata and icon safety (B6)", () => {
  it("counts and renders the exact resolved placeholder rows and preserves Skinexa legacy fallback + cross-app_id isolation", () => {
    const skinexaReg = structuredClone(configuredAppRegistration("skinexa", {})!);
    const dbPlaceholders = [
      {
        app: "skinexa",
        app_id: skinexaReg.appId,
        app_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1105",
        name: { vi: "Skinexa DB", en: "Skinexa DB" },
        avatarSrc: "/specialists/skinexa-logo-full-canvas.png",
      },
      {
        app: "custom-placeholder",
        app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a9001",
        app_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a9101",
        name: { vi: "Thử nghiệm", en: "Custom DB" },
        avatarSrc: ICON_PATH,
      },
    ] as const;

    const policy = policyFor(dbPlaceholders.map(p => p.app_id));
    expect(rosterPlaceholderCount(policy, dbPlaceholders)).toBe(2);
    expect(rosterPlaceholderIconDigests(policy, dbPlaceholders, {})).toEqual([ICON_SHA]);

    // 1. Skinexa uses bundled legacy seed when unpinned; custom-placeholder uses DB row & approved icon
    const approvedIcons = {
      status: "ready" as const,
      assets: new Map([[ICON_SHA, { mime: "image/png", bytes: 4096, approvedAppIds: new Set([dbPlaceholders[1].app_id]) }]]),
    };
    const apps = rosterPlaceholderApps(policy, PUBLIC_ORIGIN, PUBLIC_DIR, {}, undefined, dbPlaceholders, approvedIcons);
    expect(apps).toHaveLength(2);
    expect(apps[0]).toMatchObject({
      app: "skinexa",
      name: skinexaReg.presentation!.name,
      subtitle: skinexaReg.presentation!.subtitle,
      description: skinexaReg.presentation!.description,
    });
    expect(apps[1]).toMatchObject({
      app: "custom-placeholder",
      name: { vi: "Thử nghiệm", en: "Custom DB" },
      icon: { url: `${PUBLIC_ORIGIN}${ICON_PATH}`, sha256: ICON_SHA },
    });

    // 2. Unapproved or cross-app content-addressed icon resolves to null (never trusted blindly)
    const wrongAppIcons = {
      status: "ready" as const,
      assets: new Map([[ICON_SHA, { mime: "image/png", bytes: 4096, approvedAppIds: new Set([skinexaReg.appId]) }]]),
    };
    const unapproved = rosterPlaceholderApps(policy, PUBLIC_ORIGIN, PUBLIC_DIR, {}, undefined, dbPlaceholders, wrongAppIcons);
    expect(unapproved[1]?.icon).toBeNull();
    const noMetadata = rosterPlaceholderApps(policy, PUBLIC_ORIGIN, PUBLIC_DIR, {}, undefined, dbPlaceholders, undefined);
    expect(noMetadata[1]?.icon).toBeNull();

    // 3. Resolved registration wins over bundled seed only when appId matches; cross-app_id never leaks
    const pinnedOverride = structuredClone(skinexaReg);
    pinnedOverride.presentation = { ...pinnedOverride.presentation!, name: { vi: "Pinned VI", en: "Pinned EN" } };
    const withPinned = rosterPlaceholderApps(
      policy, PUBLIC_ORIGIN, PUBLIC_DIR, {}, new Map([["skinexa", pinnedOverride]]), dbPlaceholders, approvedIcons,
    );
    expect(withPinned[0]?.name).toEqual({ vi: "Pinned VI", en: "Pinned EN" });

    const spoofed = structuredClone(skinexaReg);
    spoofed.appId = "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9affff";
    spoofed.presentation = { ...spoofed.presentation!, name: { vi: "Spoofed", en: "Spoofed" } };
    const withSpoofed = rosterPlaceholderApps(
      policy, PUBLIC_ORIGIN, PUBLIC_DIR, {}, new Map([["skinexa", spoofed]]), dbPlaceholders, approvedIcons,
    );
    expect(withSpoofed[0]?.name).toEqual({ vi: "Skinexa DB", en: "Skinexa DB" });
  });

  it.each([
    { mode: "enforce", active: 99, count: 3, expectedReal: 99 },
    { mode: "enforce", active: 2, count: 103, expectedReal: 0 },
    { mode: "shadow", active: 0, count: 103, expectedReal: 0 },
  ])("budgets $count DB rows against $active active apps in $mode before parsing", async ({ mode, active, count, expectedReal }) => {
    const f = catalogFixture({ mode, bundled: [] });
    for (let i = 1; i <= active; i++) f.add(`river${i}`);
    const rows = Array.from({ length: count }, (_, i) => dbRow({
      app_id: active && i === 1 ? uuidFor(10_000, 2) : uuidFor(90_000, i),
      slug: active && i === 0 ? "river1" : `future${i}`,
      placeholder_version_id: uuidFor(91_000, i),
      avatar_src: null,
    }));
    f.state.rpc.check_rate_limit = () => ({ data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null });
    f.state.rpc.roster_policy_effective = () => ({ data: {
      audience: "public", entries: [...policyFor(rows.map(row => row.app_id)).entries.values()],
    }, error: null });
    f.state.rpc.matrix_app_connection_states_batch = args => ({
      data: Object.fromEntries(((args.target_app_ids as string[]) ?? []).map(id => [id, {
        state: "never_linked", readiness: "not_linked", connection_required: true, available: true,
      }])),
      error: null,
    });
    f.state.rpc.matrix_app_connection_state = () => ({
      data: { state: "never_linked", readiness: "not_linked", connection_required: true, available: true }, error: null,
    });
    f.state.rpc.app_catalog_placeholders_read = () => ({ data: rows, error: null });
    const workspace = matrixAppWorkspace(() => f.service, () => ({
      NODE_ENV: "test", ...f.environment, ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true",
      ATUM_APP_LAUNCH_ISSUER_ORIGIN: PUBLIC_ORIGIN,
    }));
    const owner = { principal: uuidFor(1, 42), issuer: "https://mas.example/", subject: "owner" } as never;
    const catalog = await workspace(owner, "apps", undefined, new Request(PUBLIC_ORIGIN), "desktop") as {
      apps: Array<{ app: string; app_version_id: string }>;
    };
    expect(catalog.apps).toHaveLength(100);
    expect(catalog.apps.filter(app => app.app_version_id.startsWith("00020000"))).toHaveLength(expectedReal);
    if (active) expect(catalog.apps.some(app => app.app === "future1")).toBe(false);
  });

  it("integrates with matrixAppWorkspace in enforce mode: DB placeholders reserve budget and share one look_assets_exist batch", async () => {
    const f = catalogFixture({ mode: "enforce" });
    const appIconSha = "b".repeat(64);
    f.add("river", { rosterOrder: 1, avatarSrc: `/api/matrix/v1/look-assets/${appIconSha}` });

    const dbPlaceholder = dbRow({
      app_id: uuidFor(99_000, 1),
      slug: "db-only-placeholder",
      placeholder_version_id: uuidFor(99_100, 1),
      name: { vi: "DB Placeholder VI", en: "DB Placeholder EN" },
      avatar_src: ICON_PATH,
    });

    const principal = "13900000-0000-4000-8000-000000000009";
    const owner = { principal, issuer: "https://mas.example/", subject: "owner" } as never;
    f.state.rpc.check_rate_limit = () => ({ data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null });
    f.state.rpc.roster_policy_effective = () => ({
      data: {
        audience: "public",
        entries: [{
          entry_kind: "app",
          entry_id: dbPlaceholder.app_id,
          roster_default: true,
          roster_order: 2,
          roster_state: "coming_soon",
        }],
      },
      error: null,
    });
    f.state.rpc.matrix_app_connection_states_batch = args => ({
      data: Object.fromEntries(((args.target_app_ids as string[]) ?? []).map(id => [id, {
        state: "never_linked", readiness: "not_linked", connection_required: true, available: true,
      }])),
      error: null,
    });
    f.state.rpc.matrix_app_connection_state = () => ({
      data: { state: "never_linked", readiness: "not_linked", connection_required: true, available: true },
      error: null,
    });
    f.state.rpc.app_catalog_placeholders_read = () => ({ data: [dbPlaceholder], error: null });
    f.state.rpc.look_assets_exist = (args) => {
      const requested = (args.p_sha256 as string[]) ?? [];
      const rows = [];
      if (requested.includes(appIconSha)) {
        rows.push({ sha256: appIconSha, mime: "image/png", bytes: 2048, approvals: [{ publisher_kind: "app", app_id: uuidFor(10_000, 1) }] });
      }
      if (requested.includes(ICON_SHA)) {
        rows.push({ sha256: ICON_SHA, mime: "image/png", bytes: 4096, approvals: [{ publisher_kind: "app", app_id: dbPlaceholder.app_id }] });
      }
      return { data: rows, error: null };
    };

    const workspace = matrixAppWorkspace(() => f.service, () => ({
      NODE_ENV: "test",
      ...f.environment,
      ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true",
      ATUM_APP_LAUNCH_ISSUER_ORIGIN: PUBLIC_ORIGIN,
    }));

    const catalog = await workspace(owner, "apps", undefined, new Request(`${PUBLIC_ORIGIN}/api/matrix/v1/apps`), "desktop") as {
      apps: Array<{ app: string; app_id: string; icon: { url: string; sha256: string } | null }>;
    };
    expect(catalog.apps.map(app => app.app)).toEqual(["river", "db-only-placeholder"]);
    expect(catalog.apps[1]).toMatchObject({
      app: "db-only-placeholder",
      app_id: dbPlaceholder.app_id,
      icon: { url: `${PUBLIC_ORIGIN}${ICON_PATH}`, sha256: ICON_SHA },
    });
    // One batched look_assets_exist call covered both the registered app icon and the placeholder icon.
    const iconCalls = f.calls.filter(call => call.name === "look_assets_exist");
    expect(iconCalls).toHaveLength(1);
    expect(iconCalls[0]?.args.p_sha256).toEqual([ICON_SHA, appIconSha].sort());
    expect(f.calls.filter(call => call.name === "app_catalog_placeholders_read")).toHaveLength(1);
  });
});
