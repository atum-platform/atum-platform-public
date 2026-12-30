// @vitest-environment node
/**
 * Turn-key App Onboarding Slice P3: Staged Successor Entry tests
 * Covers §3.9 Guardrails G1–G9 and §5.3 Row 17 (dual-digest seam).
 */
import { beforeEach, describe, expect, it, vi } from "vitest";

const stagedState = vi.hoisted(() => ({
  entries: [] as unknown[],
}));

const activeState = vi.hoisted(() => ({
  overrideActiveEntries: null as unknown[] | null,
}));

vi.mock("server-only", () => ({}));
vi.mock("../app-registrations.staged.json", () => ({
  get default() {
    return stagedState.entries;
  },
}));
vi.mock("../app-registrations.json", async () => {
  const actual = await vi.importActual<{ default: unknown[] }>("../app-registrations.json");
  return {
    get default() {
      return activeState.overrideActiveEntries ?? actual.default;
    },
  };
});

import {
  AppRegistrationSchema,
  I1A_SPECIALIST_CONFIG_FIELDS,
  appRegistrationDigest,
  appRegistrations,
  configuredAppRegistration,
  configuredStagedAppRegistration,
  parseStagedAppRegistrations,
  resolveAppRegistration,
  stagedAppRegistrations,
  stagedSpecialistConfigDiffs,
  validateStagedAppRegistrations,
  type AppRegistration,
} from "../app-registration";
import { resolveAppCatalogEntry, resolveAppManifest } from "../app-manifest";
import { readMatrixAppHistory } from "../app-history";
import { resolveAppConnectAuthorizeUrl, resolveMoonConnectAuthorizeUrl } from "../app-match";
import {
  resolveAppConnectRolloutEnabled,
  resolveConnectableApp,
  resolveConnectableApps,
} from "../app-connections";
import { resolveApprovedChatChipsSurface } from "../bot-api/chips";
import { rosterPlaceholderApps } from "../roster-placeholders";
import { rosterPolicyKey } from "../roster-policy";
import { resolveLookPackRegistration } from "../look-packs/registration";

const V_OLD = "3e3e1a5d-49e3-4dda-9a6b-2bcfd1575818";
const V_NEW = "44444444-4444-4444-8444-444444444444";
const V_UNKNOWN = "99999999-9999-4999-8999-999999999999";
const OWNER_USER = "50000000-0000-4000-8000-000000000001";
const OWNER_PRINCIPAL = "60000000-0000-4000-8000-000000000001";
const PAIRWISE_SUBJECT = `ps_${"a".repeat(43)}`;
const INSTALLATION_ID = "70000000-0000-4000-8000-000000000001";

function buildStagedMoon(): AppRegistration {
  const base = structuredClone(configuredAppRegistration("moon", {})!);
  // G8: private agentSources must never appear in app-registrations.staged.json
  delete base.agentSources;
  base.presentation = {
    about: {
      developer_name: "Moon Staged Studio",
      website_url: "https://moon.atumplatform.com/",
      privacy_url: "https://moon.atumplatform.com/privacy",
    },
  };
  base.connection = { authorizeUrl: "https://moon.atumplatform.com/atum/lien-ket-v2" };
  base.surface!.panel_menu.push({
    id: "horoscope",
    label_vi: "Tử vi mới",
    label_en: "New Horoscope",
    icon: "sparkle",
    path: "/horoscope-v2",
  });
  base.surface!.chip_labels = {
    ...(base.surface!.chip_labels ?? {}),
    staged_chip: { vi: "Chip mới", en: "New Chip" },
  };
  base.history = {
    path: "/api/atum/history-v2",
    disclosureVersion: 3,
    sources: [
      { id: "web", label: { vi: "Moon web v2", en: "Moon web v2" } },
      { id: "mobile", label: { vi: "Moon mobile", en: "Moon mobile" } },
    ],
  };
  return base;
}

