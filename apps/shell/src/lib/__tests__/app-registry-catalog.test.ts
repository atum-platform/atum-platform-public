// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { AppCatalogSchema } from "@atum/protocol";

import { appIdentityBySlug, resetAppRegistryListingCache, APP_REGISTRY_LISTING_STALE_MS } from "../app-registry";
import { resetCatalogOmissionLog } from "../app-catalog-omission";
import { resetAppManifestIconCache } from "../app-manifest";
import { matrixAppWorkspace } from "../matrix-app-workspace";
import { matrixAppLinks } from "../matrix-app-links";
import { MatrixAuthorityError } from "../matrix-authority";
import { resolveDisconnectableApp, resolveMemberIdentityApps } from "../app-connections";
import { catalogFixture, type CatalogFixture } from "./app-registry-catalog-fixture";

/**
 * Plug-and-play B4: the Matrix catalog over `listRegisteredApps` in `enforce`, and the
 * typed identity lookups through the desktop and Matrix link handlers (plan 2.5, 2.6).
 */

const principal = "13800000-0000-4000-8000-000000000001";
const userId = "13800000-0000-4000-8000-000000000002";
const ICON = "c".repeat(64);
const owner = { principal, issuer: "https://mas.example/", subject: "owner" } as never;

let warn: { mock: { calls: unknown[][] }; mockRestore: () => void };
beforeEach(() => {
  resetAppRegistryListingCache();
  resetCatalogOmissionLog();
  resetAppManifestIconCache();
  warn = vi.spyOn(console, "warn").mockImplementation(() => {});
});
afterEach(() => warn.mockRestore());
const lines = () => warn.mock.calls.map(call => String(call[0]));

const botRow = (slug: string) => ({ slug, v: 1, user_id: `@app-${slug}:atumplatform.com`, handle: `${slug}_bot`,
  display_name: slug, avatar: { url: `https://api.atumplatform.com/specialists/${slug}-bot.png`, sha256: "a".repeat(64) },
  device_generation: 1, device: null, state: "paused", groups: true, consent: "required", disclosure_version: 1,
  open_route_id: "chat", open_shared_memory: true, purchase_route_id: "chat", transport_mode: "bot_api" });

/** The per-owner reads a signed-in catalog makes, on top of the registry fixture. */
function withOwnerReads(f: CatalogFixture, bots: unknown[] = []) {
  f.environment.ATUM_MATRIX_APP_WORKSPACE_ENABLED = "true";
  f.environment.ATUM_APP_LAUNCH_ISSUER_ORIGIN = "https://atum.example";
  f.state.rpc.check_rate_limit = () => ({ data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null });
  f.state.rpc.roster_policy_effective = () => ({ data: { audience: "public", entries: [] }, error: null });
  f.state.rpc.matrix_app_connection_state = () => ({ data: { state: "never_linked", readiness: "not_linked",
    connection_required: true, available: true }, error: null });
  f.state.rpc.matrix_app_connection_states_batch = args => ({
    data: Object.fromEntries(((args.target_app_ids as string[]) ?? []).map(id => [id, {
      state: "never_linked", readiness: "not_linked", connection_required: true, available: true,
    }])),
    error: null,
  });
  f.state.rpc.app_bot_catalog = () => ({ data: bots, error: null });
  f.state.rpc.look_assets_exist = args => ({ data: (args.p_sha256 as string[]).includes(ICON) ? [{ sha256: ICON, mime: "image/png",
    bytes: 2048, approvals: [{ publisher_kind: "app", app_id: f.apps.get("river")!.appId }] }] : [], error: null });
  const catalog = matrixAppWorkspace(() => f.service, () => f.environment as NodeJS.ProcessEnv);
  return async () => catalog(owner, "apps", undefined, new Request("https://atum.example/api/matrix/v1/apps"), "desktop");
}

