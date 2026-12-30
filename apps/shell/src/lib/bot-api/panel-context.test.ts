// @vitest-environment node
import { readFileSync } from "node:fs";
import { beforeEach, describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));

import type { AtumPanelContext } from "@atum/protocol";
import { appRegistrationDigest, configuredAppRegistration } from "../app-registration";
import { resetAppRegistryShadow } from "../app-registry-shadow";
import { resolvePanelContextSurface } from "../app-manifest";
import { RIVER, registryFixture } from "../__tests__/app-registry-fixture";
import {
  PANEL_CONTEXT_ROUTE_POLICY,
  admissiblePanelContext,
  admitPanelContext,
  detachPanelContext,
  isPanelContextGranted,
  panelContextAppIds,
  panelContextSurface,
  type PanelContextRoute,
  type PanelContextSurface,
} from "./panel-context";

const vectors = JSON.parse(readFileSync("../../packages/app-protocol/vectors/panel-context-v1.json", "utf8")) as {
  route_policy: unknown;
  surfaces: Record<string, { app_id: string; routes: PanelContextRoute[]; panel_route_ids: string[];
    excluded_route_ids: string[]; launch_path: string | null; eligible: string[] }>;
  route_cases: { name: string; surface: string; allowed: boolean; context: AtumPanelContext }[];
};
const VERSION = "22222222-2222-4222-8222-222222222222";
const surfaceOf = (name: string): PanelContextSurface => {
  const entry = vectors.surfaces[name]!;
  return panelContextSurface({ appId: entry.app_id, appVersionId: VERSION, routes: entry.routes,
    panelRouteIds: entry.panel_route_ids, excludedRouteIds: entry.excluded_route_ids, launchPath: entry.launch_path });
};
const ANDY = "00000000-0000-4000-8000-000000000003";
const TAYLOR = "00000000-0000-4000-8000-000000000005";

describe("route policy vectors", () => {
  it("publishes the policy this Shell enforces, unchanged", () => {
    expect(vectors.route_policy).toEqual(PANEL_CONTEXT_ROUTE_POLICY);
  });
  it.each(Object.keys(vectors.surfaces))("projects the eligible pages of %s", name => {
    expect([...surfaceOf(name).eligible].sort()).toEqual([...vectors.surfaces[name]!.eligible].sort());
  });
  it.each(vectors.route_cases.map(entry => [`${entry.surface}: ${entry.name}`, entry] as const))("%s", (_name, entry) => {
    const admitted = admissiblePanelContext(surfaceOf(entry.surface), entry.context);
    // Admission returns the same value; a refused path never becomes a route-only hint.
    expect(admitted).toEqual(entry.allowed ? entry.context : null);
  });
  it.each(["moon", "andy", "taylor", "nobitax"])("names only pages %s really registers", slug => {
    const registration = configuredAppRegistration(slug, {})!;
    const menu = registration.surface!.panel_menu.map(item => item.id);
    expect(menu).toEqual(expect.arrayContaining(Object.keys(PANEL_CONTEXT_ROUTE_POLICY[registration.appId]!)));
  });
});

describe("BOT_API_PANEL_CONTEXT_APP_IDS", () => {
  const granted = (value: string | undefined) => [...panelContextAppIds({ BOT_API_PANEL_CONTEXT_APP_IDS: value })];
  it("is off by default and accepts canonical ids only", () => {
    expect(granted(undefined)).toEqual([]);
    expect(granted("")).toEqual([]);
    expect(granted(ANDY)).toEqual([ANDY]);
    expect(granted(`${ANDY},${TAYLOR}`)).toEqual([ANDY, TAYLOR]);
  });
  it.each(["*", "all", "andy", `${ANDY}, ${TAYLOR}`, `${ANDY},`, `,${ANDY}`, `${ANDY}\n`, `${ANDY},*`,
    "6CF4E8AB-B4A6-40B7-A9AC-0AFDA16E5A1F", `${ANDY};${TAYLOR}`])("grants nobody for %j", value => {
    expect(granted(value)).toEqual([]);
  });
  it("matches the exact app id", () => {
    const environment = { BOT_API_PANEL_CONTEXT_APP_IDS: ANDY };
    expect(isPanelContextGranted(ANDY, environment)).toBe(true);
    for (const other of [TAYLOR, "andy", "", null, undefined]) expect(isPanelContextGranted(other, environment)).toBe(false);
  });
});

describe("detachPanelContext", () => {
  it("removes only draft.panel_context and leaves its input alone", () => {
    const body = { room_ref: "!r", draft: { kind: "text", text: "x", panel_context: { surface: "panel" } } };
    const copy = structuredClone(body);
    expect(detachPanelContext(body)).toEqual({ body: { room_ref: "!r", draft: { kind: "text", text: "x" } }, context: { surface: "panel" } });
    expect(body).toEqual(copy);
  });
  it.each([null, "text", [], {}, { draft: null }, { draft: [] }, { panel_context: 1 }, { draft: { text: "x" } }])(
    "returns %j as it arrived", body => {
      const detached = detachPanelContext(body);
      expect(detached.body).toBe(body); expect(detached.context).toBeUndefined();
    });
});