function makeDualPinService(initialPin: { versionId: string; digest: string }, opts?: {
  moonHistoryDisclosure?: number;
  launchRoutes?: string[];
}) {
  const moonActive = configuredAppRegistration("moon", {})!;
  const state = {
    versionId: initialPin.versionId,
    digest: initialPin.digest,
    disclosureVersion: opts?.moonHistoryDisclosure ?? 2,
    launchRoutes: opts?.launchRoutes ?? ["chat", "readings"],
  };

  const from = (table: string) => {
    const filters: Record<string, unknown> = {};
    const query = {
      select: () => query,
      eq: (col: string, val: unknown) => {
        filters[col] = val;
        return query;
      },
      maybeSingle: async () => {
        if (table === "apps") {
          const slug = String(filters.slug ?? "");
          const entry = configuredAppRegistration(slug, {});
          if (!entry) return { data: null, error: null };
          const activeVersionId = slug === "moon" ? state.versionId : `88888888-8888-4888-8888-${entry.appId.slice(-12)}`;
          return {
            data: {
              id: entry.appId,
              slug,
              status: "active",
              active_version_id: activeVersionId,
              room_context_profile: null,
              advisory_context_profile: null,
              verification_tier: "official",
            },
            error: null,
          };
        }
        if (table === "app_versions") {
          const id = String(filters.id ?? "");
          if (id === state.versionId) {
            return {
              data: {
                id,
                app_id: moonActive.appId,
                status: "approved",
                conformance_status: "passed",
                manifest_digest: state.digest,
                runtime_kind: "remote",
                runtime_base_url: "https://provider.moon.example",
                protocol_version: 0,
              },
              error: null,
            };
          }
          // Other apps resolve cleanly against their active bundled digests
          for (const entry of appRegistrations({})) {
            const syntheticId = `88888888-8888-4888-8888-${entry.appId.slice(-12)}`;
            if (id === syntheticId) {
              return {
                data: {
                  id,
                  app_id: entry.appId,
                  status: "approved",
                  conformance_status: "passed",
                  manifest_digest: appRegistrationDigest(entry),
                  runtime_kind: entry.specialist.id === "troly" ? "internal" : "remote",
                  runtime_base_url: "https://provider.other.example",
                  protocol_version: 0,
                },
                error: null,
              };
            }
          }
          return { data: null, error: null };
        }
        return { data: null, error: null };
      },
    };
    return query;
  };

  const rpc = async (name: string) => {
    if (name === "app_link_state") return { data: { state: "linked" }, error: null };
    if (name === "matrix_app_connection_state") {
      return {
        data: {
          state: "linked",
          available: true,
          readiness: "ready",
          pairwise_subject: PAIRWISE_SUBJECT,
          installation_id: INSTALLATION_ID,
          link_epoch: 3,
        },
        error: null,
      };
    }
    if (name === "app_launch_declaration") {
      return {
        data: {
          app_version_id: state.versionId,
          profile: "atum.app-launch/1",
          path: "/atum/launch",
          session_route_ids: state.launchRoutes,
          embed: false,
        },
        error: null,
      };
    }
    if (name === "app_network_declaration") {
      return { data: { app_version_id: state.versionId, network_origins: [] }, error: null };
    }
    if (name === "app_panel_declaration") return { data: null, error: null };
    if (name === "app_bot_status") {
      return {
        data: {
          profile: "atum.app-bot-status/1",
          consent: { state: "accepted", disclosure_version: state.disclosureVersion },
        },
        error: null,
      };
    }
    if (name === "resolve_app_runtime") {
      return {
        data: [
          {
            app_id: moonActive.appId,
            app_version_id: state.versionId,
            app_slug: "moon",
            runtime_kind: "remote",
            runtime_base_url: "https://provider.moon.example",
            protocol_version: 0,
          },
        ],
        error: null,
      };
    }
    return { data: null, error: null };
  };

  return {
    state,
    client: { schema: () => ({ from, rpc }) } as never,
  };
}

beforeEach(() => {
  stagedState.entries.length = 0;
  activeState.overrideActiveEntries = null;
});

