// @vitest-environment node
import { fileURLToPath } from "node:url";
import { readFile, stat } from "node:fs/promises";
import sharp from "sharp";
import { describe, expect, it, vi } from "vitest";
// @ts-ignore -- pg is present in the repository install; the declaration package is not.
import { Client } from "pg";
vi.mock("server-only", () => ({}));
import { APP_CATALOG_PROFILE, APP_INTAKE_DIRECT_PROFILE, APP_INTAKE_NEGOTIATION_HEADER, APP_HISTORY_PROFILE, APP_WORKSPACE_PROFILE, AppCatalogSchema, AppWorkspaceSchema } from "@atum/protocol";
import { appRegistrations, configuredAppRegistration, appRegistrationDigest } from "../app-registration";
import { matrixAppWorkspace } from "../matrix-app-workspace";
import { matrixDomainHandler, type MatrixAppWorkspaceResource } from "../matrix-authority";
import { launchCodeHash } from "../app-launch";
import { resetCatalogOmissionLog } from "../app-catalog-omission";
import { ROSTER_PLACEHOLDER_APPS, rosterPlaceholderApps } from "../roster-placeholders";
import { rosterPolicyKey } from "../roster-policy";

const principal = "13800000-0000-4000-8000-000000000001";
const peer = "13800000-0000-4000-8000-000000000002";
const version = "13800000-0000-4000-8000-000000000011";
const installation = "13800000-0000-4000-8000-000000000013";
const subject = `ps_${"a".repeat(43)}`;
function fixture(seed?: { registration: NonNullable<ReturnType<typeof configuredAppRegistration>>; slug: string },
  options: { recorder?: boolean } = {}) {
  const registration = structuredClone(seed?.registration ?? configuredAppRegistration("moon", {})!);
  const slug = seed?.slug ?? "river";
  if (!seed) {
    registration.appId = "13800000-0000-4000-8000-000000000010";
    registration.specialist.id = "river";
    registration.specialist.name = "River";
    registration.specialist.avatarSrc = null;
    registration.presentation = { affiliation: "partner", roster_default: true, name: { en: "River", fr: "Rivière" }, description: { en: "A neutral app" } };
    registration.surface = { web_origin: "https://river.example", panel_menu: [
      { id: "home", label_en: "Home", label_vi: "Trang chính", icon: "future-icon", path: "/embedded" },
    ], composer_actions: [] };
  }
  const environment: NodeJS.ProcessEnv = { NODE_ENV: "test", ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true", ATUM_APP_LAUNCH_ENABLED: "true",
    ATUM_APP_LAUNCH_ISSUER_ORIGIN: "https://atum.example", ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([registration]),
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ river: { platform_to_app: ["provider-secret"] } }) };
  const state = { available: true, state: "linked", readiness: "ready", registryError: false, rpcError: "", issueError: "", rateAllowed: true,
    activeVersion: version, approvedDigest: appRegistrationDigest(registration), declarationVersion: version, declarationPath: "/atum/launch", launchProfile: "atum.app-launch/1", embed: null as unknown, landingPath: "/atum/launch", sessionRoutes: ["home"], active: true,
    runtimeKind: "remote", roomProfile: null as string | null, clockOffset: 0, tier: "unverified" as string | undefined,
    historyConsent: "accepted" as "accepted" | "required" | "revoked",
    deniedBuckets: new Set<string>(), bots: [] as unknown[],
    looks: [] as unknown[], panelDeclaration: null as unknown,
    rosterByPrincipal: {} as Record<string, unknown>, rosterError: "",
    personRecorded: !options.recorder, masDown: false, recordDown: false };
  const events: string[] = [];
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    if (name === state.rpcError) return { data: null, error: { message: "database-private" } };
    if (name === "roster_policy_effective") return state.rosterError
      ? { data: null, error: { message: state.rosterError } }
      : { data: state.rosterByPrincipal[String(args.p_owner)] ?? { audience: "public", entries: [] }, error: null };
    if (name === "check_rate_limit") return { data: { allowed: state.rateAllowed && !state.deniedBuckets.has(String(args.bucket_key)),
      remaining: 20, retry_after_seconds: 60 }, error: null };
    if (name === "app_bot_catalog") return { data: state.bots, error: null };
    if (name === "look_pack_for_apps") return { data: state.looks, error: null };
    if (name === "app_bot_status") return { data: { profile: "atum.app-bot-status/1",
      consent: { state: state.historyConsent, disclosure_version: 2 },
      link: { state: state.state, ready: state.readiness === "ready", available: state.available } }, error: null };
    if (name === "resolve_app_runtime") return { data: [{ app_id: registration.appId, app_version_id: version,
      app_slug: slug, protocol_version: 0, runtime_kind: "remote", runtime_base_url: "https://river.example" }], error: null };
    if (name === "matrix_app_connection_states_batch") {
      const ids = Array.isArray(args.target_app_ids) ? args.target_app_ids : [];
      const row = { state: args.target_principal === peer ? "never_linked" : state.state,
        readiness: args.target_principal === peer ? "not_linked" : state.readiness, connection_required: true, available: state.available,
        installation_id: installation, pairwise_subject: subject, link_epoch: 3 };
      return { data: Object.fromEntries(ids.map(id => [String(id), row])), error: null };
    }
    if (name === "matrix_app_connection_state") return { data: { state: args.target_principal === peer ? "never_linked" : state.state,
      readiness: args.target_principal === peer ? "not_linked" : state.readiness, connection_required: true, available: state.available,
      installation_id: installation, pairwise_subject: subject, link_epoch: 3 }, error: null };
    if (name === "app_launch_declaration") return { data: { app_version_id: state.declarationVersion, path: state.declarationPath, profile: state.launchProfile, embed: state.embed, session_route_ids: state.sessionRoutes }, error: null };
    if (name === "app_panel_declaration") return { data: state.panelDeclaration, error: null };
    if (name === "app_network_declaration") return { data: { app_version_id: state.declarationVersion, network_origins: [] }, error: null };
    if (name === "matrix_bot_panel_status") {
      events.push("sql:panel-status");
      return state.personRecorded ? { data: { profile: "atum.bot-panel-status/1", attempt_id: "13800000-0000-4000-8000-000000000014", state: "pending", binding_revision: 0 }, error: null }
        : { data: null, error: { message: "bot_api_person_unrecorded" } };
    }
    if (name === "matrix_issue_app_launch_code_for_version" && !state.personRecorded) {
      events.push("sql:issue");
      return { data: null, error: { message: "bot_api_person_unrecorded" } };
    }
    if (name === "matrix_issue_app_launch_code_for_version") events.push("sql:issue");
    if (name === "matrix_issue_app_launch_code_for_version") return { data: {
      launch_id: "13800000-0000-4000-8000-000000000012", path: state.landingPath, expires_at: new Date(Date.now()+60_000+state.clockOffset).toISOString(),
    }, error: state.issueError ? { message: state.issueError } : null };
    throw new Error(`unexpected RPC ${name}`);
  });
  const lookup = vi.fn();
  const service = { schema: () => ({ rpc, from: (table: string) => {
    const query = { select: () => query, eq: (column: string, value: unknown) => { lookup(table, column, value); return query; }, maybeSingle: async () => ({
      data: table === "apps" ? { id: registration.appId, status: state.active ? "active" : "disabled", active_version_id: state.activeVersion, room_context_profile: state.roomProfile,
          ...(state.tier === undefined ? {} : { verification_tier: state.tier }) }
        : { id: state.activeVersion, app_id: registration.appId, runtime_kind: state.runtimeKind, status: "approved", conformance_status: "passed", manifest_digest: state.approvedDigest },
      error: state.registryError ? { message: "private failure" } : null,
    }) }; return query;
  } }) };
  // A bearer starting with `ios` is admitted through the iOS domain client: the trusted transport.
  const introspect = vi.fn(async (token: string) => ({ active: true, client_id: token.startsWith("ios") ? "ios" : "native", token_type: "access_token", scope: "openid",
    sub: token, exp: Date.now()/1000+600, nbf: Date.now()/1000-1 }));
  const identityRpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    // The 0177 recorder's RPCs (only reached when the fixture's MAS can read a Matrix user ID).
    if (name === "matrix_human_user_recorded") return state.personRecorded;
    if (name === "matrix_human_user_record") {
      events.push("record");
      if (state.recordDown) throw new Error("record unavailable");
      state.personRecorded = true;
      return { matrixUser: args.p_matrix_user, replayed: false };
    }
    return { principal: args.p_subject === "peer" ? peer : principal, issuer: "https://mas.example/", subject: args.p_subject };
  });
  const fetchProvider = vi.fn(async (_raw: URL | string, _init?: RequestInit) => new Response(JSON.stringify({
    profile: "atum.app-history-provider/1", app_version_id: version,
    entries: [{ id: "moon-message-1", revision: 1, occurred_at: "2026-10-12T01:02:03Z",
      role: "owner", source_id: "web", text: "Earlier on Moon web" }],
    next_cursor: "older-page", has_more: true,
  }), { headers: { "content-type": "application/json" } }));
  const handle = matrixDomainHandler({ issuer: "https://mas.example/", nativeClientId: "native", iosDomainClientId: "ios" }, { introspect, session: vi.fn(), agentUser: vi.fn(), userStatus: vi.fn(),
    ...(options.recorder ? { userMatrixId: async () => { events.push("mas"); if (state.masDown) throw new Error("mas unavailable"); return "@river-owner:atum.example"; } } : {}) } as never, identityRpc,
    undefined, matrixAppWorkspace(() => service as never, () => environment, fetchProvider));
  const callSlug = (slug: string, action: "apps" | "manifest" | "launch" | "history", body: unknown = action === "history"
    ? { app_version_id: version, cursor: null, limit: 20 }
    : { app_version_id: version, route_id: "home" }, headers = {}, method = ["launch", "history"].includes(action) ? "POST" : "GET") => {
    const resource: MatrixAppWorkspaceResource = action === "apps" ? "apps" : { kind: "app", slug, action };
    return handle(new Request(`https://untrusted-host.invalid/api/matrix/v1/apps/${slug}`, { method,
      headers: { authorization: "Bearer owner", "content-type": "application/json", ...headers },
      ...(["GET", "HEAD"].includes(method) ? {} : { body: JSON.stringify(body) }),
    }), resource);
  };
  const call = (action: "apps" | "manifest" | "launch" | "history", body?: unknown, headers?: Record<string, string>, method?: string) =>
    callSlug(slug, action, body, headers, method);
  return { registration, slug, environment, state, rpc, lookup, introspect, identityRpc, fetchProvider, call, callSlug, handle, events };
}

/**
 * Two healthy bundled apps sharing one handler, with per-app read failures so
 * one app can be momentarily unavailable while the other still answers.
 */
function multiAppFixture() {
  const registrations = ["moon", "andy"].map(slug => configuredAppRegistration(slug, {})!);
  const versionOf = (appId: string) => `99999999${appId.slice(8)}`;
  const environment: NodeJS.ProcessEnv = { NODE_ENV: "test", ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true",
    ATUM_APP_LAUNCH_ENABLED: "true", ATUM_APP_LAUNCH_ISSUER_ORIGIN: "https://atum.example",
    ATUM_APP_REGISTRATIONS_JSON: JSON.stringify(registrations) };
  const failing = { registry: new Set<string>(), connection: new Set<string>() };
  const byId = new Map(registrations.map(entry => [entry.appId, entry]));
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    if (name === "roster_policy_effective") return { data: { audience: "public", entries: [] }, error: null };
    if (name === "check_rate_limit") return { data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null };
    if (name === "matrix_app_connection_states_batch") {
      const ids = Array.isArray(args.target_app_ids) ? args.target_app_ids : [];
      return {
        data: Object.fromEntries(ids.map(id => {
          const registration = byId.get(String(id))!;
          if (failing.connection.has(registration.specialist.id)) {
            return [String(id), { state: "unavailable", reason: "identity_busy" }];
          }
          return [String(id), { state: "never_linked", readiness: "not_linked", connection_required: true, available: true,
            installation_id: null, pairwise_subject: null, link_epoch: 0 }];
        })),
        error: null,
      };
    }
    if (name === "matrix_app_connection_state") {
      const registration = byId.get(String(args.target_app_id))!;
      if (failing.connection.has(registration.specialist.id)) return { data: null, error: { message: "private failure" } };
      return { data: { state: "never_linked", readiness: "not_linked", connection_required: true, available: true,
        installation_id: null, pairwise_subject: null, link_epoch: 0 }, error: null };
    }
    throw new Error(`unexpected RPC ${name}`);
  });
  const service = { schema: () => ({ rpc, from: (table: string) => {
    let slug = ""; let id = "";
    const query = { select: () => query,
      eq: (column: string, value: string) => { if (column === "slug") slug = value; else id = value; return query; },
      maybeSingle: async () => {
        const registration = table === "apps" ? registrations.find(entry => entry.specialist.id === slug)!
          : registrations.find(entry => versionOf(entry.appId) === id)!;
        if (table === "apps" && failing.registry.has(registration.specialist.id))
          return { data: null, error: { message: "private failure" } };
        return { data: table === "apps"
          ? { id: registration.appId, status: "active", active_version_id: versionOf(registration.appId), room_context_profile: null,
              verification_tier: "official" }
          : { id, app_id: registration.appId, runtime_kind: "remote", status: "approved", conformance_status: "passed",
              manifest_digest: appRegistrationDigest(registration) }, error: null };
      } };
    return query;
  } }) };
  const handle = matrixDomainHandler({ issuer: "https://mas.example/", nativeClientId: "native" }, {
    introspect: async () => ({ active: true, client_id: "native", token_type: "access_token", scope: "openid", sub: "owner",
      exp: Date.now() / 1000 + 600, nbf: Date.now() / 1000 - 1 }), session: vi.fn(), agentUser: vi.fn(), userStatus: vi.fn(),
  }, async () => ({ principal, issuer: "https://mas.example/", subject: "owner" }), undefined,
  matrixAppWorkspace(() => service as never, () => environment));
  const call = () => handle(new Request("https://api.example/api/matrix/v1/apps", { headers: { authorization: "Bearer owner" } }), "apps");
  return { failing, call };
}