describe("Matrix catalog over listRegisteredApps (enforce)", () => {
  it("serves a database-only app, in roster order, with its content-addressed icon, from one snapshot", async () => {
    const f = catalogFixture();
    f.add("river", { rosterOrder: 2, avatarSrc: `/api/matrix/v1/look-assets/${ICON}` });
    f.add("delta", { rosterOrder: 1 });
    const read = withOwnerReads(f);
    const catalog = AppCatalogSchema.parse(await read());
    expect(catalog.apps.map(app => app.app)).toEqual(["delta", "river"]);
    expect(catalog.apps[1]!.icon).toEqual({ url: `https://atum.example/api/matrix/v1/look-assets/${ICON}`, sha256: ICON });
    expect(catalog.apps[0]!.icon).toBeNull();
    const names = f.rpcNames();
    // One snapshot, one batched icon read, one batched connection-state read; no per-slug resolution, no declaration read, no table read.
    expect(names.filter(name => name === "app_registry_active")).toHaveLength(1);
    expect(names.filter(name => name === "look_assets_exist")).toHaveLength(1);
    expect(names.filter(name => name === "matrix_app_connection_states_batch")).toHaveLength(1);
    expect(names).not.toContain("matrix_app_connection_state");
    expect(names).not.toContain("app_registry_resolve");
    expect(names.some(name => name.endsWith("_declaration"))).toBe(false);
    expect(f.tableReads).toEqual([]);
  });

  it("reads the owner's bot catalog once per listing; one malformed row omits only its app (bot_row_invalid)", async () => {
    const f = catalogFixture();
    f.add("river");
    f.add("delta");
    f.environment.ATUM_APP_BOTS_ENABLED = "true";
    const read = withOwnerReads(f, [botRow("river"), { ...botRow("delta"), transport_mode: "future_transport", user_id: null }]);
    const catalog = AppCatalogSchema.parse(await read());
    expect(catalog.apps.map(app => app.app)).toEqual(["river"]);
    expect(f.rpcNames().filter(name => name === "app_bot_catalog")).toHaveLength(1);
    expect(f.calls.find(call => call.name === "app_bot_catalog")!.args).toEqual({ p_principal: principal });
    expect(lines()).toContain("[apps] catalog_omitted app=delta reason=bot_row_invalid");
  });

  it("never leaks an unapproved icon via the bot avatar and never treats a malformed catalog as empty", async () => {
    const f = catalogFixture();
    const path = `/api/matrix/v1/look-assets/${ICON}`;
    f.add("river", { avatarSrc: path });
    f.add("delta", { avatarSrc: path });
    f.environment.ATUM_APP_BOTS_ENABLED = "true";
    const read = withOwnerReads(f, ["river", "delta"].map(slug => ({ ...botRow(slug), avatar: { url: path, sha256: ICON } })));
    const catalog = AppCatalogSchema.parse(await read());
    expect(catalog.apps[0]?.bot?.avatar.sha256).toBe(ICON);
    expect(catalog.apps[1]).toMatchObject({ app: "delta", icon: null, bot: null });
    f.state.rpc.app_bot_catalog = () => ({ data: null, error: null });
    await expect(read()).rejects.toMatchObject({ status: 503 });
  });

  it("uses one shadow snapshot and compares exactly the bundled pin served", async () => {
    const f = catalogFixture({ mode: "shadow" });
    const river = f.add("river");
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([river.registration]);
    expect(AppCatalogSchema.parse(await withOwnerReads(f)()).apps[0]?.app_version_id).toBe(river.version.id);
    expect(f.activeReads()).toBe(1);
    expect(f.rpcNames()).not.toContain("app_registry_resolve");
    expect(f.tableReads.map(read => read.table)).toEqual(["apps", "app_versions"]);
  });

  it("is 503 when the bot catalog read fails, and when the snapshot outage outlives 60 seconds", async () => {
    const f = catalogFixture();
    f.add("river");
    f.environment.ATUM_APP_BOTS_ENABLED = "true";
    const read = withOwnerReads(f);
    f.state.rpc.app_bot_catalog = () => ({ data: null, error: { message: "private" } });
    await expect(read()).rejects.toMatchObject({ status: 503 });
    f.state.rpc.app_bot_catalog = () => ({ data: [], error: null });
    expect(AppCatalogSchema.parse(await read()).apps).toHaveLength(1);

    // The snapshot cache uses the real clock here; age it by hand.
    vi.useFakeTimers({ toFake: ["Date"] });
    try {
      vi.setSystemTime(Date.now() + 20_000);
      f.state.activeError = { message: "private" };
      expect(AppCatalogSchema.parse(await read()).apps).toHaveLength(1);
      vi.setSystemTime(Date.now() + APP_REGISTRY_LISTING_STALE_MS);
      const failure = await read().catch((error: unknown) => error) as MatrixAuthorityError;
      expect(failure).toBeInstanceOf(MatrixAuthorityError);
      expect(failure.status).toBe(503);
    } finally {
      vi.useRealTimers();
    }
  });

  it("is 503 when the listing is empty only because reads failed, and an empty list otherwise", async () => {
    const f = catalogFixture();
    const read = withOwnerReads(f);
    expect(AppCatalogSchema.parse(await read()).apps).toEqual([]);
    resetAppRegistryListingCache();
    f.add("river");
    f.apps.get("river")!.served.launch = { ...f.apps.get("river")!.served.launch!, path: "/elsewhere" };
    await expect(read()).rejects.toMatchObject({ status: 503 });
  });
});