describe("P3 §5.3 row 17: dual-digest seam (one Shell, pin old -> new -> old -> unknown)", () => {
  it("switches catalog, manifest, history, authorizeUrl, chips, and look-pack across old/new/old/unknown pins without restarting", async () => {
    const activeMoon = configuredAppRegistration("moon", {})!;
    const stagedMoon = buildStagedMoon();
    const oldDigest = appRegistrationDigest(activeMoon);
    const newDigest = appRegistrationDigest(stagedMoon);
    expect(newDigest).not.toBe(oldDigest);

    // Stage the successor entry alongside active in the single running Shell instance.
    stagedState.entries.push(stagedMoon);

    const db = makeDualPinService({ versionId: V_OLD, digest: oldDigest }, { moonHistoryDisclosure: 2 });
    const env: NodeJS.ProcessEnv = {
      NODE_ENV: "test",
      BOT_API_CHIPS_EMIT: "true",
      ATUM_APP_INVOKE_CREDENTIAL_MOON: "secret-provider-token",
    };

    // 1. PIN OLD (active)
    const oldResolved = await resolveAppRegistration("moon", db.client, env);
    expect(oldResolved.status).toBe("ready");
    if (oldResolved.status !== "ready") throw new Error("unreachable");
    expect(oldResolved.appVersionId).toBe(V_OLD);
    expect(appRegistrationDigest(oldResolved.registration)).toBe(oldDigest);

    const oldCatalog = await resolveAppCatalogEntry({
      app: "moon",
      userId: OWNER_USER,
      service: db.client,
      environment: env,
      publicOrigin: "https://atum.example",
    });
    expect(oldCatalog.status).toBe("ready");
    if (oldCatalog.status !== "ready") throw new Error("unreachable");
    expect(oldCatalog.registered.registration.presentation?.about).toBeUndefined();

    const oldManifest = await resolveAppManifest({
      app: "moon",
      userId: OWNER_USER,
      service: db.client,
      environment: env,
      publicOrigin: "https://atum.example",
    });
    expect(oldManifest.status).toBe("ready");
    if (oldManifest.status !== "ready") throw new Error("unreachable");
    expect(oldManifest.manifest.app.app_version_id).toBe(V_OLD);
    expect(oldManifest.manifest.routes.map(r => r.id)).not.toContain("horoscope");

    const oldAuth = await resolveMoonConnectAuthorizeUrl(db.client, env);
    expect(oldAuth).toEqual({ status: "ready", authorizeUrl: "https://moon.atumplatform.com/atum/lien-ket" });

    const oldChips = await resolveApprovedChatChipsSurface(activeMoon.appId, db.client, env);
    expect(oldChips.status).toBe("approved");
    if (oldChips.status !== "approved") throw new Error("unreachable");
    expect(oldChips.routeLabelsById.has("horoscope")).toBe(false);
    expect(oldChips.chipLabelsById?.has("staged_chip")).toBe(false);

    const oldFetch = vi.fn(async (url: URL | string) => {
      expect(String(url)).toBe("https://provider.moon.example/api/atum/history");
      return new Response(JSON.stringify({
        profile: "atum.app-history-provider/1",
        app_version_id: V_OLD,
        entries: [{ id: "e1", revision: 1, source_id: "web", occurred_at: "2026-12-13T00:00:00Z", role: "owner", text: "old" }],
        next_cursor: null,
        has_more: false,
      }), { headers: { "content-type": "application/json" } });
    });
    const oldHistory = await readMatrixAppHistory({
      owner: { principal: OWNER_PRINCIPAL } as never,
      slug: "moon",
      appId: activeMoon.appId,
      appVersionId: V_OLD,
      input: { app_version_id: V_OLD, cursor: null, limit: 10 },
      service: db.client,
      environment: env as NodeJS.ProcessEnv,
      fetchProvider: oldFetch as never,
    });
    expect(oldHistory.entries[0]?.source).toEqual({ id: "web", label: { vi: "Moon web", en: "Moon web" } });

    const oldLookReg = await resolveLookPackRegistration({
      slug: "moon",
      apply: true,
      client: db.client,
      environment: env,
    });
    expect(appRegistrationDigest(oldLookReg)).toBe(oldDigest);

    // 2. PIN NEW (staged) — SQL-only pin move, zero Shell redeploy!
    db.state.versionId = V_NEW;
    db.state.digest = newDigest;
    db.state.disclosureVersion = 3;
    db.state.launchRoutes = ["chat", "readings", "horoscope"];

    const newResolved = await resolveAppRegistration("moon", db.client, env);
    expect(newResolved.status).toBe("ready");
    if (newResolved.status !== "ready") throw new Error("unreachable");
    expect(newResolved.appVersionId).toBe(V_NEW);
    expect(appRegistrationDigest(newResolved.registration)).toBe(newDigest);
    expect(newResolved.registration.agentSources).toBeUndefined();

    const newCatalog = await resolveAppCatalogEntry({
      app: "moon",
      userId: OWNER_USER,
      service: db.client,
      environment: env,
      publicOrigin: "https://atum.example",
    });
    expect(newCatalog.status).toBe("ready");
    if (newCatalog.status !== "ready") throw new Error("unreachable");
    expect(newCatalog.registered.registration.presentation?.about?.developer_name).toBe("Moon Staged Studio");

    const newManifest = await resolveAppManifest({
      app: "moon",
      userId: OWNER_USER,
      service: db.client,
      environment: env,
      publicOrigin: "https://atum.example",
    });
    expect(newManifest.status).toBe("ready");
    if (newManifest.status !== "ready") throw new Error("unreachable");
    expect(newManifest.manifest.app.app_version_id).toBe(V_NEW);
    expect(newManifest.manifest.routes.map(r => r.id)).toContain("horoscope");

    const newAuth = await resolveAppConnectAuthorizeUrl("moon", db.client, env);
    expect(newAuth).toEqual({ status: "ready", authorizeUrl: "https://moon.atumplatform.com/atum/lien-ket-v2" });

    const newChips = await resolveApprovedChatChipsSurface(activeMoon.appId, db.client, env);
    expect(newChips.status).toBe("approved");
    if (newChips.status !== "approved") throw new Error("unreachable");
    expect(newChips.routeLabelsById.get("horoscope")).toEqual({ vi: "Tử vi mới", en: "New Horoscope" });
    expect(newChips.chipLabelsById?.get("staged_chip")).toEqual({ vi: "Chip mới", en: "New Chip" });

    const newFetch = vi.fn(async (url: URL | string) => {
      expect(String(url)).toBe("https://provider.moon.example/api/atum/history-v2");
      return new Response(JSON.stringify({
        profile: "atum.app-history-provider/1",
        app_version_id: V_NEW,
        entries: [{ id: "e2", revision: 1, source_id: "mobile", occurred_at: "2026-12-13T00:00:00Z", role: "owner", text: "new" }],
        next_cursor: null,
        has_more: false,
      }), { headers: { "content-type": "application/json" } });
    });
    const newHistory = await readMatrixAppHistory({
      owner: { principal: OWNER_PRINCIPAL } as never,
      slug: "moon",
      appId: activeMoon.appId,
      appVersionId: V_NEW,
      input: { app_version_id: V_NEW, cursor: null, limit: 10 },
      service: db.client,
      environment: env as NodeJS.ProcessEnv,
      fetchProvider: newFetch as never,
    });
    expect(newHistory.entries[0]?.source).toEqual({ id: "mobile", label: { vi: "Moon mobile", en: "Moon mobile" } });

    const newLookReg = await resolveLookPackRegistration({
      slug: "moon",
      apply: true,
      client: db.client,
      environment: env,
    });
    expect(appRegistrationDigest(newLookReg)).toBe(newDigest);

    // 3. PIN OLD AGAIN (SQL-only rollback) — reverts byte-for-byte
    db.state.versionId = V_OLD;
    db.state.digest = oldDigest;
    db.state.disclosureVersion = 2;
    db.state.launchRoutes = ["chat", "readings"];

    const rolledBackManifest = await resolveAppManifest({
      app: "moon",
      userId: OWNER_USER,
      service: db.client,
      environment: env,
      publicOrigin: "https://atum.example",
    });
    expect(rolledBackManifest.status).toBe("ready");
    if (rolledBackManifest.status !== "ready") throw new Error("unreachable");
    expect(rolledBackManifest.manifest).toEqual(oldManifest.manifest);
    expect(await resolveMoonConnectAuthorizeUrl(db.client, env)).toEqual(oldAuth);

    // 4. PIN UNKNOWN DIGEST — fails closed across every surface
    db.state.versionId = V_UNKNOWN;
    db.state.digest = "f".repeat(64);

    expect(await resolveAppRegistration("moon", db.client, env)).toEqual({ status: "feature_unavailable" });
    expect(await resolveAppManifest({
      app: "moon",
      userId: OWNER_USER,
      service: db.client,
      environment: env,
      publicOrigin: "https://atum.example",
    })).toEqual({ status: "feature_unavailable" });
    expect(await resolveMoonConnectAuthorizeUrl(db.client, env)).toEqual({ status: "feature_unavailable" });
    expect(await resolveApprovedChatChipsSurface(activeMoon.appId, db.client, env)).toEqual({ status: "forbidden" });
    expect(await resolveConnectableApp("moon", db.client, env)).toEqual({ status: "not_found" });
    await expect(resolveLookPackRegistration({
      slug: "moon",
      apply: true,
      client: db.client,
      environment: env,
    })).rejects.toThrow(/not ready \(feature_unavailable\)/);
  });
});