describe("admitPanelContext", () => {
  const context: AtumPanelContext = { surface: "panel", route_id: "reports" };
  const resolve = vi.fn(async () => surfaceOf("andy") as PanelContextSurface | null);
  beforeEach(() => { resolve.mockReset(); resolve.mockImplementation(async () => surfaceOf("andy")); });
  const admit = (overrides: Partial<Parameters<typeof admitPanelContext>[0]> = {}) => admitPanelContext({
    context, slug: "andy", binding: { appId: ANDY, mode: "bot_api" }, resolve,
    request: { source_kind: "message", room_ref: "!room", admitted_room_ref: "!room", draft: { kind: "text" } },
    environment: { BOT_API_PANEL_CONTEXT_APP_IDS: ANDY }, timeoutMs: 20, ...overrides,
  });
  const request = (overrides: Record<string, unknown>) => ({ source_kind: "message", room_ref: "!room",
    admitted_room_ref: "!room", draft: { kind: "text" }, ...overrides });

  it("admits a granted text or photo context after one lookup of the bound slug and app", async () => {
    expect(await admit()).toEqual(context);
    expect(await admit({ request: request({ draft: { kind: "photo" } }) })).toEqual(context);
    expect(resolve.mock.calls).toEqual([["andy", ANDY], ["andy", ANDY]]);
  });
  it.each<[string, Partial<Parameters<typeof admitPanelContext>[0]>]>([
    ["absent", { context: undefined }],
    ["malformed", { context: { surface: "panel", route_id: "reports", app_id: ANDY } }],
    ["ungranted", { environment: {} }],
    ["granted to another app", { environment: { BOT_API_PANEL_CONTEXT_APP_IDS: TAYLOR } }],
    ["legacy transport", { binding: { appId: ANDY, mode: "legacy_turn" } }],
    ["start", { request: request({ draft: { kind: "start" } }) }],
    ["edited source", { request: request({ source_kind: "edited_message" }) }],
    ["another room", { request: request({ admitted_room_ref: "!elsewhere" }) }],
  ])("makes no lookup when the context is %s", async (_name, overrides) => {
    expect(await admit(overrides)).toBeNull();
    expect(resolve).not.toHaveBeenCalled();
  });
  it("drops the hint, never the message, when the lookup fails, hangs, or answers for another app", async () => {
    resolve.mockRejectedValueOnce(new Error("database down"));
    expect(await admit()).toBeNull();
    resolve.mockImplementationOnce(() => { throw new Error("synchronous"); });
    expect(await admit()).toBeNull();
    resolve.mockImplementationOnce(() => new Promise(() => {}));
    expect(await admit()).toBeNull();
    resolve.mockResolvedValueOnce(null);
    expect(await admit()).toBeNull();
    resolve.mockResolvedValueOnce(surfaceOf("taylor"));
    expect(await admit({ context: { surface: "panel", route_id: "market" } })).toBeNull();
  });
});

describe("resolvePanelContextSurface", () => {
  beforeEach(() => {
    resetAppRegistryShadow();
    vi.spyOn(console, "warn").mockImplementation(() => {}); vi.spyOn(console, "error").mockImplementation(() => {});
  });
  const resolveRiver = (f: ReturnType<typeof registryFixture>, slug = "river", appId: string = RIVER.appId) =>
    resolvePanelContextSurface(slug, appId, f.service, f.environment);

  it("reads one verified snapshot in enforce", async () => {
    const f = registryFixture(); f.approve();
    const surface = await resolveRiver(f);
    expect(surface).toMatchObject({ appId: RIVER.appId, appVersionId: RIVER.versionId, launchPath: "/atum/launch" });
    expect([...surface!.eligible]).toEqual(["library"]);
    expect(f.rpcNames()).toEqual(["app_registry_resolve"]);
  });
  it.each(["off", "shadow"])("binds the served declarations to the active version in %s", async mode => {
    const f = registryFixture({ mode, bundled: true }); f.approve();
    expect([...(await resolveRiver(f))!.eligible]).toEqual(["library"]);
    f.state.second.panel = { ...f.state.second.panel!, app_version_id: RIVER.approvalId };
    expect(await resolveRiver(f)).toBeNull();
    f.state.second.panel = null;
    expect(await resolveRiver(f)).toBeNull();
  });
  it("refuses another app id, an unknown slug, a changed registration and a failed read", async () => {
    const f = registryFixture({ mode: "off", bundled: true });
    expect(await resolveRiver(f, "river", ANDY)).toBeNull();
    expect(await resolveRiver(f, "andy")).toBeNull();
    f.state.version!.manifest_digest = "0".repeat(64);
    expect(await resolveRiver(f)).toBeNull();
    f.state.version!.manifest_digest = appRegistrationDigest(f.registration);
    expect(await resolveRiver(f)).not.toBeNull();
    f.state.rpcError = { message: "private" };
    expect(await resolveRiver(f)).toBeNull();
  });
});