describe("MAS-native modular app workspace", () => {
  it("keeps every platform bot state visible and strips private custody from the descriptor", async () => {
    const f = fixture(); f.environment.ATUM_APP_BOTS_ENABLED = "true";
    for (const state of ["starting", "paused", "unavailable", "active"]) {
      f.state.bots = [{slug: "river", v: 1, user_id: "@app-moon:atumplatform.com", handle: "moon_bot", display_name: "Moon",
        avatar: {url: "https://api.atumplatform.com/specialists/moon-bot.png", sha256: "a".repeat(64)},
        device_generation: 1, device: state === "active" ? {device_id: "ATUM_APP_BOT_MOON_1", ed25519: "A".repeat(43), curve25519: "B".repeat(43)} : null,
        state, groups: true, consent: "required", disclosure_version: 1, open_route_id: "chat", open_shared_memory: true,
        purchase_route_id: "chat", transport_mode: "bot_api", issuer: "private-issuer", mas_user: "private-user", session_id: "private-session"}];
      const response = await f.call("apps");
      expect(response.status).toBe(200);
      const descriptor = (await response.json()).apps[0];
      expect(descriptor.bot.state).toBe(state);
      expect(descriptor.bot.transport_mode).toBe("bot_api");
      expect(JSON.stringify(descriptor)).not.toMatch(/private-issuer|private-user|private-session/);
      expect(f.rpc.mock.calls.filter(([name]) => name === "app_bot_catalog").at(-1)?.[1]).toEqual({p_principal: principal});
    }
  });
  it("serves transport mode in both authenticated descriptors and defaults an older row to legacy", async () => {
    const f = fixture(); f.environment.ATUM_APP_BOTS_ENABLED = "true";
    const bot = {slug: "river", v: 1, user_id: "@app-moon:atumplatform.com", handle: "moon_bot", display_name: "Moon",
      avatar: {url: "https://api.atumplatform.com/specialists/moon-bot.png", sha256: "a".repeat(64)},
      device_generation: 1, device: null, state: "paused", groups: true, consent: "required", disclosure_version: 1,
      open_route_id: "chat", open_shared_memory: true, purchase_route_id: "chat", transport_mode: "bot_api"};
    f.state.bots = [bot];
    expect((await (await f.call("apps")).json()).apps[0].bot.transport_mode).toBe("bot_api");
    expect((await (await f.call("manifest")).json()).descriptor.bot.transport_mode).toBe("bot_api");
    const { transport_mode: _olderCatalog, ...legacy } = bot;
    f.state.bots = [legacy];
    expect((await (await f.call("apps")).json()).apps[0].bot.transport_mode).toBe("legacy_turn");
    f.state.bots = [{ ...bot, transport_mode: "future_transport" }];
    // Plan 2.5 (B4): in a listing a malformed bot row omits only its own app (bot_row_invalid);
    // the single-slug manifest still refuses it as before.
    const listed = await f.call("apps");
    expect(listed.status).toBe(200);
    expect((await listed.json()).apps.map((app: { app: string }) => app.app)).not.toContain("river");
    expect((await f.call("manifest")).status).toBe(503);
  });
  it("lists an app whose bot is enrolled but not yet bound, with no bot (0629 public catalog rule)", async () => {
    const f = fixture(); f.environment.ATUM_APP_BOTS_ENABLED = "true";
    // 0629 leaves a bot without a bound Matrix identity out of app_bot_catalog.
    f.state.bots = [];
    const response = await f.call("apps");
    expect(response.status).toBe(200);
    expect((await response.json()).apps[0]).toMatchObject({ app: "river", bot: null });
    // The pre-0629 catalog emitted that row with a null user_id, which the public schema refuses: the
    // whole signed-in roster answered 503 for as long as provisioning took.
    f.state.bots = [{slug: "river", v: 1, user_id: null, handle: "river_bot", display_name: "River",
      avatar: {url: "https://api.atumplatform.com/specialists/river-bot.png", sha256: "d".repeat(64)},
      device_generation: 1, device: null, state: "starting", groups: false, consent: "required", disclosure_version: 1,
      open_route_id: "chat", open_shared_memory: false, purchase_route_id: "chat", guest_enabled: false,
      direct_profile: "atum.turn-memory/1", transport_mode: "legacy_turn"}];
    // B4: such a row now omits only its own app (bot_row_invalid) instead of the whole roster.
    const omitted = await f.call("apps");
    expect(omitted.status).toBe(200);
    expect((await omitted.json()).apps).toEqual([]);
  });
  it.runIf(Boolean(process.env.ATUM_BOT_API_DB_E2E_URL))(
    "signed-in roster over real SQL: 200 between enrollment and binding, after a provisioning refusal, and after binding",
    async () => {
      const f = fixture(); f.environment.ATUM_APP_BOTS_ENABLED = "true";
      const database = new Client({ connectionString: process.env.ATUM_BOT_API_DB_E2E_URL });
      await database.connect();
      await database.query("begin");
      try {
        const app = f.registration.appId;
        await database.query("insert into atum.apps(id,slug,display_name,verification_tier,status) values($1,'river','River','unverified','disabled')", [app]);
        await database.query("insert into atum.principals(id,kind,state) values($1,'human','active'),($2,'human','active')", [principal, peer]);
        await database.query("select atum.app_bot_enroll('roster e2e',$1,'/specialists/river-bot.png',repeat('d',64),1,'chat',false)", [app]);
        const roster = async () => {
          f.state.bots = (await database.query("select atum.app_bot_catalog($1) data", [principal])).rows[0].data;
          const response = await f.call("apps");
          expect(response.status).toBe(200);
          return (await response.json()).apps.find((entry: { app: string }) => entry.app === "river");
        };
        expect(await roster()).toMatchObject({ app: "river", bot: null });
        await database.query("insert into atum.principal_identities(issuer,subject,principal) values('https://mas.example/','ROSTER629TAKEN',$1)", [peer]);
        await database.query("savepoint refused");
        await expect(database.query("select atum.app_bot_provision('roster e2e','river','https://mas.example/','ROSTER629TAKEN')"))
          .rejects.toMatchObject({ code: "PT409" });
        await database.query("rollback to savepoint refused");
        expect(await roster()).toMatchObject({ app: "river", bot: null });
        await database.query("select atum.app_bot_provision('roster e2e','river','https://mas.example/','ROSTER629RIVER')");
        expect((await roster()).bot).toMatchObject({ user_id: "@app-river:atumplatform.com", handle: "river_bot", state: "paused" });
      } finally {
        await database.query("rollback");
        await database.end();
      }
    });
  it.each([null, "atum.turn-room/1", "atum.turn-room/2"])("projects Matrix capability from approved room profile %s, never ordinary mode", async profile => {
    const f = fixture(); f.state.roomProfile = profile;
    const descriptor = (await (await f.call("apps")).json()).apps[0];
    expect(descriptor.matrix_room_context).toBe(profile === "atum.turn-room/1" ? "addressed_only" : null);
    expect(descriptor.supported_modes.includes("shared_group")).toBe(profile === "atum.turn-room/2");
    expect((await (await f.call("manifest")).json()).descriptor.matrix_room_context).toBe(descriptor.matrix_room_context);
    // A valid Matrix-only provider need not support the legacy ordinary turn.
    f.registration.ordinaryProfile = null; f.registration.memoryContext = "not_supplied";
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([f.registration]);
    f.state.approvedDigest = appRegistrationDigest(f.registration);
    const roomOnly = (await (await f.call("apps")).json()).apps[0];
    expect(roomOnly.supported_modes).not.toContain("direct");
    expect(roomOnly.matrix_room_context).toBe(descriptor.matrix_room_context);
  });
  it("projects a third app through the canonical registry, with independent branding/trust/default facts", async () => {
    const f=fixture(); const response=await f.call("apps");
    expect(response.status).toBe(200); expect(response.headers.get("cache-control")).toBe("no-store");
    const result=await response.json(); expect(result.profile).toBe(APP_CATALOG_PROFILE);
    expect(result.apps).toHaveLength(1); expect(result.apps[0]).toMatchObject({ app: "river", app_id: f.registration.appId,
      app_version_id: version, verified: true, affiliation: "partner", roster_default: true, description: { en: "A neutral app" }, has_surface: true });
    expect(JSON.stringify(result)).not.toMatch(/private-|principal|launch_url|authorization/);
    expect(f.rpc.mock.calls.some(([name]) => name.includes("issue"))).toBe(false);
    expect(f.lookup.mock.calls).toEqual([["apps", "slug", "river"], ["app_versions", "id", version]]);
  });
  it("projects an app look only for clients that advertise Look Pack v1", async () => {
    const registration = configuredAppRegistration("moon", {})!;
    const f = fixture({ registration, slug: "moon" });
    const look = JSON.parse(await readFile(fileURLToPath(new URL(
      "../../../../../spec/look-pack/v1/fixtures/moon.published.json", import.meta.url)), "utf8"));
    f.state.looks = [{ app_id: registration.appId, look }];
    const legacy = await (await f.call("apps")).json();
    expect(legacy.apps[0]).not.toHaveProperty("look");
    const negotiated = await (await f.call("apps", undefined, { "x-atum-look-pack": "1" })).json();
    expect(negotiated.apps[0].look).toMatchObject({ pack_id: look.pack_id, digest: look.digest });
  });
  it("delivers the same cached page preference through negotiated catalog and workspace", async () => {
    const f = fixture();
    const look = JSON.parse(await readFile(fileURLToPath(new URL(
      "../../../../../spec/look-pack/v1.3/fixtures/page-base.published.json", import.meta.url)), "utf8"));
    f.state.looks = [{ app_id: f.registration.appId, look }];
    for (const endpoint of ["apps", "manifest"] as const) {
      const legacy = await (await f.call(endpoint)).json();
      expect(endpoint === "apps" ? legacy.apps[0] : legacy.descriptor).not.toHaveProperty("look");
      const body = await (await f.call(endpoint, undefined, { "x-atum-look-pack": "1" })).json();
      expect((endpoint === "apps" ? body.apps[0] : body.descriptor).look).toEqual(look);
    }
    expect(f.rpc.mock.calls.filter(([name]) => name === "look_pack_for_apps")).toHaveLength(2);
  });
  it("keeps the legacy manifest byte-identical when a published look exists", async () => {
    const control = fixture();
    const withLook = fixture();
    const look = JSON.parse(await readFile(fileURLToPath(new URL(
      "../../../../../spec/look-pack/v1/fixtures/moon.published.json", import.meta.url)), "utf8"));
    withLook.state.looks = [{ app_id: withLook.registration.appId, look }];
    const expected = await (await control.call("manifest")).text();
    const actual = await (await withLook.call("manifest")).text();
    expect(actual).toBe(expected);
    expect(JSON.parse(actual).descriptor).not.toHaveProperty("look");
    expect(withLook.rpc.mock.calls.some(([name]) => name === "look_pack_for_apps")).toBe(false);
  });
  it("serves catalog and manifest descriptors with null look when that app's stored look is corrupt", async () => {
    resetCatalogOmissionLog();
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      const f = fixture();
      const look = JSON.parse(await readFile(fileURLToPath(new URL(
        "../../../../../spec/look-pack/v1/fixtures/moon.published.json", import.meta.url)), "utf8"));
      f.state.looks = [{ app_id: f.registration.appId, look: { ...look, profile: "atum.look-pack/corrupt" } }];
      const catalogResponse = await f.call("apps", undefined, { "x-atum-look-pack": "1" });
      expect(catalogResponse.status).toBe(200);
      expect((await catalogResponse.json()).apps[0].look).toBeNull();
      const manifestResponse = await f.call("manifest", undefined, { "x-atum-look-pack": "1" });
      expect(manifestResponse.status).toBe(200);
      expect((await manifestResponse.json()).descriptor.look).toBeNull();
      expect(warn.mock.calls.map(([line]) => String(line)).filter(line => line.includes("catalog_omitted"))).toEqual([
        "[apps] catalog_omitted app=river reason=look_invalid",
      ]);
    } finally { warn.mockRestore(); }
  });
  it("never exposes an internal runtime as a remote app destination", async () => {
    const f=fixture(); f.state.runtimeKind="internal";
    expect(await (await f.call("apps")).json()).toEqual({ profile: APP_CATALOG_PROFILE, apps: [] });
    expect((await f.call("manifest")).status).toBe(403);
    expect((await f.call("launch")).status).toBe(403);
    expect(f.rpc.mock.calls.some(([name]) => name.includes("issue"))).toBe(false);
  });
  it("omits an app whose bundled fingerprint no longer matches its approved version, and logs exactly why", async () => {
    resetCatalogOmissionLog();
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture(); f.state.approvedDigest = "0".repeat(64);
    expect(await (await f.call("apps")).json()).toEqual({ profile: APP_CATALOG_PROFILE, apps: [] });
    expect(warn.mock.calls.map(([line]) => String(line)).filter(line => line.includes("catalog_omitted"))).toEqual([
      "[apps] catalog_omitted app=river reason=fingerprint_mismatch",
    ]);
  });
  it("logs when the member's connection state is unavailable for an otherwise approved app", async () => {
    resetCatalogOmissionLog();
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const f = fixture(); f.state.available = false;
    expect(await (await f.call("apps")).json()).toEqual({ profile: APP_CATALOG_PROFILE, apps: [] });
    expect(warn.mock.calls.map(([line]) => String(line)).filter(line => line.includes("catalog_omitted"))).toEqual([
      "[apps] catalog_omitted app=river reason=connection_unavailable",
    ]);
  });
  it.each([["official", "official"], ["verified", "verified"], ["unverified", null], [undefined, null], ["partner", null]] as const)(
    "draws its verification from the registry tier %s, the same in the catalog and the manifest", async (tier, expected) => {
      const f = fixture(); f.state.tier = tier;
      const descriptor = (await (await f.call("apps")).json()).apps[0];
      expect(descriptor.verification).toBe(expected);
      // The legacy boolean is independent of the tier and stays for the manifest agreement.
      expect(descriptor.verified).toBe(true);
      const workspace = AppWorkspaceSchema.parse(await (await f.call("manifest")).json());
      expect(workspace.descriptor.verification).toBe(expected);
    });
  it("needs no re-approval for a tier change: the tier is the registry's, never registration bytes", async () => {
    const f = fixture(); const digest = f.state.approvedDigest;
    for (const tier of ["official", "verified", "unverified"]) {
      f.state.tier = tier;
      expect((await f.call("apps")).status).toBe(200);
      expect(appRegistrationDigest(f.registration)).toBe(digest);
    }
    // A registration that tried to carry its own tier is not a valid registration at all.
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([{ ...f.registration, verification: "official" }]);
    expect((await f.call("apps")).status).toBe(503);
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([{ ...f.registration, presentation: { ...f.registration.presentation, verification: "official" } }]);
    expect((await f.call("apps")).status).toBe(503);
  });
  it("marks the bundled Moon and Andy official from the registry while an unverified app carries null", async () => {
    const bundled = ["moon", "andy"].map(slug => configuredAppRegistration(slug, {})!);
    const river = structuredClone(bundled[0]!);
    river.appId = "13800000-0000-4000-8000-000000000020"; river.specialist.id = "river"; river.specialist.name = "River";
    river.specialist.avatarSrc = null;
    const registrations = [...bundled, river];
    // As migration 0012 seeds Moon and Andy; a third-party app the registry has not verified.
    const tiers: Record<string, string> = { moon: "official", andy: "official", river: "unverified" };
    const environment: NodeJS.ProcessEnv = { NODE_ENV: "test", ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true",
      ATUM_APP_LAUNCH_ISSUER_ORIGIN: "https://atum.example", ATUM_APP_REGISTRATIONS_JSON: JSON.stringify(registrations) };
    const rpc = vi.fn(async (name: string, args: Record<string, unknown> = {}) => {
      if (name === "roster_policy_effective") return { data: { audience: "public", entries: [] }, error: null };
      if (name === "check_rate_limit") return { data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null };
      if (name === "matrix_app_connection_states_batch") {
        const ids = Array.isArray(args.target_app_ids) ? args.target_app_ids : [];
        return {
          data: Object.fromEntries(ids.map(id => [String(id), {
            state: "never_linked", readiness: "not_linked", connection_required: true,
            available: true, installation_id: null, pairwise_subject: null, link_epoch: 0,
          }])),
          error: null,
        };
      }
      if (name === "matrix_app_connection_state") return { data: { state: "never_linked", readiness: "not_linked", connection_required: true,
        available: true, installation_id: null, pairwise_subject: null, link_epoch: 0 }, error: null };
      throw new Error(`unexpected RPC ${name}`);
    });
    const versionOf = (appId: string) => `99999999${appId.slice(8)}`;
    const service = { schema: () => ({ rpc, from: (table: string) => {
      let slug = ""; let id = "";
      const query = { select: () => query, eq: (column: string, value: string) => { if (column === "slug") slug = value; else id = value; return query; },
        maybeSingle: async () => {
          const registration = table === "apps" ? registrations.find(entry => entry.specialist.id === slug)!
            : registrations.find(entry => versionOf(entry.appId) === id)!;
          return { data: table === "apps"
            ? { id: registration.appId, status: "active", active_version_id: versionOf(registration.appId), room_context_profile: null,
              verification_tier: tiers[registration.specialist.id] }
            : { id, app_id: registration.appId, runtime_kind: "remote", status: "approved", conformance_status: "passed",
              manifest_digest: appRegistrationDigest(registration) }, error: null };
        } };
      return query;
    } }) };
    const handle = matrixDomainHandler({ issuer: "https://mas.example/", nativeClientId: "native" }, {
      introspect: async () => ({ active: true, client_id: "native", token_type: "access_token", scope: "openid", sub: "owner",
        exp: Date.now() / 1000 + 600, nbf: Date.now() / 1000 - 1 }), session: vi.fn(), agentUser: vi.fn(), userStatus: vi.fn(),
    }, async () => ({ principal, issuer: "https://mas.example/", subject: "owner" }), undefined,
    matrixAppWorkspace(() => service as never, () => environment));
    const response = await handle(new Request("https://api.example/api/matrix/v1/apps", { headers: { authorization: "Bearer owner" } }), "apps");
    expect(response.status).toBe(200);
    const apps = (await response.json()).apps as Array<{ app: string; verification: unknown }>;
    expect(Object.fromEntries(apps.map(app => [app.app, app.verification]))).toEqual({ moon: "official", andy: "official", river: null });
  });
  it("defaults absent presentation to unlabelled/default-off without invalidating the approved registration", async () => {
    const f=fixture(); delete f.registration.presentation;
    f.environment.ATUM_APP_REGISTRATIONS_JSON=JSON.stringify([f.registration]);
    f.state.approvedDigest=appRegistrationDigest(f.registration);
    expect((await (await f.call("apps")).json()).apps[0]).toMatchObject({ affiliation: null, roster_default: false, verified: true });
  });
  it("resolves the effective default, order and state from the authenticated owner's audience only", async () => {
    const f = fixture();
    const entry = (overrides: Record<string, unknown> = {}) => ({ entry_kind: "app", entry_id: f.registration.appId,
      roster_default: true, roster_order: 2, roster_state: "available", ...overrides });
    f.state.rosterByPrincipal[principal] = { audience: "public", entries: [entry()] };
    f.state.rosterByPrincipal[peer] = { audience: "internal", entries: [entry({ roster_default: false, roster_order: 9, roster_state: "coming_soon" })] };
    const publicApp = (await (await f.call("apps")).json()).apps[0];
    const internalApp = (await (await f.call("apps", undefined, { authorization: "Bearer peer" })).json()).apps[0];
    expect(publicApp).toMatchObject({ roster_default: true, roster_order: 2, roster_state: "available", availability: "available" });
    expect(internalApp).toMatchObject({ roster_default: false, roster_order: 9, roster_state: "coming_soon", availability: "available" });
    // Only presentation moves: identity, trust, availability, bot and surface are untouched.
    // `link.state` legitimately differs by account, so it is not part of this comparison.
    const authority = ({ roster_default: _d, roster_order: _o, roster_state: _s, link: _l, ...rest }: Record<string, unknown>) => rest;
    expect(authority(internalApp)).toEqual(authority(publicApp));
    // The caller cannot select an audience: each read asks about its own authenticated principal.
    expect(f.rpc.mock.calls.filter(([name]) => name === "roster_policy_effective").map(([, args]) => args))
      .toEqual([{ p_owner: principal }, { p_owner: peer }]);
  });
  it("changes only roster presentation on an operator toggle, with identical client bytes and launch authority", async () => {
    const f = fixture();
    const bytes = f.environment.ATUM_APP_REGISTRATIONS_JSON;
    f.state.rosterByPrincipal[principal] = { audience: "public", entries: [{ entry_kind: "app", entry_id: f.registration.appId,
      roster_default: true, roster_order: 2, roster_state: "available" }] };
    const before = (await (await f.call("apps")).json()).apps[0];
    expect((await f.call("launch")).status).toBe(200);
    f.state.rosterByPrincipal[principal] = { audience: "public", entries: [{ entry_kind: "app", entry_id: f.registration.appId,
      roster_default: false, roster_order: 7, roster_state: "coming_soon" }] };
    const after = (await (await f.call("apps")).json()).apps[0];
    expect(after).toMatchObject({ roster_default: false, roster_order: 7, roster_state: "coming_soon" });
    const authority = ({ roster_default: _d, roster_order: _o, roster_state: _s, ...rest }: Record<string, unknown>) => rest;
    expect(authority(after)).toEqual(authority(before));
    expect(f.environment.ATUM_APP_REGISTRATIONS_JSON).toBe(bytes);
    expect(appRegistrationDigest(f.registration)).toBe(f.state.approvedDigest);
    // Presentation never revokes an existing launch authority either.
    expect((await f.call("launch")).status).toBe(200);
  });
  it("publishes the five presentation-only placeholders as inert, non-executable rows", async () => {
    const f = fixture();
    f.state.rosterByPrincipal[principal] = { audience: "public", entries: ROSTER_PLACEHOLDER_APPS.map((placeholder, index) => ({
      entry_kind: "app", entry_id: placeholder.app_id, roster_default: true, roster_order: 6 + index, roster_state: "coming_soon",
    })) };
    const response = await f.call("apps");
    expect(response.status).toBe(200);
    const apps = (await response.json()).apps as Array<Record<string, unknown>>;
    const placeholders = apps.filter(app => ROSTER_PLACEHOLDER_APPS.some(placeholder => placeholder.app_id === app.app_id));
    expect(placeholders.map(app => app.app)).toEqual(["vneid", "vssid", "etax-mobile", "that-space", "skinexa"]);
    for (const placeholder of placeholders) {
      expect(placeholder).toMatchObject({ availability: "unavailable", roster_state: "coming_soon", bot: null,
        has_surface: false, has_history: false, supported_modes: [], matrix_room_context: null,
        link: { mode: "none", state: "never_linked" } });
      expect(JSON.stringify(placeholder)).not.toMatch(/principal|launch_url|authorization|provider/);
    }
    // A placeholder has no manifest or launch route, and never mints a code.
    const vneid = ROSTER_PLACEHOLDER_APPS[0]!;
    expect((await f.callSlug("vneid", "manifest")).status).toBe(403);
    expect((await f.callSlug("vneid", "launch", { app_version_id: vneid.app_version_id, route_id: "home" })).status).toBe(403);
    expect(f.rpc.mock.calls.some(([name]) => name.includes("issue"))).toBe(false);
    // `available` is never claimed by a presentation-only entry: it suppresses the row.
    f.state.rosterByPrincipal[principal] = { audience: "public", entries: ROSTER_PLACEHOLDER_APPS.map(placeholder => ({
      entry_kind: "app", entry_id: placeholder.app_id, roster_default: true, roster_order: 6, roster_state: "available",
    })) };
    const suppressed = (await (await f.call("apps")).json()).apps as Array<Record<string, unknown>>;
    expect(suppressed.some(app => ROSTER_PLACEHOLDER_APPS.some(placeholder => placeholder.app_id === app.app_id))).toBe(false);
  });
  it("shows Skinexa only by policy while disabled and lets the approved registration win", async () => {
    const registration = configuredAppRegistration("skinexa", {})!;
    const f = fixture({ registration, slug: "skinexa" });
    f.state.active = false;
    expect((await (await f.call("apps")).json()).apps).toEqual([]);
    f.state.rosterByPrincipal[principal] = { audience: "public", entries: [{
      entry_kind: "app", entry_id: registration.appId, roster_default: true, roster_order: 5, roster_state: "coming_soon",
    }] };
    const placeholder = (await (await f.call("apps")).json()).apps[0];
    expect(placeholder).toMatchObject({
      app: "skinexa", app_id: registration.appId, app_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1105",
      name: registration.presentation!.name,
      subtitle: registration.presentation!.subtitle,
      description: registration.presentation!.description,
      icon: { url: "https://atum.example/specialists/skinexa-logo-full-canvas.png",
        sha256: "475e26809c534e65ec377191ec958634a327537d4bb8a16d0908f0d91e3e0ad9" },
      availability: "unavailable", roster_state: "coming_soon",
      roster_default: true, roster_order: 5, supported_modes: [], matrix_room_context: null, bot: null,
      has_surface: false, has_history: false, link: { mode: "none", state: "never_linked" },
    });
    f.state.active = true;
    const active = (await (await f.call("apps")).json()).apps;
    expect(active).toHaveLength(1);
    expect(active[0]).toMatchObject({
      app: "skinexa", app_id: registration.appId, app_version_id: version, availability: "available",
      roster_state: "coming_soon", has_surface: true,
    });
    expect(active[0].app_version_id).not.toBe("6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1105");
  });
  it("uses the request registration environment for placeholder copy, including explicit nulls", async () => {
    const registration = structuredClone(configuredAppRegistration("skinexa", {})!);
    registration.presentation = { ...registration.presentation!, name: { en: "Injected Skinexa", vi: "Skinexa riêng" },
      subtitle: null, description: { en: "Request-owned description" } };
    const f = fixture({ registration, slug: "skinexa" });
    f.state.active = false;
    f.state.rosterByPrincipal[principal] = { audience: "public", entries: [{
      entry_kind: "app", entry_id: registration.appId, roster_default: true, roster_order: 5, roster_state: "coming_soon",
    }] };
    const response = await f.call("apps");
    expect(response.status).toBe(200);
    expect((await response.json()).apps[0]).toMatchObject({ name: registration.presentation.name,
      subtitle: null, description: registration.presentation.description, availability: "unavailable", bot: null });
  });
  it("does not import bundled registration copy absent from the request environment", async () => {
    const f = fixture(); // This request deliberately registers River only.
    f.state.rosterByPrincipal[principal] = { audience: "public", entries: [{
      entry_kind: "app", entry_id: "337ead93-5add-4977-b4c9-88a6cdc531bc",
      roster_default: true, roster_order: 5, roster_state: "coming_soon",
    }] };
    const response = await f.call("apps");
    expect(response.status).toBe(200);
    const apps = (await response.json()).apps;
    expect(apps.find((app: { app: string }) => app.app === "skinexa")).toMatchObject({
      name: { vi: "Skinexa", en: "Skinexa" }, subtitle: null, description: null });
  });
  it("rejects cross-ID metadata and preserves specialist fallback and explicit absent avatar", () => {
    const registration = structuredClone(configuredAppRegistration("skinexa", {})!);
    const entry = { entry_kind: "app" as const, entry_id: registration.appId,
      roster_default: true, roster_order: 5, roster_state: "coming_soon" as const };
    const policy = { audience: "public" as const, entries: new Map([[rosterPolicyKey("app", entry.entry_id), entry]]) };
    const project = () => rosterPlaceholderApps(policy, "https://atum.example", undefined,
      { ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([registration]) })[0];
    delete registration.presentation;
    registration.specialist.name = "Specialist name";
    registration.specialist.subtitle = { en: "Specialist subtitle", vi: "Phụ đề riêng" };
    registration.specialist.bio = { description: { en: "Specialist description", vi: "Mô tả riêng" },
      capabilities: [{ en: "First", vi: "Một" }, { en: "Second", vi: "Hai" }, { en: "Third", vi: "Ba" }] };
    registration.specialist.avatarSrc = null;
    expect(project()).toMatchObject({ name: { vi: "Specialist name", en: "Specialist name" },
      subtitle: { en: "Specialist subtitle", vi: "Phụ đề riêng" },
      description: { en: "Specialist description", vi: "Mô tả riêng" }, icon: null });
    registration.appId = "13800000-0000-4000-8000-000000000099";
    expect(project()).toMatchObject({ name: { vi: "Skinexa", en: "Skinexa" }, subtitle: null, description: null,
      icon: { url: "https://atum.example/specialists/skinexa-logo-full-canvas.png" } });
  });
  it("keeps every bundled catalog icon within the desktop's 128 KiB icon fetch limit", async () => {
    // apps/desktop/electron/matrix/app-icon.ts refuses icons over 131072 bytes and the row falls
    // back to a letter tile (VNeID at 143,050 bytes, 2026-11-02).
    const publicDirectory = fileURLToPath(new URL("../../../public", import.meta.url));
    const sources = [...ROSTER_PLACEHOLDER_APPS.map(app => app.avatarSrc),
      ...appRegistrations({}).map(registration => registration.specialist.avatarSrc)]
      .filter((source): source is string => typeof source === "string" && source.startsWith("/"));
    expect(sources.length).toBeGreaterThan(0);
    for (const source of sources) expect([source, (await stat(`${publicDirectory}${source}`)).size <= 131072]).toEqual([source, true]);
  });
  it("serves the Skinexa placeholder through the reviewed PNG digest", () => {
    const entry = { entry_kind: "app" as const, entry_id: "337ead93-5add-4977-b4c9-88a6cdc531bc",
      roster_default: true, roster_order: 5, roster_state: "coming_soon" as const };
    const policy = { audience: "public" as const, entries: new Map([[rosterPolicyKey("app", entry.entry_id), entry]]) };
    const skinexa = rosterPlaceholderApps(policy, "https://atum.example",
      fileURLToPath(new URL("../../../public", import.meta.url))).find(app => app.app === "skinexa");
    expect(skinexa?.icon).toEqual({ url: "https://atum.example/specialists/skinexa-logo-full-canvas.png",
      sha256: "475e26809c534e65ec377191ec958634a327537d4bb8a16d0908f0d91e3e0ad9" });
  });
  it("keeps Skinexa's approved glyphs on an opaque full canvas for the client squircle mask", async () => {
    const publicDirectory = fileURLToPath(new URL("../../../public", import.meta.url));
    const original = await readFile(`${publicDirectory}/specialists/skinexa-logo.svg`, "utf8");
    const variant = await readFile(`${publicDirectory}/specialists/skinexa-logo-full-canvas.svg`, "utf8");
    expect(variant).toBe(original.replace('rx="24" ', ""));
    const { data, info } = await sharp(`${publicDirectory}/specialists/skinexa-logo-full-canvas.png`)
      .ensureAlpha().raw().toBuffer({ resolveWithObject: true });
    expect(info).toMatchObject({ width: 48, height: 48, channels: 4 });
    const alpha = (x: number, y: number) => data[(y * info.width + x) * info.channels + 3];
    expect([[0, 0], [47, 0], [0, 47], [47, 47]].map(([x, y]) => alpha(x!, y!))).toEqual([255, 255, 255, 255]);
    expect(data.every((value, index) => index % 4 !== 3 || value === 255)).toBe(true);
    for (const [x, y] of [[0, 0], [47, 0], [0, 47], [47, 47]]) {
      const offset = (y! * info.width + x!) * info.channels;
      expect([...data.subarray(offset, offset + 3)]).toEqual([255, 255, 255]);
    }
    // Compare decoded pixels, not platform-specific PNG encoder bytes. The
    // shipped asset's exact hash is independently pinned by catalog tests.
    const rendered = await sharp(Buffer.from(variant)).ensureAlpha().raw().toBuffer();
    expect(rendered.length).toBe(data.length);
    expect(rendered.every((value, index) => Math.abs(value - data[index]!) <= 2)).toBe(true);
  });
  it("fails the whole roster closed when the effective policy is unreadable or malformed", async () => {
    const f = fixture();
    f.state.rosterError = "database-private";
    expect((await f.call("apps")).status).toBe(503);
    expect((await f.call("manifest")).status).toBe(503);
    f.state.rosterError = "";
    f.state.rosterByPrincipal[principal] = { audience: "public", entries: [{ entry_kind: "app", entry_id: f.registration.appId,
      roster_default: true, roster_order: 2, roster_state: "hidden" }] };
    const malformed = await f.call("apps");
    expect(malformed.status).toBe(503);
    expect(JSON.stringify(await malformed.json())).not.toMatch(/database-private|hidden/);
  });
  it("returns the existing native manifest in a versioned companion and never mints on read", async () => {
    const f=fixture(); const response=await f.call("manifest"); expect(response.status).toBe(200);
    const workspace=AppWorkspaceSchema.parse(await response.json());
    expect(workspace.profile).toBe(APP_WORKSPACE_PROFILE); expect(workspace.manifest.profile).toBe("atum.remote-app-manifest/1");
    expect(workspace.web_origin).toBe("https://river.example");
    expect(workspace.manifest.routes[0]).toMatchObject({ id: "home", icon: "future-icon", session: "required" });
    expect(f.rpc.mock.calls.some(([name]) => name.includes("issue"))).toBe(false);
    expect(AppWorkspaceSchema.safeParse({ ...workspace, descriptor: { ...workspace.descriptor, verified: false } }).success).toBe(false);
  });
  it("returns bounded linked-app history without exposing provider authority", async () => {
    const f = fixture();
    const response = await f.call("history");
    expect(response.status).toBe(200);
    const page = await response.json();
    expect(page).toMatchObject({ profile: APP_HISTORY_PROFILE,
      app: { id: f.registration.appId, app_version_id: version },
      entries: [{ id: "moon-message-1", source: { id: "web", label: { en: "Moon web" } } }],
      next_cursor: "older-page", has_more: true });
    expect(JSON.stringify(page)).not.toMatch(/provider-secret|pairwise|installation|link_epoch/);
    const request = f.fetchProvider.mock.calls[0]![1]!;
    expect(request.headers).toMatchObject({ authorization: "Bearer provider-secret", "atum-protocol-version": "0" });
    expect(JSON.parse(String(request.body))).toMatchObject({ profile: "atum.app-history-request/1",
      subject_id: subject, app_version_id: version, link_epoch: 3, cursor: null, limit: 20 });
  });
  it("refuses app history after unlink and before any provider request", async () => {
    const f = fixture();
    const response = await f.call("history", undefined, { authorization: "Bearer peer" });
    expect(response.status).toBe(403);
    expect(f.fetchProvider).not.toHaveBeenCalled();
  });
  it("requires fresh consent to the history disclosure before reading provider data", async () => {
    const f = fixture(); f.state.historyConsent = "required";
    expect((await f.call("history")).status).toBe(403);
    expect(f.fetchProvider).not.toHaveBeenCalled();
    expect(f.rpc).toHaveBeenCalledWith("app_bot_status", { p_principal: principal, p_slug: "river" });
  });
  it("rejects a non-JSON provider history response", async () => {
    const f = fixture();
    f.fetchProvider.mockResolvedValueOnce(new Response("not json", { headers: { "content-type": "text/plain" } }));
    expect((await f.call("history")).status).toBe(503);
  });
  it("uses a principal-owned version-bound issue RPC with configured origins and only a hash", async () => {
    const f=fixture(); const response=await f.call("launch"); expect(response.status).toBe(200);
    expect(response.headers.get("referrer-policy")).toBe("no-referrer");
    const result=await response.json(); const launch=new URL(result.launch_url);
    expect(launch.origin+launch.pathname).toBe("https://river.example/atum/launch");
    expect(f.rpc).toHaveBeenCalledWith("matrix_issue_app_launch_code_for_version", {
      target_principal: principal, target_app_id: f.registration.appId, expected_app_version_id: version, target_route_id: "home",
      target_desktop_generation: 0, target_issuer: "https://atum.example", target_audience: "https://river.example",
      candidate_code_hash: launchCodeHash(launch.searchParams.get("code")!),
    });
    expect(JSON.stringify(f.rpc.mock.calls)).not.toContain(launch.searchParams.get("code"));
    expect(f.introspect).toHaveBeenCalledTimes(1);
  });
  it("never converts missing/foreign credentials or a browser request into legacy auth", async () => {
    for (const action of ["apps", "manifest", "launch"] as const) {
      for (const headers of [{ authorization: "", cookie: "legacy=true" }, { origin: "https://atum.example" }]) {
        const f=fixture(); expect((await f.call(action, undefined, headers)).status).toBe(headers.authorization === "" ? 401 : 403);
        expect(f.rpc).not.toHaveBeenCalled(); expect(f.identityRpc).not.toHaveBeenCalled();
      }
      for (const bad of [{ client_id: "other" }, { token_type: "id_token" }, { scope: "urn:matrix:client" }, { active: false }, { exp: 1 }, { nbf: Date.now()/1000+60 }]) {
        const f=fixture(); const original=await f.introspect("owner"); f.introspect.mockResolvedValue({ ...original, ...bad });
        expect((await f.call(action)).status).toBe(401); expect(f.rpc).not.toHaveBeenCalled();
      }
    }
  });
  it("reads each account's own link state without exposing internal identities", async () => {
    const f=fixture(); const owner=(await (await f.call("apps")).json()).apps[0];
    const other=(await (await f.call("apps", undefined, { authorization: "Bearer peer" })).json()).apps[0];
    expect(owner.link.state).toBe("linked"); expect(other.link.state).toBe("never_linked");
    expect(f.rpc).toHaveBeenCalledWith("matrix_app_connection_states_batch", { target_principal: peer, target_app_ids: [f.registration.appId] });
  });
  it("serves the healthy apps when one registration is momentarily unavailable", async () => {
    resetCatalogOmissionLog();
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      const f = multiAppFixture(); f.failing.registry.add("moon");
      const response = await f.call();
      expect(response.status).toBe(200);
      const body = await response.json();
      expect(AppCatalogSchema.safeParse(body).success).toBe(true);
      expect(Object.keys(body).sort()).toEqual(["apps", "profile"]);
      expect(body.profile).toBe(APP_CATALOG_PROFILE);
      expect(body.apps.map((app: { app: string }) => app.app)).toEqual(["andy"]);
      expect(warn.mock.calls.map(([line]) => String(line)).filter(line => line.includes("catalog_omitted"))).toEqual([
        "[apps] catalog_omitted app=moon reason=lookup_failed",
      ]);
    } finally { warn.mockRestore(); }
  });
  it("serves the healthy apps when one app's link-state read fails", async () => {
    resetCatalogOmissionLog();
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      const f = multiAppFixture(); f.failing.connection.add("andy");
      const response = await f.call();
      expect(response.status).toBe(200);
      const body = await response.json();
      expect(AppCatalogSchema.safeParse(body).success).toBe(true);
      expect(body.apps.map((app: { app: string }) => app.app)).toEqual(["moon"]);
      expect(warn.mock.calls.map(([line]) => String(line)).filter(line => line.includes("catalog_omitted"))).toEqual([
        "[apps] catalog_omitted app=andy reason=lookup_failed",
      ]);
    } finally { warn.mockRestore(); }
  });
  it("still answers 503 when every app is momentarily unavailable", async () => {
    const f = multiAppFixture(); f.failing.registry.add("moon"); f.failing.registry.add("andy");
    const response = await f.call();
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "matrix_503" });
  });
  it("does not turn outages into empty catalogs, but genuinely ineligible apps are absent", async () => {
    for (const failure of ["registry", "matrix_app_connection_states_batch", "check_rate_limit"]) {
      const f=fixture(); if (failure === "registry") f.state.registryError=true; else f.state.rpcError=failure;
      const response=await f.call("apps"); expect(response.status).toBe(503); expect(await response.json()).toEqual({ error: "matrix_503" });
    }
    for (const field of ["active", "available"] as const) {
      const f=fixture(); f.state[field]=false;
      expect(await (await f.call("apps")).json()).toEqual({ profile: APP_CATALOG_PROFILE, apps: [] });
      expect((await f.call("manifest")).status).toBe(403);
    }
  });
  it("reports busy authority as retryable unavailability, never a fabricated empty catalog", async () => {
    const f=fixture(); f.state.state="unavailable"; f.state.readiness="unavailable";
    expect(await (await f.call("apps")).json()).toEqual({ error: "matrix_503" });
  });
  it("keeps provider readiness separate from link state and tolerates modest clock skew", async () => {
    const pending=fixture(); pending.state.readiness="pending"; pending.state.issueError="app_launch_not_linked";
    expect((await (await pending.call("manifest")).json()).manifest.link.state).toBe("linked");
    expect((await (await pending.call("launch")).json()).details.launch_error).toBe("not_linked");
    const skew=fixture(); skew.state.clockOffset=10_000;
    expect((await skew.call("launch")).status).toBe(200);
    const expired=fixture(); expired.state.clockOffset=-65_000;
    expect((await expired.call("launch")).status).toBe(503);
  });
  it("rejects non-approved presentation changes, stale declarations and launch intents", async () => {
    const f=fixture(); f.registration.presentation!.roster_default=false;
    f.environment.ATUM_APP_REGISTRATIONS_JSON=JSON.stringify([f.registration]);
    expect((await f.call("manifest")).status).toBe(403);
    const stale=fixture(); stale.state.declarationVersion=peer;
    expect((await stale.call("manifest")).status).toBe(503);
    for (const [body, refusal] of [[{ app_version_id: peer, route_id: "home" }, "app_version_incompatible"],
      [{ app_version_id: version, route_id: "missing" }, "route_unknown"]] as const) {
      const f=fixture(); const response=await f.call("launch",body); expect(response.status).toBe(403);
      expect((await response.json()).details.launch_error).toBe(refusal);
      expect(f.rpc.mock.calls.some(([name]) => name.includes("issue"))).toBe(false);
    }
    const noSession=fixture(); noSession.state.sessionRoutes=[];
    expect((await (await noSession.call("launch")).json()).details.launch_error).toBe("route_session_not_required");
  });
  it("requires strict launch input and maps database refusals without raw internal errors", async () => {
    for (const body of [{ route_id: "home" }, { app_version_id: version, route_id: "home", principal: peer }, null]) {
      const f=fixture(); expect((await f.call("launch",body)).status).toBe(400); expect(f.rpc).not.toHaveBeenCalled();
    }
    for (const [dbError, refusal] of [["matrix_app_version_changed", "app_version_incompatible"], ["app_launch_unlinked", "unlinked"],
      ["app_launch_not_linked", "not_linked"], ["bot_api_person_unrecorded", "temporarily_unavailable"],
      ["internal-database-url", "temporarily_unavailable"]] as const) {
      const f=fixture(); f.state.issueError=dbError; const response=await f.call("launch");
      expect(response.status).toBe(refusal === "temporarily_unavailable" ? 503 : 403);
      expect((await response.json()).details.launch_error).toBe(refusal);
    }
    const wrongPath=fixture(); wrongPath.state.landingPath="/unexpected";
    expect((await wrongPath.call("launch")).status).toBe(503);
  });
  it("records the person before the panel SQL; a transient MAS or record failure is 503, never an unlinked 403", async () => {
    const panelLink = (f: ReturnType<typeof fixture>, method: "GET" | "POST") =>
      f.callSlug(f.slug, "panel-link" as never, method === "POST" ? {} : undefined, {}, method);
    // A person with no record yet, MAS up: the record lands before either SQL call and the launch and panel link succeed.
    const ok = fixture(undefined, { recorder: true });
    expect((await ok.call("launch")).status).toBe(200);
    expect((await panelLink(ok, "POST")).status).toBe(200);
    expect(ok.events.slice(0, ok.events.indexOf("sql:issue"))).toEqual(["mas", "record"]);
    expect(ok.events.indexOf("record")).toBeLessThan(ok.events.indexOf("sql:issue"));
    expect(ok.events.indexOf("record")).toBeLessThan(ok.events.indexOf("sql:panel-status"));
    // MAS down: nothing is recorded, SQL refuses as unrecorded, and the wire is a retryable 503 (not 403 not_linked), with no launch URL.
    for (const [label, tweak] of [["MAS down", (f: ReturnType<typeof fixture>) => { f.state.masDown = true; }],
      ["record write down", (f: ReturnType<typeof fixture>) => { f.state.recordDown = true; }]] as const) {
      const f = fixture(undefined, { recorder: true }); tweak(f);
      const response = await f.call("launch");
      expect(response.status, label).toBe(503);
      const body = await response.json();
      expect(body.details.launch_error, label).toBe("temporarily_unavailable");
      expect(JSON.stringify(body), label).not.toContain("not_linked");
      expect(JSON.stringify(body), label).not.toContain("launch_url");
      expect(f.state.personRecorded, label).toBe(false);
      // the SQL was asked only after the record attempt, and it created nothing
      expect(f.events.indexOf("sql:issue"), label).toBeGreaterThan(f.events.findIndex(event => event === "mas"));
      expect((await panelLink(f, "POST")).status, label).toBe(503);
    }
    // A genuine app-link refusal for a recorded person stays a definitive 403 not_linked.
    const linked = fixture(undefined, { recorder: true }); linked.state.issueError = "app_launch_not_linked";
    const refused = await linked.call("launch");
    expect(refused.status).toBe(403);
    expect((await refused.json()).details.launch_error).toBe("not_linked");
    expect(linked.state.personRecorded).toBe(true);
  });
  it("keeps workspace and issuance gates dark and fails closed on rate exhaustion", async () => {
    for (const action of ["apps", "manifest", "launch"] as const) {
      const f=fixture(); delete f.environment.ATUM_MATRIX_APP_WORKSPACE_ENABLED;
      expect((await f.call(action)).status).toBe(503); expect(f.rpc).not.toHaveBeenCalled();
    }
    const f=fixture(); delete f.environment.ATUM_APP_LAUNCH_ENABLED;
    expect((await f.call("manifest")).status).toBe(200); f.rpc.mockClear();
    expect((await f.call("launch")).status).toBe(503); expect(f.rpc).not.toHaveBeenCalled();
    const limited=fixture(); limited.state.rateAllowed=false;
    const response=await limited.call("launch");
    expect(response.status).toBe(429); expect(response.headers.get("retry-after")).toBe("60");
    expect(limited.rpc.mock.calls.some(([name]) => name.includes("issue"))).toBe(false);
  });
  it("charges manifest reads to their own bucket so they cannot starve catalog or launch", async () => {
    const f=fixture(); f.state.deniedBuckets.add(`app-manifest:matrix:${principal}`);
    const manifest=await f.call("manifest");
    expect(manifest.status).toBe(429); expect(manifest.headers.get("retry-after")).toBe("60");
    const manifestLimit=f.rpc.mock.calls.find(([name, args]) => name === "check_rate_limit"
      && args.bucket_key === `app-manifest:matrix:${principal}`);
    expect(manifestLimit?.[1]).toMatchObject({ limit_count: 120, window_seconds: 3600 });
    expect((await f.call("apps")).status).toBe(200);
    expect((await f.call("launch")).status).toBe(200);
    const buckets=f.rpc.mock.calls.filter(([name]) => name === "check_rate_limit").map(([, args]) => args.bucket_key);
    expect(buckets.filter(bucket => bucket === `app-surface:matrix:${principal}`)).toHaveLength(2);
  });
  it("still fails catalog and launch closed when the app-surface bucket itself is exhausted", async () => {
    const f=fixture(); f.state.deniedBuckets.add(`app-surface:matrix:${principal}`);
    expect((await f.call("apps")).status).toBe(429);
    expect((await f.call("manifest")).status).toBe(200);
    expect((await f.call("launch")).status).toBe(429);
  });
});