describe("Guardrail G2, G3, G8, G9: staged registration structural and I1A-config invariants", () => {
  it("G2: refuses unknown slug and mismatched appId in staged registrations (unit and runtime fail-closed)", async () => {
    const activeEntries = appRegistrations({});
    const unknownSlug = buildStagedMoon();
    unknownSlug.specialist.id = "ghost";
    expect(validateStagedAppRegistrations(activeEntries, [unknownSlug]).issues.map(i => i.code))
      .toEqual(["staged_unknown_slug"]);

    const wrongAppId = buildStagedMoon();
    wrongAppId.appId = "66666666-6666-4666-8666-666666666666";
    expect(validateStagedAppRegistrations(activeEntries, [wrongAppId]).issues.map(i => i.code))
      .toEqual(["staged_app_id_mismatch"]);

    // Runtime fail-closed when staged bundle is corrupted with a G2 violation
    stagedState.entries.push(wrongAppId);
    const db = makeDualPinService({
      versionId: V_OLD,
      digest: appRegistrationDigest(configuredAppRegistration("moon", {})!),
    });
    expect(await resolveAppRegistration("moon", db.client, {})).toEqual({ status: "temporarily_unavailable" });
  });

  it("G3: refuses duplicate staged entries and staged digest equal to active digest", () => {
    const activeEntries = appRegistrations({});
    const stagedMoon = buildStagedMoon();
    expect(validateStagedAppRegistrations(activeEntries, [stagedMoon, stagedMoon]).issues.map(i => i.code))
      .toEqual(["duplicate_staged_entry"]);

    const unchanged = structuredClone(configuredAppRegistration("moon", {})!);
    delete unchanged.agentSources;
    expect(validateStagedAppRegistrations(activeEntries, [unchanged]).issues.map(i => i.code))
      .toEqual(["staged_digest_equals_active"]);
  });

  it("G8: strictly refuses private agentSources in staged entries (populated or empty)", () => {
    const activeEntries = appRegistrations({});
    const activeMoon = configuredAppRegistration("moon", {})!;

    const withPopulated = buildStagedMoon();
    withPopulated.agentSources = structuredClone(activeMoon.agentSources);
    expect(validateStagedAppRegistrations(activeEntries, [withPopulated]).issues.map(i => i.code))
      .toEqual(["staged_agent_sources_forbidden"]);

    const withEmpty = buildStagedMoon();
    withEmpty.agentSources = [];
    expect(validateStagedAppRegistrations(activeEntries, [withEmpty]).issues.map(i => i.code))
      .toEqual(["staged_agent_sources_forbidden"]);
  });

  it("G9: I1A_SPECIALIST_CONFIG_FIELDS exhaustively matches AppRegistrationSchema.shape.specialist", () => {
    const schemaKeys = Object.keys(AppRegistrationSchema.shape.specialist.shape).sort();
    expect([...I1A_SPECIALIST_CONFIG_FIELDS].sort()).toEqual(schemaKeys);
  });

  it.each([
    ["name", (s: AppRegistration) => { s.specialist.name = "Moon Renamed"; }],
    ["subtitle", (s: AppRegistration) => { s.specialist.subtitle = { vi: "Khác", en: "Different" }; }],
    ["status", (s: AppRegistration) => { s.specialist.status = "coming_soon"; }],
    ["accent", (s: AppRegistration) => { s.specialist.accent = "#000000"; }],
    ["verified", (s: AppRegistration) => { s.specialist.verified = !s.specialist.verified; }],
    ["rosterOrder", (s: AppRegistration) => { s.specialist.rosterOrder += 1; }],
    ["avatar", (s: AppRegistration) => { s.specialist.avatar = "M"; }],
    ["avatarSrc", (s: AppRegistration) => { s.specialist.avatarSrc = "/specialists/other.png"; }],
    ["intake", (s: AppRegistration) => { delete s.specialist.intake; }],
    ["protocolCapabilities", (s: AppRegistration) => { s.specialist.protocolCapabilities = ["response.streaming"]; }],
    ["sharedMemoryCategories", (s: AppRegistration) => { s.specialist.sharedMemoryCategories = ["life_event"]; }],
    ["bio", (s: AppRegistration) => {
      s.specialist.bio = {
        description: { vi: "Mô tả", en: "Desc" },
        capabilities: [
          { vi: "1", en: "1" },
          { vi: "2", en: "2" },
          { vi: "3", en: "3" },
        ],
      };
    }],
  ] as const)("G9: refuses deliberate diff in I1A-pinned specialists/config.ts field specialist.%s", (fieldName, mutate) => {
    const activeEntries = appRegistrations({});
    const activeMoon = configuredAppRegistration("moon", {})!;
    const stagedMoon = buildStagedMoon();
    mutate(stagedMoon);

    expect(stagedSpecialistConfigDiffs(activeMoon, stagedMoon)).toContain(`specialist.${fieldName}`);
    const result = validateStagedAppRegistrations(activeEntries, [stagedMoon]);
    expect(result.issues.map(i => i.code)).toEqual(["staged_specialist_config_mismatch"]);
    expect(result.issues[0]?.message).toContain(`specialist.${fieldName}`);
  });
  it("G9: uses exact deep equality (catches NFC vs NFD differences and nested explicit undefined without throwing)", () => {
    const activeMoon = structuredClone(configuredAppRegistration("moon", {})!);
    const stagedMoon = buildStagedMoon();
    // NFC U+00E9 ("é") vs NFD "e" + U+0301 ("e\u0301"): canonicalJson normalizes both to NFC,
    // whereas exact deep equality must distinguish them.
    activeMoon.specialist.name = "M\u00e9on";
    stagedMoon.specialist.name = "Me\u0301on";
    expect(stagedSpecialistConfigDiffs(activeMoon, stagedMoon)).toContain("specialist.name");

    // Nested explicit undefined vs omitted key must be distinguished without throwing.
    const activeNested = structuredClone(configuredAppRegistration("moon", {})!);
    const stagedNested = buildStagedMoon();
    (stagedNested.specialist.subtitle as unknown as Record<string, unknown>).extra = undefined;
    expect(stagedSpecialistConfigDiffs(activeNested, stagedNested)).toContain("specialist.subtitle");
  });
});

