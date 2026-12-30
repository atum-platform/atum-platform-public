// @vitest-environment node
import { createHash } from "node:crypto";
import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { appRegistrationDigest, appRegistrations } from "../app-registration";
import { matrixAppWorkspace } from "../matrix-app-workspace";
import { resetCatalogOmissionLog } from "../app-catalog-omission";
import { resetAppManifestIconCache } from "../app-manifest";
import { ROSTER_PLACEHOLDER_APPS } from "../roster-placeholders";

/**
 * Before-and-after contract for the Matrix catalog (`GET /api/matrix/v1/apps`) with
 * `ATUM_APP_REGISTRY_MODE` unset (plug-and-play B4, plan 2.5). All six bundled entries
 * resolve through the bundled rule against database rows that pin their digests, with
 * bots, a placeholder and the look negotiation. The digest below was produced by the
 * pre-B4 workspace (enumerating `appRegistrations()` and reading the bot catalog per app)
 * and is asserted unchanged after B4 (one listing, one bot-catalog read).
 */

const principal = "13900000-0000-4000-8000-000000000001";
const owner = { principal, issuer: "https://mas.example/", subject: "owner" } as never;
const versionOf = (appId: string) => `99999999${appId.slice(8)}`;
const sha256 = (text: string) => createHash("sha256").update(text, "utf8").digest("hex");

function contractFixture(mode?: "off") {
  const entries = appRegistrations({});
  const rpcCalls: string[] = [];
  const bots = entries.filter(entry => entry.specialist.id === "moon" || entry.specialist.id === "ben").map(entry => ({
    slug: entry.specialist.id, v: 1, user_id: `@app-${entry.specialist.id}:atumplatform.com`, handle: `${entry.specialist.id}_bot`,
    display_name: entry.specialist.name, avatar: { url: `https://api.atumplatform.com/specialists/${entry.specialist.id}-bot.png`, sha256: "a".repeat(64) },
    device_generation: 1, device: null, state: "paused", groups: true, consent: "required", disclosure_version: 1,
    open_route_id: "chat", open_shared_memory: true, purchase_route_id: "chat", transport_mode: "bot_api",
  }));
  const placeholder = ROSTER_PLACEHOLDER_APPS[0];
  const service = { schema: () => ({
    rpc: async (name: string, args: Record<string, unknown> = {}) => {
      rpcCalls.push(name);
      if (name === "check_rate_limit") return { data: { allowed: true, remaining: 20, retry_after_seconds: 60 }, error: null };
      if (name === "roster_policy_effective") return { data: { audience: "public", entries: [
        { entry_kind: "app", entry_id: placeholder.app_id, roster_state: "coming_soon", roster_default: false, roster_order: 70 },
      ] }, error: null };
      if (name === "matrix_app_connection_states_batch") {
        const ids = Array.isArray(args.target_app_ids) ? args.target_app_ids : [];
        return {
          data: Object.fromEntries(ids.map(id => [String(id), {
            state: "never_linked", readiness: "not_linked", connection_required: true, available: true,
          }])),
          error: null,
        };
      }
      if (name === "matrix_app_connection_state") return { data: { state: "never_linked", readiness: "not_linked",
        connection_required: true, available: true }, error: null };
      if (name === "app_bot_catalog") return { data: bots, error: null };
      if (name === "look_pack_for_apps") return { data: [], error: null };
      return { data: null, error: { message: `unexpected ${name}` } };
    },
    from: (table: string) => {
      const filters: Record<string, unknown> = {};
      const query = {
        select: () => query,
        eq: (column: string, value: unknown) => { filters[column] = value; return query; },
        maybeSingle: async () => {
          if (table === "apps") {
            const entry = entries.find(candidate => candidate.specialist.id === filters.slug);
            return { data: entry ? { id: entry.appId, slug: entry.specialist.id, status: "active",
              active_version_id: versionOf(entry.appId), room_context_profile: "atum.turn-room/2",
              advisory_context_profile: null, verification_tier: "verified" } : null, error: null };
          }
          const entry = entries.find(candidate => versionOf(candidate.appId) === filters.id);
          return { data: entry ? { id: versionOf(entry.appId), app_id: entry.appId, status: "approved",
            conformance_status: "passed", runtime_kind: "remote", manifest_digest: appRegistrationDigest(entry) } : null, error: null };
        },
      };
      return query;
    },
  }) };
  const environment = { NODE_ENV: "test", ATUM_MATRIX_APP_WORKSPACE_ENABLED: "true", ATUM_APP_BOTS_ENABLED: "true",
    ...(mode ? { ATUM_APP_REGISTRY_MODE: mode } : {}),
    ATUM_APP_LAUNCH_ISSUER_ORIGIN: "https://atum.example" } as NodeJS.ProcessEnv;
  const catalog = matrixAppWorkspace(() => service as never, () => environment);
  const read = (headers: Record<string, string> = {}) =>
    catalog(owner, "apps", undefined, new Request("https://atum.example/api/matrix/v1/apps", { headers }), "desktop");
  return { read, rpcCalls };
}

beforeEach(() => {
  resetCatalogOmissionLog();
  resetAppManifestIconCache();
  vi.spyOn(console, "warn").mockImplementation(() => {});
});

describe("Matrix catalog (mode off): unchanged bytes", () => {
  it.each([undefined, "off"] as const)("serves the same catalog, byte for byte (%s)", async mode => {
    const f = contractFixture(mode);
    const body = JSON.stringify(await f.read());
    expect(sha256(body)).toBe(EXPECTED_CATALOG_SHA256);
    const looks = JSON.stringify(await f.read({ "x-atum-look-pack": "1" }));
    expect(sha256(looks)).toBe(EXPECTED_CATALOG_WITH_LOOKS_SHA256);
    expect(f.rpcCalls.some(name => name.startsWith("app_registry_"))).toBe(false);
    // The catalog is not empty and carries the placeholder and both bots the rows describe.
    const parsed = JSON.parse(body) as { apps: { app: string; bot: unknown }[] };
    expect(parsed.apps.length).toBeGreaterThan(2);
    expect(parsed.apps.some(app => app.app === "vneid")).toBe(true);
    expect(parsed.apps.some(app => app.app === "taylor")).toBe(true);
    expect(parsed.apps.some(app => app.app === "nobitax")).toBe(true);
    expect(parsed.apps.filter(app => app.bot !== null).map(app => app.app).sort()).toEqual(["ben", "moon"]);
  });

  it("reads the owner's bot catalog and batched connection states once per listing, not once per app", async () => {
    const f = contractFixture();
    await f.read();
    expect(f.rpcCalls.filter(name => name === "app_bot_catalog")).toHaveLength(1);
    expect(f.rpcCalls.filter(name => name === "roster_policy_effective")).toHaveLength(1);
    expect(f.rpcCalls.filter(name => name === "matrix_app_connection_states_batch")).toHaveLength(1);
    expect(f.rpcCalls.filter(name => name === "matrix_app_connection_state")).toHaveLength(0);
  });
});

// Updated when taylor was promoted and nobitax was added to app-registrations.json;
// asserts mode undefined === mode "off" byte-for-byte with zero app_registry_* calls.
const EXPECTED_CATALOG_SHA256 = "aeacb9f6404c986295a345193f18ade2585e1849e7b5a5341ec018bc4b42d5be";
const EXPECTED_CATALOG_WITH_LOOKS_SHA256 = "c26900eaf3ade73e4390f7c93607acb8ee0adae000dd4a0464a1ae8b67df2a5c";