describe("catalog web_origin", () => {
  const catalogApp = async (f: ReturnType<typeof fixture>, headers: Record<string, string> = {}) => {
    const response = await f.handle(new Request("https://untrusted-host.invalid/api/matrix/v1/apps",
      { headers: { authorization: "Bearer owner", ...headers } }), "apps");
    expect(response.status).toBe(200);
    const text = await response.text();
    return { text, app: JSON.parse(text).apps.find((entry: { app: string }) => entry.app === f.slug) };
  };

  it("carries the approved web origin for every caller, and only that key beyond the shared descriptor", async () => {
    const f = fixture();
    const workspace = await (await f.call("manifest")).json();
    for (const headers of [{}, { authorization: "Bearer ios-owner" }, { "Atum-App-Route-Review": "ios-non-commerce/1" }]) {
      const { app } = await catalogApp(f, headers);
      expect(app.web_origin).toBe("https://river.example");
      expect(app.web_origin).toBe(workspace.web_origin);
      const { web_origin: _origin, ...rest } = app;
      expect(JSON.stringify(rest)).toBe(JSON.stringify(workspace.descriptor));
    }
    // The manifest's descriptor stays without it: manifest bytes are unchanged.
    expect(workspace.descriptor).not.toHaveProperty("web_origin");
    expect(AppCatalogSchema.parse(JSON.parse((await catalogApp(f)).text)).apps[0]!.web_origin).toBe("https://river.example");
  });

  it("omits a registered origin the catalog schema refuses instead of failing the whole catalog", async () => {
    const f = fixture();
    f.registration.surface = { ...f.registration.surface!, web_origin: "https://river.example." };
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([f.registration]);
    f.state.approvedDigest = appRegistrationDigest(f.registration);
    const { app, text } = await catalogApp(f);
    expect(app).toBeDefined();
    expect(app).not.toHaveProperty("web_origin");
    expect(AppCatalogSchema.safeParse(JSON.parse(text)).success).toBe(true);
  });

  it("omits the key for an app without a surface", async () => {
    const f = fixture();
    f.registration.surface = null;
    f.registration.history = null;
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([f.registration]);
    f.state.approvedDigest = appRegistrationDigest(f.registration);
    const { app, text } = await catalogApp(f);
    expect(app).not.toHaveProperty("web_origin");
    expect(text).not.toContain("web_origin");
    expect(app.has_surface).toBe(false);
  });
});