describe("Guardrail G5: ATUM_APP_REGISTRATIONS_JSON completely ignores app-registrations.staged.json", () => {
  it("returns zero staged entries and refuses staged pin under ATUM_APP_REGISTRATIONS_JSON (including empty/whitespace)", async () => {
    const activeMoon = configuredAppRegistration("moon", {})!;
    const stagedMoon = buildStagedMoon();
    const stagedDigest = appRegistrationDigest(stagedMoon);
    stagedState.entries.push(stagedMoon);

    // Without override, staged entry is loaded lazily and resolves when pinned.
    expect(await stagedAppRegistrations({})).toHaveLength(1);
    expect(await configuredStagedAppRegistration("moon", {})).not.toBeNull();

    // With ATUM_APP_REGISTRATIONS_JSON set (valid, empty, or whitespace), staged file is never loaded.
    const envWithOverride = { ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([activeMoon]) };
    expect(await stagedAppRegistrations(envWithOverride)).toEqual([]);
    expect(await configuredStagedAppRegistration("moon", envWithOverride)).toBeNull();
    expect(await stagedAppRegistrations({ ATUM_APP_REGISTRATIONS_JSON: "" })).toEqual([]);
    expect(await stagedAppRegistrations({ ATUM_APP_REGISTRATIONS_JSON: "   " })).toEqual([]);

    const db = makeDualPinService({ versionId: V_NEW, digest: stagedDigest });
    // Without override: resolves staged!
    expect((await resolveAppRegistration("moon", db.client, {})).status).toBe("ready");
    // With override: ignores staged completely -> feature_unavailable!
    expect(await resolveAppRegistration("moon", db.client, envWithOverride)).toEqual({ status: "feature_unavailable" });
  });
});