/**
 * Typed identity lookups (plan 2.6) through both link lanes: the desktop identity routes'
 * resolvers and the Matrix link adapter. A disabled database-only app is known by identity,
 * so its link can still be withdrawn; unknown is "not found"; a failed read is 503.
 */
describe("link status and withdrawal by identity, in both lanes", () => {
  function lanes(mode: "off" | "enforce") {
    const f = catalogFixture({ mode });
    const river = f.add("river");
    f.state.rpc.app_owner_link_states = () => ({ data: [{ app_id: river.appId, state: "linked" }], error: null });
    f.state.rpc.member_disconnect_app_account = args => ({ data: args.target_app_id === river.appId ? { state: "unlinked" } : null, error: null });
    f.state.rpc.app_link_state = () => ({ data: { state: "linked" }, error: null });
    f.state.rpc.matrix_member_disconnect_app_account = args => ({ data: args.target_app_id === river.appId ? { state: "unlinked" } : null, error: null });
    f.state.rpc.matrix_app_connection_state = () => ({ data: { state: "linked", readiness: "ready", connection_required: true, available: false }, error: null });
    f.state.rpc.matrix_app_link_status = () => ({ data: { state: "none" }, error: null });
    const rpc = async (name: string, args: Record<string, unknown>) => {
      f.calls.push({ name, args });
      const result = f.state.rpc[name]?.(args);
      if (!result || result.error) throw new MatrixAuthorityError(503);
      return result.data;
    };
    const matrix = matrixAppLinks(rpc as never, async () => ({ status: "feature_unavailable" }), () => true,
      slug => appIdentityBySlug(slug, f.service, f.environment));
    const desktopDisconnect = (slug: string) => resolveDisconnectableApp(slug, userId, f.service, f.environment);
    const matrixDisconnect = (slug: string) => matrix(owner, { kind: "app", slug, action: "disconnect" } as never, {}, "desktop");
    return { f, river, desktopDisconnect, matrixDisconnect, matrix };
  }

  it.each(["off", "enforce"] as const)("withdraws a link to a disabled database-only app (mode %s)", async mode => {
    const { f, river, desktopDisconnect, matrixDisconnect } = lanes(mode);
    river.app = { ...river.app, status: "disabled" };
    expect(await desktopDisconnect("river")).toEqual({ status: "ready",
      app: { slug: "river", appId: river.appId, displayName: "river" } });
    expect(await matrixDisconnect("river")).toEqual({ state: "unlinked" });
    expect(f.calls.find(call => call.name === "matrix_member_disconnect_app_account")!.args)
      .toEqual({ target_principal: principal, target_app_id: river.appId });
    // Withdrawal never touches the listing or its cache.
    expect(f.activeReads()).toBe(0);
    expect(f.rpcNames()).not.toContain("app_registry_resolve");
  });

  it("withdraws when the app's current approval was withdrawn (enforce), and when its feature was removed", async () => {
    const { f, river, desktopDisconnect, matrixDisconnect } = lanes("enforce");
    f.withdraw("river");
    expect(await desktopDisconnect("river")).toMatchObject({ status: "ready", app: { appId: river.appId } });
    expect(await matrixDisconnect("river")).toEqual({ state: "unlinked" });
    // Feature removed: the served version has no connection lane. A member who is linked can
    // still withdraw (desktop decides by the link state); the Matrix lane never asks capability.
    const lake = f.add("lake", { connection: null });
    f.state.rpc.app_link_state = () => ({ data: { state: "linked" }, error: null });
    f.state.rpc.matrix_member_disconnect_app_account = args => ({ data: args.target_app_id === lake.appId ? { state: "unlinked" } : null, error: null });
    expect(await desktopDisconnect("lake")).toMatchObject({ status: "ready", app: { appId: lake.appId } });
    expect(await matrixDisconnect("lake")).toEqual({ state: "unlinked" });
    // Never linked and no lane: nothing to withdraw, so the desktop lane conceals it.
    f.state.rpc.app_link_state = () => ({ data: { state: "never_linked" }, error: null });
    expect(await desktopDisconnect("lake")).toEqual({ status: "not_found" });
  });

  it("reads disabled MAS links without making the app available", async () => {
    const { f, river, matrix } = lanes("enforce");
    river.app = { ...river.app, status: "disabled" };
    f.state.rpc.matrix_app_connection_state = () => ({ data: { state: "unavailable", reason: "app_inactive" }, error: null });
    const read = () => matrix(owner, { kind: "app", slug: "river", action: "connection" } as never, undefined, "desktop");
    await expect(read()).resolves.toMatchObject({ connection: { state: "linked", available: false, readiness: "unavailable" } });
    f.state.rpc.app_owner_link_states = () => ({ data: [{ app_id: river.appId, state: "unlinked" }], error: null });
    await expect(read()).resolves.toMatchObject({ connection: { state: "unlinked", available: false } });
    f.state.rpc.app_owner_link_states = () => ({ data: null, error: { message: "offline" } });
    await expect(read()).rejects.toMatchObject({ status: 503 });
  });

  it("is not found for an unknown app in both lanes", async () => {
    const { desktopDisconnect, matrixDisconnect } = lanes("enforce");
    expect(await desktopDisconnect("nowhere")).toEqual({ status: "not_found" });
    await expect(matrixDisconnect("nowhere")).rejects.toMatchObject({ status: 403 });
  });

  it("is 503, never 'no such app', when the identity read fails, in both lanes", async () => {
    const { f, desktopDisconnect, matrixDisconnect } = lanes("enforce");
    f.state.identityError = { message: "private" };
    expect(await desktopDisconnect("river")).toEqual({ status: "temporarily_unavailable" });
    await expect(matrixDisconnect("river")).rejects.toMatchObject({ status: 503 });
  });

  it.each(["off", "enforce"] as const)("reads owner links outside the listing, even if cached before registration (%s)", async mode => {
    const { f, river } = lanes(mode);
    f.withdraw("river");
    expect(await resolveMemberIdentityApps(userId, f.service, f.environment)).toEqual({ status: "ready",
      apps: [{ slug: "river", appId: river.appId, displayName: "App river", state: "linked" }] });
    const lake = f.add("lake", { connection: null });
    lake.app = { ...lake.app, status: "disabled", active_version_id: null };
    f.state.rpc.app_owner_link_states = args => ({ data: args.target_user_id === userId
      ? [{ app_id: lake.appId, state: "linked" }, { app_id: river.appId, state: "unlinked" }] : [], error: null });
    expect(await resolveMemberIdentityApps(userId, f.service, f.environment)).toEqual({ status: "ready",
      apps: [{ slug: "lake", appId: lake.appId, displayName: "App lake", state: "linked" }] });
    expect(await resolveMemberIdentityApps(principal, f.service, f.environment)).toEqual({ status: "ready", apps: [] });
    f.state.identityError = { message: "private" };
    expect(await resolveMemberIdentityApps(userId, f.service, f.environment)).toEqual({ status: "temporarily_unavailable" });
  });
});