describe("launch profile negotiation", () => {
  it("preserves the complete legacy workspace bytes and exposes v2 only by exact opt-in", async () => {
    const f = fixture();
    const baseline = await (await f.call("manifest")).text();
    f.state.launchProfile = "atum.app-launch/2";
    f.state.embed = { profile: "atum.panel/1", chrome: "host" };
    for (const headers of [{}, { "Atum-App-Launch-Profile": "atum.app-launch/1" },
      { "Atum-App-Launch-Profile": "2" }, { "Atum-App-Launch-Profile": "atum.app-launch/2, atum.app-launch/1" }]) {
      const response = await f.call("manifest", undefined, headers);
      expect(response.status).toBe(200);
      expect(response.headers.get("vary")).toBe("Atum-App-Launch-Profile, Atum-App-Panel-Profile, Atum-App-Manage-Profile, Atum-App-Route-Review, Atum-Panel-Context-Profile");
      expect(await response.text()).toBe(baseline);
    }
    const capable = await f.call("manifest", undefined, { "Atum-App-Launch-Profile": "atum.app-launch/2" });
    const workspace = await capable.json();
    expect(workspace.manifest.launch).toEqual({ profile: "atum.app-launch/2", path: "/atum/launch" });
    expect(workspace.manifest.embed).toEqual(f.state.embed);
    // The code is opaque: negotiation changes presentation, never authorization,
    // the version pin, route, approved endpoint or issuance function.
    f.state.landingPath = f.state.declarationPath = "/atum/launch/panel";
    for (const headers of [{}, { "Atum-App-Launch-Profile": "atum.app-launch/2" }]) {
      const response = await f.call("launch", undefined, headers);
      expect(response.status).toBe(200);
      expect((await response.json()).launch_url).toMatch(/^https:\/\/river.example\/atum\/launch\/panel\?code=/);
    }
  });
});