describe("Guardrail G6: intake-only staging derivation never applies to staged entries", () => {
  const sampleIntake = "atum.intake-direct/1" as const;

  it("preserves intake-only rule for active entry while refusing intake-stripped derivation of staged entry", async () => {
    const realAll = structuredClone(appRegistrations({}));
    const moonIndex = realAll.findIndex(e => e.specialist.id === "moon");
    const activeWithIntake = structuredClone(realAll[moonIndex]!);
    activeWithIntake.intake_profile = sampleIntake;
    realAll[moonIndex] = activeWithIntake;
    activeState.overrideActiveEntries = realAll;

    const { intake_profile: _omitActiveIntake, ...activeLegacy } = activeWithIntake;
    const activeDigest = appRegistrationDigest(activeWithIntake);
    const activeLegacyDigest = appRegistrationDigest(activeLegacy);

    // Staged entry also carries intake_profile plus a surface change.
    const stagedWithIntake = buildStagedMoon();
    stagedWithIntake.intake_profile = sampleIntake;
    const { intake_profile: _omitStagedIntake, ...stagedMinusIntake } = stagedWithIntake;
    const stagedDigest = appRegistrationDigest(stagedWithIntake);
    const stagedMinusIntakeDigest = appRegistrationDigest(stagedMinusIntake);

    expect(new Set([activeDigest, activeLegacyDigest, stagedDigest, stagedMinusIntakeDigest]).size).toBe(4);
    stagedState.entries.push(stagedWithIntake);

    const db = makeDualPinService({ versionId: V_OLD, digest: activeDigest });

    // 1. Active exact digest -> resolves active (with intake_profile)
    const rActive = await resolveAppRegistration("moon", db.client, {});
    expect(rActive.status).toBe("ready");
    if (rActive.status === "ready") expect(rActive.registration.intake_profile).toEqual(sampleIntake);

    // 2. Active minus intake_profile -> resolves legacy (existing single meaning preserved!)
    db.state.digest = activeLegacyDigest;
    const rLegacy = await resolveAppRegistration("moon", db.client, {});
    expect(rLegacy.status).toBe("ready");
    if (rLegacy.status === "ready") expect(rLegacy.registration.intake_profile).toBeUndefined();

    // 3. Staged exact digest -> resolves explicit staged entry
    db.state.versionId = V_NEW;
    db.state.digest = stagedDigest;
    const rStaged = await resolveAppRegistration("moon", db.client, {});
    expect(rStaged.status).toBe("ready");
    if (rStaged.status === "ready") expect(appRegistrationDigest(rStaged.registration)).toBe(stagedDigest);

    // 4. Staged minus intake_profile -> REFUSED! Never derived from staged entry (G6).
    db.state.digest = stagedMinusIntakeDigest;
    expect(await resolveAppRegistration("moon", db.client, {})).toEqual({ status: "feature_unavailable" });
  });

  it("prefers exact staged match over active intake-derived fallback when digests overlap (P2 G6)", async () => {
    const realAll = structuredClone(appRegistrations({}));
    const moonIndex = realAll.findIndex(e => e.specialist.id === "moon");
    const activeWithIntake = structuredClone(realAll[moonIndex]!);
    activeWithIntake.intake_profile = sampleIntake;
    realAll[moonIndex] = activeWithIntake;
    activeState.overrideActiveEntries = realAll;

    // Staged successor explicitly removes intake_profile (and per G8 has no agentSources),
    // so its digest equals active-minus-intake. Exact staged match must win without leaking
    // active-only private agentSources.
    const stagedRemovingIntake = structuredClone(activeWithIntake);
    delete stagedRemovingIntake.intake_profile;
    delete stagedRemovingIntake.agentSources;
    const overlapDigest = appRegistrationDigest(stagedRemovingIntake);
    stagedState.entries.push(stagedRemovingIntake);

    const db = makeDualPinService({ versionId: V_NEW, digest: overlapDigest });
    const resolved = await resolveAppRegistration("moon", db.client, {});
    expect(resolved.status).toBe("ready");
    if (resolved.status === "ready") {
      expect(resolved.registration.intake_profile).toBeUndefined();
      expect(resolved.registration.agentSources).toBeUndefined();
    }
  });
});