describe("app-panel manifest negotiation", () => {
  it("keeps legacy bodies identical and reads no panel without the exact header", async () => {
    const f = fixture();
    const before = await (await f.call("manifest")).text();
    f.state.panelDeclaration = { app_version_id: version, panel: { profile: "atum.app-panel/1", pages: [{ route_id: "home", glyph: "house" }] } };
    expect(await (await f.call("manifest")).text()).toBe(before);
    expect(f.rpc.mock.calls.some(([name]) => name === "app_panel_declaration")).toBe(false);
  });
  it("carries the pinned sibling with looks and refuses repin races", async () => {
    const f = fixture();
    const panel = { profile: "atum.app-panel/1", default_page: "home", pages: [{ route_id: "home", glyph: "house" }] };
    f.state.panelDeclaration = { app_version_id: version, panel };
    const headers = { "Atum-App-Panel-Profile": "atum.app-panel/1", "x-atum-look-pack": "1" };
    const response = await f.call("manifest", undefined, headers);
    expect(response.status).toBe(200);
    expect(response.headers.get("vary")).toContain("Atum-App-Panel-Profile");
    const body = await response.json();
    expect(body.app_panel).toEqual(panel); expect(body.manifest.app_panel).toBeUndefined();
    f.state.panelDeclaration = { app_version_id: peer, panel };
    expect((await f.call("manifest", undefined, headers)).status).toBe(503);
  });
});

describe("panel-context manifest negotiation", () => {
  const NEGOTIATED = { "Atum-App-Panel-Profile": "atum.app-panel/1", "Atum-Panel-Context-Profile": "atum.panel-context/1" };
  const granted = () => {
    const f = fixture();
    f.environment.ATUM_APP_BOTS_ENABLED = "true";
    f.environment.BOT_API_PANEL_CONTEXT_APP_IDS = f.registration.appId;
    f.state.panelDeclaration = { app_version_id: version, panel: { profile: "atum.app-panel/1", pages: [{ route_id: "home", glyph: "house" }] } };
    const bot = { slug: "river", v: 1, user_id: "@app-river:atumplatform.com", handle: "river_bot", display_name: "River",
      avatar: { url: "https://api.atumplatform.com/specialists/river-bot.png", sha256: "a".repeat(64) },
      device_generation: 1, device: null, state: "paused", groups: true, consent: "required", disclosure_version: 1,
      open_route_id: "chat", open_shared_memory: false, purchase_route_id: "chat", transport_mode: "bot_api" };
    f.state.bots = [bot];
    return { f, bot };
  };
  const read = async (f: ReturnType<typeof fixture>, headers: Record<string, string>) => {
    const response = await f.call("manifest", undefined, headers);
    expect(response.status).toBe(200);
    return { vary: response.headers.get("vary"), text: await response.text() };
  };

  it("adds the sibling for a granted Bot API app on desktop with the exact header", async () => {
    const { f } = granted();
    const result = await read(f, NEGOTIATED);
    const body = JSON.parse(result.text);
    expect(body.panel_context).toEqual({ profile: "atum.panel-context/1" });
    expect(body.manifest).not.toHaveProperty("panel_context");
    expect(result.vary).toContain("Atum-Panel-Context-Profile");
    // The sibling is the only difference from the same body without the header.
    const { panel_context: _sibling, ...rest } = body;
    const plain = await read(f, { "Atum-App-Panel-Profile": "atum.app-panel/1" });
    expect(JSON.parse(plain.text)).toEqual(rest);
    expect(plain.vary).toContain("Atum-Panel-Context-Profile");
  });
  it.each<[string, (f: ReturnType<typeof fixture>, bot: Record<string, unknown>) => void, Record<string, string>]>([
    ["another profile version", () => {}, { ...NEGOTIATED, "Atum-Panel-Context-Profile": "atum.panel-context/2" }],
    ["a header list", () => {}, { ...NEGOTIATED, "Atum-Panel-Context-Profile": "atum.panel-context/1, atum.panel-context/2" }],
    ["the iOS transport", () => {}, { ...NEGOTIATED, authorization: "Bearer ios-owner" }],
    ["no panel header", () => {}, { "Atum-Panel-Context-Profile": "atum.panel-context/1" }],
    ["no grant", f => { delete f.environment.BOT_API_PANEL_CONTEXT_APP_IDS; }, NEGOTIATED],
    ["a malformed grant", f => { f.environment.BOT_API_PANEL_CONTEXT_APP_IDS += ",*"; }, NEGOTIATED],
    ["a legacy bot", (_f, bot) => { bot.transport_mode = "legacy_turn"; }, NEGOTIATED],
    ["no bot", f => { f.state.bots = []; }, NEGOTIATED],
    ["no panel declaration", f => { f.state.panelDeclaration = null; }, NEGOTIATED],
  ])("omits the sibling with %s", async (_name, change, headers) => {
    const { f, bot } = granted();
    change(f, bot);
    expect(JSON.parse((await read(f, headers)).text)).not.toHaveProperty("panel_context");
  });
});

describe("native intake discovery", () => {
  const headers = { [APP_INTAKE_NEGOTIATION_HEADER]: APP_INTAKE_DIRECT_PROFILE };

  it.each(["moon", "andy", "skinexa"])("keeps the bundled %s registration unopted", async slug => {
    const registration = configuredAppRegistration(slug, {})!;
    if (slug !== "moon") expect(registration.specialist.intake).toBeUndefined();
    const f = fixture({ registration, slug });
    f.state.sessionRoutes = [];
    const response = await f.call("manifest", undefined, headers);
    expect(response.status).toBe(200);
    expect((await response.json()).manifest).not.toHaveProperty("intake_profile");
  });

  it.each([APP_INTAKE_DIRECT_PROFILE, "atum.app-intake-direct/2"])("shows %s only to negotiated clients on the approved pin", async profile => {
    const registration = { ...configuredAppRegistration("moon", {})!, intake_profile: profile };
    const f = fixture({ registration, slug: "moon" });
    f.state.sessionRoutes = [];
    const catalog = await f.call("apps");
    expect(catalog.status).toBe(200);
    expect((await catalog.json()).apps).toEqual(expect.arrayContaining([
      expect.objectContaining({ app: "moon", app_version_id: version, intake_profile: profile }),
    ]));
    const legacy = await f.call("manifest");
    expect(legacy.status).toBe(200);
    expect((await legacy.json()).manifest).not.toHaveProperty("intake_profile");
    const negotiated = await f.call("manifest", undefined, headers);
    expect(negotiated.status).toBe(200);
    expect(await negotiated.json()).toMatchObject({
      manifest: { app: { app_version_id: version }, intake_profile: profile },
      web_origin: registration.surface!.web_origin,
    });
    f.state.approvedDigest = appRegistrationDigest(configuredAppRegistration("moon", {})!);
    const staged = await f.call("manifest", undefined, headers);
    expect(staged.status).toBe(200);
    const workspace = await staged.json();
    expect(workspace.manifest).not.toHaveProperty("intake_profile");
    expect(workspace.descriptor).not.toHaveProperty("intake_profile");
    f.state.approvedDigest = "a".repeat(64);
    expect((await f.call("manifest", undefined, headers)).status).toBe(403);
  });
});


describe("iOS reviewed-route negotiation", () => {
  const IOS = { authorization: "Bearer ios-owner" };
  const REVIEW = { "Atum-App-Route-Review": "ios-non-commerce/1" };
  const CHIPS = { "Atum-App-Chips-Profile": "atum.chat-chips/1" };
  type Surface = NonNullable<ReturnType<typeof fixture>["registration"]["surface"]>;
  const item = (id: string, label: string, path: string, icon = "sparkle") => ({ id, label_en: label, label_vi: label, icon, path });
  /** Today's surface shape: a commerce composer action beside reviewed and unreviewed routes. */
  const baseSurface = (): Surface => ({ web_origin: "https://river.example",
    panel_menu: [item("home", "Home", "/embedded", "house"), item("today", "Today's box", "/today")],
    composer_actions: [item("today", "Today's box", "/today"), item("top-up", "Top up", "/pricing", "plus")],
    starter_chips: [{ id: "home_starter", label: { vi: "Nhà", en: "Home" }, action: { kind: "route", route_id: "home" } }],
    ios_non_commerce_route_ids: ["home"] });
  const withVariants = (surface: Surface): Surface => {
    for (const declared of [...surface.panel_menu, ...surface.composer_actions])
      if (declared.id === "today") declared.ios_route = { id: "today-reader", path: "/reader/today" };
    surface.ios_non_commerce_route_ids = ["home", "today-reader"];
    surface.chip_labels = { home_starter: { vi: "Mở nhà", en: "Open home" } };
    surface.starter_chips = [...surface.starter_chips!,
      { id: "reader_starter", label: { vi: "Đọc", en: "Read" }, action: { kind: "route", route_id: "today-reader" } }];
    return surface;
  };
  const appWith = (surface: Surface | null, sessionRoutes = ["home", "today", "top-up"]) => {
    const f = fixture();
    f.registration.surface = surface;
    if (!surface) f.registration.history = null; // history requires a surface
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([f.registration]);
    f.environment.BOT_API_CHIPS_EMIT = "true";
    f.state.approvedDigest = appRegistrationDigest(f.registration);
    f.state.sessionRoutes = sessionRoutes;
    return f;
  };
  const legacyCallers = [{}, REVIEW, { "Atum-App-Route-Review": "ios-non-commerce/2" }, IOS,
    { ...IOS, "Atum-App-Route-Review": "ios-non-commerce/1, ios-non-commerce/2" }, { ...IOS, "Atum-App-Route-Review": "" }];
  const manifest = async (f: ReturnType<typeof fixture>, headers: Record<string, string>) => {
    const response = await f.call("manifest", undefined, { ...CHIPS, ...headers });
    return { status: response.status, vary: response.headers.get("vary"), text: await response.text() };
  };

  it.each([
    ["a surface without a reviewed list", () => { const surface = baseSurface(); delete surface.ios_non_commerce_route_ids; delete surface.starter_chips; return surface; }],
    ["a reviewed list without variants", baseSurface],
    ["a reviewed list with variants", () => withVariants(baseSurface())],
  ])("serves today's bytes for %s to every caller but iOS with the exact header", async (_name, surface) => {
    const f = appWith(surface());
    const baseline = await manifest(f, {});
    expect(baseline.status).toBe(200);
    expect(baseline.vary).toBe("Atum-App-Launch-Profile, Atum-App-Panel-Profile, Atum-App-Manage-Profile, Atum-App-Route-Review, Atum-Panel-Context-Profile");
    for (const headers of legacyCallers) expect(await manifest(f, headers)).toEqual(baseline);
  });

  it("projects declarations added for iOS onto no legacy byte", async () => {
    const today = await manifest(appWith(baseSurface()), {});
    const declared = appWith(withVariants(baseSurface()));
    for (const headers of legacyCallers) {
      const legacy = await manifest(declared, headers);
      // The only legacy difference is the variant-targeting starter chip, resolved to its parent.
      const body = JSON.parse(legacy.text);
      expect(body.manifest.starter_chips.at(-1)).toEqual({ id: "reader_starter", label: { vi: "Đọc", en: "Read" }, action: { kind: "route", route_id: "today" } });
      body.manifest.starter_chips.pop();
      expect(JSON.stringify(body)).toBe(today.text);
    }
  });

  it("projects reviewed routes with variants substituted, plus commerce routes unchanged as hold-only", async () => {
    const f = appWith(withVariants(baseSurface()), ["home", "today", "top-up", "today-reader"]);
    const legacy = JSON.parse((await manifest(f, {})).text).manifest;
    const reviewed = await manifest(f, { ...IOS, ...REVIEW });
    expect(reviewed.status).toBe(200);
    expect(reviewed.vary).toContain("Atum-App-Route-Review");
    const body = JSON.parse(reviewed.text);
    expect(AppWorkspaceSchema.safeParse(body).success).toBe(true);
    const legacyTopUp = legacy.routes.find((route: { id: string }) => route.id === "top-up");
    expect(legacyTopUp).toMatchObject({ path: "/pricing", session: "required" });
    expect(body.manifest.routes).toEqual([
      legacy.routes[0],
      { id: "today-reader", label: { vi: "Today's box", en: "Today's box" }, icon: "sparkle", path: "/reader/today",
        placements: ["menu", "composer"], session: "required" },
      legacyTopUp,
    ]);
    for (const route of body.manifest.routes) expect(Object.keys(route)).toEqual(Object.keys(legacy.routes[0]));
    // The substituted parent is neither shown nor held.
    expect(body.manifest.routes.map((route: { id: string }) => route.id)).not.toContain("today");
    // Everything but routes and starter chips is the legacy projection.
    const { routes: _r, starter_chips: reviewedChips, ...reviewedRest } = body.manifest;
    const { routes: _l, starter_chips: legacyChips, ...legacyRest } = legacy;
    expect(reviewedRest).toEqual(legacyRest);
    expect(reviewedChips.map((chip: { action: { route_id: string } }) => chip.action.route_id)).toEqual(["home", "today-reader"]);
    expect(legacyChips.map((chip: { action: { route_id: string } }) => chip.action.route_id)).toEqual(["home", "today"]);
    // A variant not yet in the launch declaration stays session-free.
    const pending = appWith(withVariants(baseSurface()));
    expect(JSON.parse((await manifest(pending, { ...IOS, ...REVIEW })).text).manifest.routes[1].session).toBe("none");
  });

  it("filters a reviewed list without variants to the listed ids plus hold-only commerce routes", async () => {
    const f = appWith(baseSurface());
    const body = JSON.parse((await manifest(f, { ...IOS, ...REVIEW })).text);
    const legacy = JSON.parse((await manifest(f, {})).text);
    expect(body.manifest.routes).toEqual([legacy.manifest.routes[0], legacy.manifest.routes[2]]);
    expect(body.manifest.routes[1].id).toBe("top-up");
  });

  it("holds commerce ids the way the iOS classifier normalises them", async () => {
    const surface = baseSurface();
    surface.composer_actions = [...surface.composer_actions, item("top_up", "Credits", "/credits")];
    const f = appWith(surface, ["home"]);
    const ids = JSON.parse((await manifest(f, { ...IOS, ...REVIEW })).text).manifest.routes.map((route: { id: string }) => route.id);
    expect(ids).toEqual(["home", "top-up", "top_up"]);
  });

  it("serves only hold-only routes when nothing is reviewed", async () => {
    const surface = baseSurface(); delete surface.ios_non_commerce_route_ids; delete surface.starter_chips;
    const body = JSON.parse((await manifest(appWith(surface), { ...IOS, ...REVIEW })).text);
    expect(body.manifest.routes.map((route: { id: string }) => route.id)).toEqual(["top-up"]);
  });

  it("serves a valid manifest with no routes when nothing is reviewed or held", async () => {
    const surface = baseSurface(); delete surface.ios_non_commerce_route_ids; delete surface.starter_chips;
    surface.composer_actions = surface.composer_actions.filter(declared => declared.id !== "top-up");
    const f = appWith(surface, ["home"]);
    const reviewed = await manifest(f, { ...IOS, ...REVIEW });
    expect(reviewed.status).toBe(200);
    const body = JSON.parse(reviewed.text);
    expect(AppWorkspaceSchema.safeParse(body).success).toBe(true);
    expect(body.manifest.routes).toEqual([]);
    expect(body.manifest).not.toHaveProperty("starter_chips");
    expect(body.manifest.launch).toEqual({ profile: "atum.app-launch/1", path: "/atum/launch" });
  });

  it("refuses the reviewed projection to an app without a surface exactly as today", async () => {
    const f = appWith(null);
    expect((await manifest(f, { ...IOS, ...REVIEW })).status).toBe(403);
    expect((await manifest(f, {})).status).toBe(403);
  });

  it("accepts a launch declaration naming a variant for every reader, and still refuses an undeclared id", async () => {
    const f = appWith(withVariants(baseSurface()), ["home", "today-reader"]);
    for (const headers of [{}, IOS, { ...IOS, ...REVIEW }]) expect((await manifest(f, headers)).status).toBe(200);
    f.state.sessionRoutes = ["home", "missing"];
    for (const headers of [{}, { ...IOS, ...REVIEW }]) expect((await manifest(f, headers)).status).toBe(503);
  });

  it("withholds an app panel naming an unreviewed page from the reviewed projection only", async () => {
    const f = appWith(withVariants(baseSurface()));
    const PANEL = { "Atum-App-Panel-Profile": "atum.app-panel/1" };
    f.state.panelDeclaration = { app_version_id: version, panel: { profile: "atum.app-panel/1", pages: [{ route_id: "home", glyph: "house" }] } };
    expect(JSON.parse((await manifest(f, { ...IOS, ...REVIEW, ...PANEL })).text).app_panel.pages).toEqual([{ route_id: "home", glyph: "house" }]);
    f.state.panelDeclaration = { app_version_id: version, panel: { profile: "atum.app-panel/1", pages: [{ route_id: "today", glyph: "house" }] } };
    expect(JSON.parse((await manifest(f, PANEL)).text).app_panel.pages).toEqual([{ route_id: "today", glyph: "house" }]);
    const reviewed = await manifest(f, { ...IOS, ...REVIEW, ...PANEL });
    expect(reviewed.status).toBe(200);
    expect(JSON.parse(reviewed.text)).not.toHaveProperty("app_panel");
  });

  describe("launch", () => {
    const launch = async (f: ReturnType<typeof fixture>, routeId: string, headers: Record<string, string>) => {
      const before = f.rpc.mock.calls.length;
      const response = await f.call("launch", { app_version_id: version, route_id: routeId }, headers);
      const calls = f.rpc.mock.calls.slice(before);
      return { status: response.status, vary: response.headers.get("vary"), body: await response.json(),
        minted: calls.some(([name]) => name === "matrix_issue_app_launch_code_for_version"),
        launchBudget: calls.some(([name, args]) => name === "check_rate_limit" && String(args.bucket_key).startsWith("app-launch-issue:")) };
    };

    it("keeps today's launch for every caller but iOS with the exact header", async () => {
      const f = appWith(withVariants(baseSurface()), ["home", "today", "top-up", "today-reader"]);
      for (const headers of legacyCallers) {
        const result = await launch(f, "top-up", headers);
        expect(result.status).toBe(200);
        expect(result.vary).toBe("Atum-App-Route-Review");
        expect(result.body.launch_url).toMatch(/^https:\/\/river\.example\/atum\/launch\?code=/);
        // Variants are never legacy routes.
        expect((await launch(f, "today-reader", headers)).body.details.launch_error).toBe("route_unknown");
      }
    });

    it("refuses an unreviewed route before any budget or code, and issues reviewed routes and variants", async () => {
      const f = appWith(withVariants(baseSurface()), ["home", "today", "top-up", "today-reader"]);
      // top-up is in the reviewed manifest (hold-only, session-required) yet never launches.
      expect(JSON.parse((await manifest(f, { ...IOS, ...REVIEW })).text).manifest.routes
        .find((route: { id: string }) => route.id === "top-up")).toMatchObject({ session: "required" });
      for (const routeId of ["top-up", "today"]) {
        const refused = await launch(f, routeId, { ...IOS, ...REVIEW });
        expect(refused.status).toBe(403);
        expect(refused.body.details.launch_error).toBe("route_unknown");
        expect(refused.minted).toBe(false);
        expect(refused.launchBudget).toBe(false);
      }
      for (const routeId of ["home", "today-reader"]) {
        const issued = await launch(f, routeId, { ...IOS, ...REVIEW });
        expect(issued.status).toBe(200);
        expect(issued.minted).toBe(true);
        const call = f.rpc.mock.calls.filter(([name]) => name === "matrix_issue_app_launch_code_for_version").at(-1)!;
        expect(call[1].target_route_id).toBe(routeId);
      }
    });

    it("holds the purchase route under a neutral path: projected unchanged, never launchable or a panel page", async () => {
      const surface = withVariants(baseSurface());
      surface.panel_menu = [...surface.panel_menu, item("chat", "Credits", "/credits")];
      const f = appWith(surface, ["home", "today-reader", "chat"]);
      f.environment.ATUM_APP_BOTS_ENABLED = "true";
      f.state.bots = [{ slug: "river", v: 1, user_id: "@app-moon:atumplatform.com", handle: "moon_bot", display_name: "Moon",
        avatar: { url: "https://api.atumplatform.com/specialists/moon-bot.png", sha256: "a".repeat(64) },
        device_generation: 1, device: null, state: "paused", groups: true, consent: "required", disclosure_version: 1,
        open_route_id: "chat", open_shared_memory: true, purchase_route_id: "chat", transport_mode: "bot_api" }];
      const legacy = JSON.parse((await manifest(f, {})).text);
      const reviewed = JSON.parse((await manifest(f, { ...IOS, ...REVIEW })).text);
      expect(reviewed.descriptor.bot.purchase_route_id).toBe("chat");
      const legacyChat = legacy.manifest.routes.find((route: { id: string }) => route.id === "chat");
      expect(reviewed.manifest.routes.find((route: { id: string }) => route.id === "chat")).toEqual(legacyChat);
      expect(legacyChat).toMatchObject({ path: "/credits", session: "required" });

      const refused = await launch(f, "chat", { ...IOS, ...REVIEW });
      expect(refused.status).toBe(403);
      expect(refused.body.details.launch_error).toBe("route_unknown");
      expect(refused.minted).toBe(false);
      expect(refused.launchBudget).toBe(false);
      for (const headers of [{}, IOS]) expect((await launch(f, "chat", headers)).status).toBe(200);

      const PANEL = { "Atum-App-Panel-Profile": "atum.app-panel/1" };
      f.state.panelDeclaration = { app_version_id: version, panel: { profile: "atum.app-panel/1", pages: [{ route_id: "chat", glyph: "house" }] } };
      expect(JSON.parse((await manifest(f, PANEL)).text).app_panel.pages).toEqual([{ route_id: "chat", glyph: "house" }]);
      expect(JSON.parse((await manifest(f, { ...IOS, ...REVIEW, ...PANEL })).text)).not.toHaveProperty("app_panel");
    });

    it("launches a variant only once the active endpoint lists it as a session route", async () => {
      const f = appWith(withVariants(baseSurface()), ["home", "today"]);
      const result = await launch(f, "today-reader", { ...IOS, ...REVIEW });
      expect(result.status).toBe(403);
      expect(result.body.details.launch_error).toBe("route_session_not_required");
      expect(result.minted).toBe(false);
    });
  });
});