describe("Guardrail G7: connections, roster placeholders, and scripts/look-pack.mjs resolve selected entry", () => {
  it("resolves connectable apps and rollout from DB-pin-selected entry when staged removes connection", async () => {
    const activeMoon = configuredAppRegistration("moon", {})!;
    const stagedNoConn = buildStagedMoon();
    stagedNoConn.connection = null;
    stagedNoConn.history = null;
    const oldDigest = appRegistrationDigest(activeMoon);
    const newDigest = appRegistrationDigest(stagedNoConn);
    stagedState.entries.push(stagedNoConn);

    const db = makeDualPinService({ versionId: V_OLD, digest: oldDigest });

    // Pin old (has connection)
    const oldList = await resolveConnectableApps(db.client, {});
    expect(oldList.status).toBe("ready");
    if (oldList.status === "ready") expect(oldList.apps.map(a => a.slug)).toContain("moon");
    expect((await resolveConnectableApp("moon", db.client, {})).status).toBe("ready");
    expect(await resolveAppConnectRolloutEnabled("moon", OWNER_USER, db.client, {})).toEqual({ status: "ready", enabled: true });

    // Pin new (connection: null)
    db.state.versionId = V_NEW;
    db.state.digest = newDigest;
    const newList = await resolveConnectableApps(db.client, {});
    expect(newList.status).toBe("ready");
    if (newList.status === "ready") expect(newList.apps.map(a => a.slug)).not.toContain("moon");
    expect(await resolveConnectableApp("moon", db.client, {})).toEqual({ status: "not_found" });
    expect(await resolveAppConnectRolloutEnabled("moon", OWNER_USER, db.client, {})).toEqual({ status: "ready", enabled: false });
  });

  it("rosterPlaceholderApps prefers DB-pin-selected registration when provided and never leaks unpinned staged copy", () => {
    const skinexa = structuredClone(configuredAppRegistration("skinexa", {})!);
    const stagedSkinexa = structuredClone(skinexa);
    stagedSkinexa.presentation = {
      ...skinexa.presentation,
      name: { vi: "Skinexa Staged", en: "Skinexa Staged" },
    };
    stagedState.entries.push(stagedSkinexa);

    const entry = {
      entry_kind: "app" as const,
      entry_id: skinexa.appId,
      roster_default: true,
      roster_order: 5,
      roster_state: "coming_soon" as const,
    };
    const policy = { audience: "public" as const, entries: new Map([[rosterPolicyKey("app", entry.entry_id), entry]]) };

    // Without resolvedRegistrations (no active DB pin): stays on active copy, never leaks unpinned staged copy
    const unpinned = rosterPlaceholderApps(policy, "https://atum.example");
    expect(unpinned.find(a => a.app === "skinexa")?.name).toEqual({ vi: "Skinexa", en: "Skinexa" });

    // With resolvedRegistrations (DB pin selected staged): uses selected entry
    const pinnedStaged = rosterPlaceholderApps(
      policy,
      "https://atum.example",
      undefined,
      {},
      new Map([["skinexa", stagedSkinexa]]),
    );
    expect(pinnedStaged.find(a => a.app === "skinexa")?.name).toEqual({ vi: "Skinexa Staged", en: "Skinexa Staged" });
  });

  it("scripts/look-pack.mjs resolves active or staged entries cleanly in dry-run and --apply modes", async () => {
    const activeMoon = configuredAppRegistration("moon", {})!;
    const stagedMoon = buildStagedMoon();
    const oldDigest = appRegistrationDigest(activeMoon);
    const newDigest = appRegistrationDigest(stagedMoon);
    stagedState.entries.push(stagedMoon);

    // Dry-run: default active, --staged, --manifest-digest active/staged, and unknown digest refusal
    expect(appRegistrationDigest(await resolveLookPackRegistration({ slug: "moon", environment: {} }))).toBe(oldDigest);
    expect(appRegistrationDigest(await resolveLookPackRegistration({ slug: "moon", staged: true, environment: {} }))).toBe(newDigest);
    expect(appRegistrationDigest(await resolveLookPackRegistration({ slug: "moon", manifestDigest: oldDigest, environment: {} }))).toBe(oldDigest);
    expect(appRegistrationDigest(await resolveLookPackRegistration({ slug: "moon", manifestDigest: newDigest, environment: {} }))).toBe(newDigest);
    await expect(resolveLookPackRegistration({ slug: "moon", manifestDigest: "a".repeat(64), environment: {} }))
      .rejects.toThrow(/no bundled active or staged registration/);
    await expect(resolveLookPackRegistration({ slug: "moon", staged: true, manifestDigest: newDigest, environment: {} }))
      .rejects.toThrow(/cannot pass both/);

    // --apply: strictly follows DB pin and enforces optional --staged / --manifest-digest assertions
    const db = makeDualPinService({ versionId: V_OLD, digest: oldDigest });
    expect(appRegistrationDigest(await resolveLookPackRegistration({
      slug: "moon",
      apply: true,
      client: db.client,
      environment: {},
    }))).toBe(oldDigest);
    await expect(resolveLookPackRegistration({
      slug: "moon",
      apply: true,
      staged: true,
      client: db.client,
      environment: {},
    })).rejects.toThrow(/expected staged/);

    db.state.versionId = V_NEW;
    db.state.digest = newDigest;
    expect(appRegistrationDigest(await resolveLookPackRegistration({
      slug: "moon",
      apply: true,
      staged: true,
      client: db.client,
      environment: {},
    }))).toBe(newDigest);
    expect(appRegistrationDigest(await resolveLookPackRegistration({
      slug: "moon",
      apply: true,
      manifestDigest: newDigest,
      client: db.client,
      environment: {},
    }))).toBe(newDigest);
    await expect(resolveLookPackRegistration({
      slug: "moon",
      apply: true,
      manifestDigest: oldDigest,
      client: db.client,
      environment: {},
    })).rejects.toThrow(/expected/);
  });

  it("parseStagedAppRegistrations throws a clear error listing failing codes", () => {
    const activeEntries = appRegistrations({});
    const bad = buildStagedMoon();
    bad.specialist.name = "Changed";
    expect(() => parseStagedAppRegistrations(activeEntries, [bad])).toThrow(/staged_specialist_config_mismatch/);
  });
});