describe("catalog about fields and app_manage negotiation", () => {
  const IOS = { authorization: "Bearer ios-owner" };
  const REVIEW = { "Atum-App-Route-Review": "ios-non-commerce/1" };
  const MANAGE = { "Atum-App-Manage-Profile": "atum.app-manage/1" };
  const PANEL = { "Atum-App-Panel-Profile": "atum.app-panel/1" };
  const ABOUT = {
    developer_name: "River Studio",
    website_url: "https://river.example/",
    privacy_url: "https://river.example/legal/privacy",
    terms_url: "https://river.example/legal/terms",
    support_url: "https://support.river.example/help",
  };
  const item = (id: string, label: string, path: string, icon = "user-circle") => ({ id, label_en: label, label_vi: label, icon, path });

  const catalogApp = async (f: ReturnType<typeof fixture>, headers: Record<string, string> = {}) => {
    const response = await f.handle(new Request("https://untrusted-host.invalid/api/matrix/v1/apps",
      { headers: { authorization: "Bearer owner", ...headers } }), "apps");
    expect(response.status).toBe(200);
    const text = await response.text();
    return { text, app: JSON.parse(text).apps.find((entry: { app: string }) => entry.app === f.slug) };
  };

  const makeManagedApp = (options: {
    about?: typeof ABOUT;
    manage?: { account_route_id?: string; settings_route_id?: string };
    sessionRoutes?: string[];
    launchProfile?: string;
    noLaunch?: boolean;
    bot?: { transport_mode: "legacy_turn" | "bot_api"; open_route_id?: string; purchase_route_id?: string } | null;
    reviewed?: string[];
    accountVariant?: boolean;
    extraMenu?: Array<ReturnType<typeof item>>;
  } = {}) => {
    const f = fixture();
    if (options.about) {
      f.registration.presentation = { ...f.registration.presentation, about: options.about };
    }
    const accountItem = {
      ...item("account", "Account", "/account", "user-circle"),
      ...(options.accountVariant ? { ios_route: { id: "account-reader", path: "/reader/account" } } : {}),
    };
    const settingsItem = item("settings", "Settings", "/settings", "sliders-horizontal");
    const freeItem = item("help", "Help", "/help", "info");
    f.registration.surface = {
      web_origin: "https://river.example",
      panel_menu: [
        item("home", "Home", "/embedded", "house"),
        accountItem,
        settingsItem,
        freeItem,
        ...(options.extraMenu ?? []),
      ],
      composer_actions: [item("top-up", "Top up", "/pricing", "plus")],
      ...(options.reviewed ? { ios_non_commerce_route_ids: options.reviewed } : {}),
      ...(options.manage ? { manage: options.manage } : {}),
    };
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([f.registration]);
    f.state.approvedDigest = appRegistrationDigest(f.registration);
    f.state.sessionRoutes = options.sessionRoutes ?? ["home", "account", "settings", ...(options.accountVariant ? ["account-reader"] : [])];
    f.state.launchProfile = options.launchProfile ?? "atum.app-launch/2";
    if (options.noLaunch) f.state.declarationPath = "";
    f.state.panelDeclaration = { app_version_id: version, panel: { profile: "atum.app-panel/1", pages: [{ route_id: "home", glyph: "house" }] } };
    const effectiveBot = options.bot === undefined ? { transport_mode: "legacy_turn" as const } : options.bot;
    if (effectiveBot) {
      f.environment.ATUM_APP_BOTS_ENABLED = "true";
      f.state.bots = [{
        slug: "river", v: 1, user_id: "@app-river:atumplatform.com", handle: "river_bot", display_name: "River",
        avatar: { url: "https://api.atumplatform.com/specialists/river-bot.png", sha256: "a".repeat(64) },
        device_generation: 1, device: null, state: "paused", groups: true, consent: "required", disclosure_version: 1,
        open_route_id: effectiveBot.open_route_id ?? "chat", open_shared_memory: false,
        purchase_route_id: effectiveBot.purchase_route_id ?? "chat", transport_mode: effectiveBot.transport_mode,
      }];
    }
    return f;
  };

  it("emits About fields in the catalog only when declared and keeps un-negotiated manifests byte-identical", async () => {
    const withoutAbout = makeManagedApp();
    const withAbout = makeManagedApp({ about: ABOUT });

    const baselineCatalog = await catalogApp(withoutAbout);
    for (const key of ["developer_name", "website_url", "privacy_url", "terms_url", "support_url"]) {
      expect(baselineCatalog.app).not.toHaveProperty(key);
    }

    const aboutCatalog = await catalogApp(withAbout);
    expect(aboutCatalog.app).toMatchObject(ABOUT);
    expect(AppCatalogSchema.safeParse(JSON.parse(aboutCatalog.text)).success).toBe(true);
    // Differs from the non-About catalog entry ONLY by the five About keys.
    const { developer_name: _d, website_url: _w, privacy_url: _p, terms_url: _t, support_url: _s, ...stripped } = aboutCatalog.app;
    expect(JSON.stringify(stripped)).toBe(JSON.stringify(baselineCatalog.app));

    // Un-negotiated manifest stays byte-identical, embedded descriptor included.
    const baselineManifest = await (await withoutAbout.call("manifest")).text();
    const aboutManifest = await (await withAbout.call("manifest")).text();
    expect(aboutManifest).toBe(baselineManifest);
    expect(JSON.parse(aboutManifest).descriptor).not.toHaveProperty("terms_url");
    expect(JSON.parse(aboutManifest).descriptor).not.toHaveProperty("developer_name");
  });

  it("emits About fields in the catalog for a chat-only app with no surface", async () => {
    const f = fixture();
    f.registration.presentation = { ...f.registration.presentation, about: ABOUT };
    f.registration.surface = null;
    f.registration.history = null;
    f.environment.ATUM_APP_REGISTRATIONS_JSON = JSON.stringify([f.registration]);
    f.state.approvedDigest = appRegistrationDigest(f.registration);
    const { app, text } = await catalogApp(f);
    expect(app).toMatchObject({ has_surface: false, ...ABOUT });
    expect(app).not.toHaveProperty("web_origin");
    expect(AppCatalogSchema.safeParse(JSON.parse(text)).success).toBe(true);
  });

  it("keeps manifest bytes identical without Atum-App-Manage-Profile and emits app_manage on exact desktop negotiation", async () => {
    const plain = makeManagedApp({ about: ABOUT });
    const declared = makeManagedApp({
      about: ABOUT,
      manage: { account_route_id: "account", settings_route_id: "settings" },
    });

    const baseline = await (await plain.call("manifest")).text();
    // Without the manage header (or with wrong values), the response is byte-identical.
    for (const headers of [
      {},
      { "Atum-App-Manage-Profile": "atum.app-manage/2" },
      { "Atum-App-Manage-Profile": "" },
      { "Atum-App-Manage-Profile": "atum.app-manage/1, atum.app-manage/2" },
    ]) {
      const response = await declared.call("manifest", undefined, headers);
      expect(response.status).toBe(200);
      expect(response.headers.get("vary")).toContain("Atum-App-Manage-Profile");
      expect(await response.text()).toBe(baseline);
    }

    const negotiated = await declared.call("manifest", undefined, { ...MANAGE, ...PANEL });
    expect(negotiated.status).toBe(200);
    expect(negotiated.headers.get("vary")).toBe("Atum-App-Launch-Profile, Atum-App-Panel-Profile, Atum-App-Manage-Profile, Atum-App-Route-Review, Atum-Panel-Context-Profile");
    const body = await negotiated.json();
    expect(body.app_manage).toEqual({
      profile: "atum.app-manage/1",
      account_route_id: "account",
      settings_route_id: "settings",
    });
    expect(body.manifest.app_manage).toBeUndefined();
    expect(body.app_panel.pages).toEqual([{ route_id: "home", glyph: "house" }]);
  });

  it("enforces iOS route review: variant id with both headers, no sibling without review, unlisted parent dropped", async () => {
    const f = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader", "settings"],
      accountVariant: true,
    });
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});

    // iOS with manage header but NO review header: no app_manage, un-reviewed routes unchanged.
    const iosBaseline = await (await f.call("manifest", undefined, IOS)).text();
    const iosNoReview = await f.call("manifest", undefined, { ...IOS, ...MANAGE });
    expect(iosNoReview.status).toBe(200);
    expect(await iosNoReview.text()).toBe(iosBaseline);
    expect(errorSpy).toHaveBeenCalledWith("app-manifest: app_manage role dropped", { app: "river", role: "account_route_id", rule: 2 });
    expect(errorSpy).toHaveBeenCalledWith("app-manifest: app_manage role dropped", { app: "river", role: "settings_route_id", rule: 2 });

    // iOS with BOTH headers: emits variant id for account and reviewed id for settings; pages unchanged.
    const iosReviewed = await f.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE, ...PANEL });
    expect(iosReviewed.status).toBe(200);
    const body = await iosReviewed.json();
    expect(body.app_manage).toEqual({
      profile: "atum.app-manage/1",
      account_route_id: "account-reader",
      settings_route_id: "settings",
    });
    expect(body.app_panel.pages).toEqual([{ route_id: "home", glyph: "house" }]);

    // Launch on iOS reviewed refuses unreviewed parent id and accepts reviewed variant id.
    const refused = await f.call("launch", { app_version_id: version, route_id: "account" }, { ...IOS, ...REVIEW });
    expect(refused.status).toBe(403);
    expect((await refused.json()).details.launch_error).toBe("route_unknown");
    const allowed = await f.call("launch", { app_version_id: version, route_id: "account-reader" }, { ...IOS, ...REVIEW });
    expect(allowed.status).toBe(200);

    // Unlisted settings route is dropped on iOS reviewed while reviewed variant survives.
    const partial = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader"],
      accountVariant: true,
    });
    const partialBody = await (await partial.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE, ...PANEL })).json();
    expect(partialBody.app_manage).toEqual({ profile: "atum.app-manage/1", account_route_id: "account-reader" });
    expect(partialBody.app_panel.pages).toEqual([{ route_id: "home", glyph: "house" }]);
  });

  it("drops roles that are session-free, have no launch declaration, are the open route, or are hold-only purchase routes", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});

    // Session-free settings route dropped; session-required account survives.
    const sessionFree = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "help" },
      sessionRoutes: ["home", "account"],
    });
    const sessionFreeBody = await (await sessionFree.call("manifest", undefined, { ...MANAGE, ...PANEL })).json();
    expect(sessionFreeBody.app_manage).toEqual({ profile: "atum.app-manage/1", account_route_id: "account" });
    expect(sessionFreeBody.app_panel.pages).toEqual([{ route_id: "home", glyph: "house" }]);
    expect(errorSpy).toHaveBeenCalledWith("app-manifest: app_manage role dropped", { app: "river", role: "settings_route_id", rule: 5 });

    // No launch declaration at all: both roles drop, sibling omitted, manifest 200.
    const noLaunch = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      sessionRoutes: [],
      bot: null,
    });
    noLaunch.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      if (name === "app_launch_declaration") return { data: null, error: null };
      if (name === "roster_policy_effective") return { data: { audience: "public", entries: [] }, error: null };
      if (name === "check_rate_limit") return { data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null };
      if (name === "matrix_app_connection_state") return { data: { state: "linked", readiness: "ready", connection_required: true, available: true, installation_id: installation, pairwise_subject: subject, link_epoch: 3 }, error: null };
      if (name === "app_network_declaration") return { data: { app_version_id: version, network_origins: [] }, error: null };
      if (name === "app_panel_declaration") return { data: noLaunch.state.panelDeclaration, error: null };
      throw new Error(`unexpected RPC ${name} ${JSON.stringify(args)}`);
    });
    const noLaunchResponse = await noLaunch.call("manifest", undefined, { ...MANAGE, ...PANEL });
    expect(noLaunchResponse.status).toBe(200);
    const noLaunchBody = await noLaunchResponse.json();
    expect(noLaunchBody).not.toHaveProperty("app_manage");
    expect(noLaunchBody.app_panel.pages).toEqual([{ route_id: "home", glyph: "house" }]);

    // Open route dropped (rule 6); purchase hold-only route dropped on iOS reviewed (rule 4).
    const botRoutes = makeManagedApp({
      extraMenu: [item("chat", "Chat", "/chat", "chat-circle")],
      manage: { account_route_id: "chat", settings_route_id: "settings" },
      reviewed: ["home", "settings"],
      sessionRoutes: ["home", "chat", "settings"],
      bot: { transport_mode: "legacy_turn", open_route_id: "chat", purchase_route_id: "chat" },
    });
    const desktopBotBody = await (await botRoutes.call("manifest", undefined, MANAGE)).json();
    expect(desktopBotBody.app_manage).toEqual({ profile: "atum.app-manage/1", settings_route_id: "settings" });
    expect(errorSpy).toHaveBeenCalledWith("app-manifest: app_manage role dropped", { app: "river", role: "account_route_id", rule: 6 });
    const iosBotBody = await (await botRoutes.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE })).json();
    expect(iosBotBody.app_manage).toEqual({ profile: "atum.app-manage/1", settings_route_id: "settings" });
    expect(errorSpy).toHaveBeenCalledWith("app-manifest: app_manage role dropped", { app: "river", role: "account_route_id", rule: 4 });
  });

  it("enforces Revision 3 R3-A1 for Bot API apps: requires active v2 launch profile and session declarations for role and launchable variant on desktop and iOS alike", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});

    // Bot API app on v1 launch profile -> roles omitted on BOTH desktop and iOS.
    const botApiV1 = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader", "settings"],
      accountVariant: true,
      sessionRoutes: ["home", "account", "account-reader", "settings"],
      launchProfile: "atum.app-launch/1",
      bot: { transport_mode: "bot_api" },
    });
    expect(await (await botApiV1.call("manifest", undefined, MANAGE)).json()).not.toHaveProperty("app_manage");
    expect(await (await botApiV1.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE })).json()).not.toHaveProperty("app_manage");

    // Bot API app on v2 launch profile where variant lacks session declaration -> account role omitted on BOTH desktop and iOS.
    const botApiMissingVariant = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader", "settings"],
      accountVariant: true,
      sessionRoutes: ["home", "account", "settings"],
      launchProfile: "atum.app-launch/2",
      bot: { transport_mode: "bot_api" },
    });
    expect((await (await botApiMissingVariant.call("manifest", undefined, MANAGE)).json()).app_manage).toEqual({
      profile: "atum.app-manage/1",
      settings_route_id: "settings",
    });
    expect((await (await botApiMissingVariant.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE })).json()).app_manage).toEqual({
      profile: "atum.app-manage/1",
      settings_route_id: "settings",
    });

    // Bot API app on v2 launch profile where parent lacks session declaration -> account role omitted on BOTH desktop and iOS.
    const botApiMissingParent = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader", "settings"],
      accountVariant: true,
      sessionRoutes: ["home", "account-reader", "settings"],
      launchProfile: "atum.app-launch/2",
      bot: { transport_mode: "bot_api" },
    });
    expect((await (await botApiMissingParent.call("manifest", undefined, MANAGE)).json()).app_manage).toEqual({
      profile: "atum.app-manage/1",
      settings_route_id: "settings",
    });
    expect((await (await botApiMissingParent.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE })).json()).app_manage).toEqual({
      profile: "atum.app-manage/1",
      settings_route_id: "settings",
    });

    // Bot API app on v2 launch profile with BOTH parent and launchable variant declared -> emitted on desktop (parent) and iOS (variant).
    const botApiV2Ready = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader", "settings"],
      accountVariant: true,
      sessionRoutes: ["home", "account", "account-reader", "settings"],
      launchProfile: "atum.app-launch/2",
      bot: { transport_mode: "bot_api" },
    });
    expect((await (await botApiV2Ready.call("manifest", undefined, MANAGE)).json()).app_manage).toEqual({
      profile: "atum.app-manage/1",
      account_route_id: "account",
      settings_route_id: "settings",
    });
    expect((await (await botApiV2Ready.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE })).json()).app_manage).toEqual({
      profile: "atum.app-manage/1",
      account_route_id: "account-reader",
      settings_route_id: "settings",
    });
    expect(errorSpy).toHaveBeenCalledWith("app-manifest: app_manage role dropped", { app: "river", role: "account_route_id", rule: 5 });
  });

  it("enforces lock-free fail-closed Rule 5 via app_bot_catalog only (no bot_api_health): unbound/non-bot drops on v1 and v2, flag-off bot_api/error drops, legacy_turn v1 emits", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});

    // 1. Active app with no app_bot_catalog row (unbound Bot API bot OR non-bot v1 app):
    //    fails closed for Rule 5 on v1 launch without ever calling `bot_api_health`.
    //    v1 management roles MUST drop on BOTH desktop and reviewed iOS.
    const noCatalogV1 = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader", "settings"],
      accountVariant: true,
      sessionRoutes: ["home", "account", "account-reader", "settings"],
      launchProfile: "atum.app-launch/1",
    });
    noCatalogV1.environment.ATUM_APP_BOTS_ENABLED = "true";
    noCatalogV1.state.bots = [];
    const noCatalogDesktop = await (await noCatalogV1.call("manifest", undefined, MANAGE)).json();
    expect(noCatalogDesktop.descriptor.bot).toBeNull();
    expect(noCatalogDesktop).not.toHaveProperty("app_manage");
    const noCatalogIos = await (await noCatalogV1.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE })).json();
    expect(noCatalogIos.descriptor.bot).toBeNull();
    expect(noCatalogIos).not.toHaveProperty("app_manage");
    expect(noCatalogV1.rpc).not.toHaveBeenCalledWith("bot_api_health", expect.anything());

    // 2. Active app with no catalog row on v2 launch (`atum.app-launch/2`) ALSO fails closed
    //    on BOTH desktop and reviewed iOS, because `0630` v2 signed-launch issuance requires a
    //    registered Bot API app (`bot_api_unknown_app` otherwise).
    const noCatalogV2 = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader", "settings"],
      accountVariant: true,
      sessionRoutes: ["home", "account", "account-reader", "settings"],
      launchProfile: "atum.app-launch/2",
    });
    noCatalogV2.environment.ATUM_APP_BOTS_ENABLED = "true";
    noCatalogV2.state.bots = [];
    const noCatalogV2Desktop = await (await noCatalogV2.call("manifest", undefined, MANAGE)).json();
    expect(noCatalogV2Desktop.descriptor.bot).toBeNull();
    expect(noCatalogV2Desktop).not.toHaveProperty("app_manage");
    const noCatalogV2Ios = await (await noCatalogV2.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE })).json();
    expect(noCatalogV2Ios.descriptor.bot).toBeNull();
    expect(noCatalogV2Ios).not.toHaveProperty("app_manage");
    expect(noCatalogV2.rpc).not.toHaveBeenCalledWith("bot_api_health", expect.anything());

    // 3. Shell's public bot flag ATUM_APP_BOTS_ENABLED is off: descriptor.bot is null,
    //    yet read-only app_bot_catalog sees transport_mode = bot_api -> v1 roles MUST drop on
    //    BOTH readers without leaking descriptor.bot or calling bot_api_health.
    const flagOffBotApi = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader", "settings"],
      accountVariant: true,
      sessionRoutes: ["home", "account", "account-reader", "settings"],
      launchProfile: "atum.app-launch/1",
      bot: { transport_mode: "bot_api" },
    });
    flagOffBotApi.environment.ATUM_APP_BOTS_ENABLED = "false";
    const flagOffDesktop = await (await flagOffBotApi.call("manifest", undefined, MANAGE)).json();
    expect(flagOffDesktop.descriptor.bot).toBeNull();
    expect(flagOffDesktop).not.toHaveProperty("app_manage");
    const flagOffIos = await (await flagOffBotApi.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE })).json();
    expect(flagOffIos.descriptor.bot).toBeNull();
    expect(flagOffIos).not.toHaveProperty("app_manage");
    expect(flagOffBotApi.rpc).not.toHaveBeenCalledWith("bot_api_health", expect.anything());

    // 4. Read-only app_bot_catalog failure when ATUM_APP_BOTS_ENABLED is off fails closed
    //    (soft omission, manifest stays 200) on BOTH readers without calling bot_api_health.
    const catalogError = makeManagedApp({
      manage: { account_route_id: "account", settings_route_id: "settings" },
      reviewed: ["home", "account-reader", "settings"],
      accountVariant: true,
      sessionRoutes: ["home", "account", "account-reader", "settings"],
      launchProfile: "atum.app-launch/1",
    });
    catalogError.environment.ATUM_APP_BOTS_ENABLED = "false";
    catalogError.state.rpcError = "app_bot_catalog";
    const catalogErrDesktopResp = await catalogError.call("manifest", undefined, MANAGE);
    expect(catalogErrDesktopResp.status).toBe(200);
    expect(await catalogErrDesktopResp.json()).not.toHaveProperty("app_manage");
    const catalogErrIosResp = await catalogError.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE });
    expect(catalogErrIosResp.status).toBe(200);
    expect(await catalogErrIosResp.json()).not.toHaveProperty("app_manage");
    expect(catalogError.rpc).not.toHaveBeenCalledWith("bot_api_health", expect.anything());

    // 5. Genuine legacy_turn bot app with explicit catalog row on v1 launch (both with
    //    ATUM_APP_BOTS_ENABLED on and off) emits roles on BOTH desktop and reviewed iOS.
    for (const flag of ["true", "false"] as const) {
      const legacyBot = makeManagedApp({
        manage: { account_route_id: "account", settings_route_id: "settings" },
        reviewed: ["home", "account-reader", "settings"],
        accountVariant: true,
        sessionRoutes: ["home", "account", "account-reader", "settings"],
        launchProfile: "atum.app-launch/1",
        bot: { transport_mode: "legacy_turn" },
      });
      legacyBot.environment.ATUM_APP_BOTS_ENABLED = flag;
      expect((await (await legacyBot.call("manifest", undefined, MANAGE)).json()).app_manage).toEqual({
        profile: "atum.app-manage/1",
        account_route_id: "account",
        settings_route_id: "settings",
      });
      expect((await (await legacyBot.call("manifest", undefined, { ...IOS, ...REVIEW, ...MANAGE })).json()).app_manage).toEqual({
        profile: "atum.app-manage/1",
        account_route_id: "account-reader",
        settings_route_id: "settings",
      });
      expect(legacyBot.rpc).not.toHaveBeenCalledWith("bot_api_health", expect.anything());
    }
    expect(errorSpy).toHaveBeenCalledWith("app-manifest: app_manage role dropped", { app: "river", role: "account_route_id", rule: 5 });
  });
});
