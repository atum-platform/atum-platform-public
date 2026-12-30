import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";

import type { AppRegistration } from "@/lib/app-registration";

// Fixed deterministic IDs for reproducible wire capture bytes across runs.
export const APP_MANAGED_ID = "19000000-0000-4000-8000-000000000001";
export const APP_MANAGED_VERSION_ID = "19000000-0000-4000-8000-000000000011";
export const APP_PLAIN_ID = "19000000-0000-4000-8000-000000000002";
export const APP_PLAIN_VERSION_ID = "19000000-0000-4000-8000-000000000012";
export const APP_SESSION_FREE_ID = "19000000-0000-4000-8000-000000000003";
export const APP_SESSION_FREE_VERSION_ID = "19000000-0000-4000-8000-000000000013";
export const APP_BOT_V1_ID = "19000000-0000-4000-8000-000000000004";
export const APP_BOT_V1_VERSION_ID = "19000000-0000-4000-8000-000000000014";
export const APP_BOT_V1_HIDDEN_ID = "19000000-0000-4000-8000-000000000005";
export const APP_BOT_V1_HIDDEN_VERSION_ID = "19000000-0000-4000-8000-000000000015";
export const APP_BOT_V2_ID = "19000000-0000-4000-8000-000000000006";
export const APP_BOT_V2_VERSION_ID = "19000000-0000-4000-8000-000000000016";

export type VolatileFieldSpec = {
  readonly path: string;
  readonly pattern: RegExp;
  readonly placeholder: string;
};

/**
 * Explicit single list of volatile fields normalized in verify mode for Slice 2
 * catalog and manifest wire fixtures.
 *
 * Currently empty: every field emitted by `GET /api/matrix/v1/apps` and
 * `GET /api/matrix/v1/apps/{slug}/manifest` for the deterministic seam apps
 * carries zero timestamps, random UUIDs, or host-dependent values, so every
 * fixture is compared byte-for-byte via `Buffer.compare(live, committed) === 0`.
 */
export const SLICE2_VOLATILE_FIELDS: readonly VolatileFieldSpec[] = [];

export const CATALOG_WIRE_FIXTURE_FILES = [
  "fixtures/wire/desktop-catalog-about.json",
  "fixtures/wire/ios-catalog-about.json",
] as const;

export const MANAGE_WIRE_FIXTURE_FILES = [
  "fixtures/wire/desktop-manifest-bot-api-v1-dropped.json",
  "fixtures/wire/desktop-manifest-bot-api-v2-manage.json",
  "fixtures/wire/desktop-manifest-dropped-session-free.json",
  "fixtures/wire/desktop-manifest-manage.json",
  "fixtures/wire/desktop-manifest-no-manage-header.json",
  "fixtures/wire/ios-manifest-bot-api-v1-dropped.json",
  "fixtures/wire/ios-manifest-bot-api-v2-manage.json",
  "fixtures/wire/ios-manifest-dropped-unlisted.json",
  "fixtures/wire/ios-manifest-manage-without-review.json",
  "fixtures/wire/ios-manifest-review-manage.json",
] as const;

export function makeManagedRegistration(slug = "wiremanaged"): AppRegistration {
  return {
    appId: APP_MANAGED_ID,
    presentation: {
      affiliation: "partner",
      roster_default: true,
      name: { en: "Wire Managed", vi: "Wire Managed" },
      description: { en: "Fixture app declaring about and manage" },
      about: {
        developer_name: "Wire Fixture Studio",
        website_url: "https://wire-managed.example/",
        privacy_url: "https://wire-managed.example/legal/privacy",
        terms_url: "https://wire-managed.example/legal/terms",
        support_url: "https://support.wire-managed.example/help",
      },
    },
    specialist: {
      id: slug,
      name: "Wire Managed",
      subtitle: { vi: "Ứng dụng mẫu", en: "Fixture app" },
      status: "live",
      accent: "#1a2b3c",
      verified: true,
      rosterOrder: 10,
      avatar: null,
      avatarSrc: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/1",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: "https://wire-managed.example/connect" },
    surface: {
      web_origin: "https://wire-managed.example",
      panel_menu: [
        { id: "home", label_vi: "Trang chính", label_en: "Home", icon: "house", path: "/home" },
        {
          id: "account",
          label_vi: "Tài khoản",
          label_en: "Account",
          icon: "user-circle",
          path: "/account",
          ios_route: { id: "account-reader", path: "/reader/account" },
        },
        { id: "settings", label_vi: "Cài đặt", label_en: "Settings", icon: "sliders-horizontal", path: "/settings" },
        { id: "help", label_vi: "Trợ giúp", label_en: "Help", icon: "info", path: "/help" },
      ],
      composer_actions: [
        { id: "top-up", label_vi: "Nạp", label_en: "Top up", icon: "plus", path: "/pricing" },
      ],
      ios_non_commerce_route_ids: ["home", "account-reader", "settings"],
      manage: {
        account_route_id: "account",
        settings_route_id: "settings",
      },
    },
  };
}

export function makeManagedWithoutDeclarationsRegistration(): AppRegistration {
  const base = makeManagedRegistration();
  const { about: _about, ...presentation } = base.presentation!;
  const { manage: _manage, ...surface } = base.surface!;
  return {
    ...base,
    presentation,
    surface,
  };
}

export function makePlainRegistration(): AppRegistration {
  return {
    appId: APP_PLAIN_ID,
    presentation: {
      affiliation: "partner",
      roster_default: false,
      name: { en: "Wire Plain", vi: "Wire Plain" },
      description: { en: "Fixture app declaring neither about nor manage" },
    },
    specialist: {
      id: "wire-plain",
      name: "Wire Plain",
      subtitle: { vi: "Ứng dụng cơ bản", en: "Plain fixture app" },
      status: "live",
      accent: "#2b3c4d",
      verified: false,
      rosterOrder: 11,
      avatar: null,
      avatarSrc: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/1",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: "https://wire-plain.example/connect" },
    surface: {
      web_origin: "https://wire-plain.example",
      panel_menu: [
        { id: "home", label_vi: "Trang chính", label_en: "Home", icon: "house", path: "/home" },
      ],
      composer_actions: [],
    },
  };
}

export function makeSessionFreeRegistration(): AppRegistration {
  return {
    appId: APP_SESSION_FREE_ID,
    presentation: {
      affiliation: "partner",
      roster_default: false,
      name: { en: "Wire Session Free", vi: "Wire Session Free" },
      description: { en: "Non-bot v2 app with session-free settings route and unlisted iOS routes" },
    },
    specialist: {
      id: "wiresessionfree",
      name: "Wire Session Free",
      subtitle: null,
      status: "live",
      accent: null,
      verified: false,
      rosterOrder: 12,
      avatar: null,
      avatarSrc: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/1",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: "https://wire-session-free.example/connect" },
    surface: {
      web_origin: "https://wire-session-free.example",
      panel_menu: [
        { id: "home", label_vi: "Trang chính", label_en: "Home", icon: "house", path: "/home" },
        { id: "account", label_vi: "Tài khoản", label_en: "Account", icon: "user-circle", path: "/account" },
        { id: "help", label_vi: "Trợ giúp", label_en: "Help", icon: "info", path: "/help" },
      ],
      composer_actions: [],
      ios_non_commerce_route_ids: ["home"],
      manage: {
        account_route_id: "account",
        settings_route_id: "help",
      },
    },
  };
}

function makeBotRegistration(
  appId: string,
  slug: string,
  name: string,
  description: string,
  rosterOrder: number,
): AppRegistration {
  return {
    appId,
    presentation: {
      affiliation: "partner",
      roster_default: false,
      name: { en: name, vi: name },
      description: { en: description },
    },
    specialist: {
      id: slug,
      name,
      subtitle: null,
      status: "live",
      accent: null,
      verified: false,
      rosterOrder,
      avatar: null,
      avatarSrc: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/1",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: `https://${slug}.example/connect` },
    surface: {
      web_origin: `https://${slug}.example`,
      panel_menu: [
        { id: "home", label_vi: "Trang chính", label_en: "Home", icon: "house", path: "/home" },
        {
          id: "account",
          label_vi: "Tài khoản",
          label_en: "Account",
          icon: "user-circle",
          path: "/account",
          ios_route: { id: "account-reader", path: "/reader/account" },
        },
        { id: "settings", label_vi: "Cài đặt", label_en: "Settings", icon: "sliders-horizontal", path: "/settings" },
      ],
      composer_actions: [],
      ios_non_commerce_route_ids: ["home", "account-reader", "settings"],
      manage: {
        account_route_id: "account",
        settings_route_id: "settings",
      },
    },
  };
}

/** Alphanumeric hyphen-free slugs as required by `0629` `atum.app_bot_enroll`. */
export function makeBotV1Registration(): AppRegistration {
  return makeBotRegistration(
    APP_BOT_V1_ID,
    "wirebotv1",
    "Wire Bot V1",
    "Enrolled Bot API app on v1 launch profile (R3-A1 omits roles on desktop and iOS)",
    13,
  );
}

export function makeBotV1HiddenRegistration(): AppRegistration {
  return makeBotRegistration(
    APP_BOT_V1_HIDDEN_ID,
    "wirebotv1hidden",
    "Wire Bot V1 Hidden",
    "Enrolled Bot API app registered before Matrix binding (P1-1 hidden transport check)",
    14,
  );
}

export function makeBotV2Registration(): AppRegistration {
  return makeBotRegistration(
    APP_BOT_V2_ID,
    "wirebotv2",
    "Wire Bot V2",
    "Enrolled Bot API app on v2 launch profile (R3-A1 positive case on desktop and iOS)",
    15,
  );
}

/**
 * Canonical SQL seed for the disposable Slice 2 wire-capture database:
 * - computes valid launch declaration digests through `atum.app_launch_declaration_digest`
 *   (for v1 Bot API apps) and `atum.register_bot_panel_launch` (for v2 apps);
 * - sets `connection_required = true` and `launch_policy = 'linked_only'` explicitly and
 *   enrolls every fixture app through `atum.configure_app_launch_eligibility(..., true, ..., false)`
 *   so `matrix_app_connection_state` reports `available: true` for Matrix principals;
 * - enables endpoints through `atum.set_app_launch_endpoint_enabled`;
 * - enrolls and registers Bot API apps through `atum.app_bot_enroll`,
 *   `atum.app_bot_provision` (omitted on `wirebotv1hidden` to test unbound Matrix state),
 *   and `atum.bot_api_app_register`.
 */
export function buildWireSeamSeedSql(): string {
  return `
    insert into atum.apps (id, slug, display_name, verification_tier, status)
    values
      (:'managed_app'::uuid, 'wiremanaged', 'Wire Managed', 'verified', 'disabled'),
      (:'plain_app'::uuid, 'wire-plain', 'Wire Plain', 'unverified', 'disabled'),
      (:'session_free_app'::uuid, 'wiresessionfree', 'Wire Session Free', 'unverified', 'disabled'),
      (:'bot_v1_app'::uuid, 'wirebotv1', 'Wire Bot V1', 'unverified', 'disabled'),
      (:'bot_v1_hidden_app'::uuid, 'wirebotv1hidden', 'Wire Bot V1 Hidden', 'unverified', 'disabled'),
      (:'bot_v2_app'::uuid, 'wirebotv2', 'Wire Bot V2', 'unverified', 'disabled');

    insert into atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    )
    values
      (:'managed_ver'::uuid, :'managed_app'::uuid, '1.0.0', 'remote', 'https://wire-managed.example', 0,
       :'managed_digest', repeat('a', 64), 'approved', 'passed', repeat('b', 64)),
      (:'plain_ver'::uuid, :'plain_app'::uuid, '1.0.0', 'remote', 'https://wire-plain.example', 0,
       :'plain_digest', repeat('a', 64), 'approved', 'passed', repeat('b', 64)),
      (:'session_free_ver'::uuid, :'session_free_app'::uuid, '1.0.0', 'remote', 'https://wire-session-free.example', 0,
       :'session_free_digest', repeat('a', 64), 'approved', 'passed', repeat('b', 64)),
      (:'bot_v1_ver'::uuid, :'bot_v1_app'::uuid, '1.0.0', 'remote', 'https://wirebotv1.example', 0,
       :'bot_v1_digest', repeat('a', 64), 'approved', 'passed', repeat('b', 64)),
      (:'bot_v1_hidden_ver'::uuid, :'bot_v1_hidden_app'::uuid, '1.0.0', 'remote', 'https://wirebotv1hidden.example', 0,
       :'bot_v1_hidden_digest', repeat('a', 64), 'approved', 'passed', repeat('b', 64)),
      (:'bot_v2_ver'::uuid, :'bot_v2_app'::uuid, '1.0.0', 'remote', 'https://wirebotv2.example', 0,
       :'bot_v2_digest', repeat('a', 64), 'approved', 'passed', repeat('b', 64));

    -- Version-scoped declarations before first activation.
    -- Enrolled legacy_turn apps (wiremanaged, wiresessionfree) use v1 launch (launchable via v1 issuer).
    select atum.register_app_launch_endpoint(
      :'managed_app'::uuid, :'managed_ver'::uuid, '/atum/launch',
      array['home', 'account', 'account-reader', 'settings'],
      atum.app_launch_declaration_digest(
        :'managed_app'::uuid, :'managed_ver'::uuid, '/atum/launch',
        array['home', 'account', 'account-reader', 'settings']
      )
    );
    select atum.register_app_panel(
      :'managed_app'::uuid, :'managed_ver'::uuid,
      '{"profile":"atum.app-panel/1","pages":[{"route_id":"home","glyph":"house"}]}'::jsonb
    );

    select atum.register_app_launch_endpoint(
      :'session_free_app'::uuid, :'session_free_ver'::uuid, '/atum/launch',
      array['home', 'account'],
      atum.app_launch_declaration_digest(
        :'session_free_app'::uuid, :'session_free_ver'::uuid, '/atum/launch',
        array['home', 'account']
      )
    );

    select atum.register_app_launch_endpoint(
      :'bot_v1_app'::uuid, :'bot_v1_ver'::uuid, '/atum/launch',
      array['home', 'account', 'account-reader', 'settings'],
      atum.app_launch_declaration_digest(
        :'bot_v1_app'::uuid, :'bot_v1_ver'::uuid, '/atum/launch',
        array['home', 'account', 'account-reader', 'settings']
      )
    );

    select atum.register_app_launch_endpoint(
      :'bot_v1_hidden_app'::uuid, :'bot_v1_hidden_ver'::uuid, '/atum/launch',
      array['home', 'account', 'account-reader', 'settings'],
      atum.app_launch_declaration_digest(
        :'bot_v1_hidden_app'::uuid, :'bot_v1_hidden_ver'::uuid, '/atum/launch',
        array['home', 'account', 'account-reader', 'settings']
      )
    );

    select atum.register_bot_panel_launch(
      :'bot_v2_app'::uuid, :'bot_v2_ver'::uuid, '/atum/launch',
      array['home', 'account', 'account-reader', 'settings'],
      'https://wirebotv2.example', true
    );
    select atum.register_app_panel(
      :'bot_v2_app'::uuid, :'bot_v2_ver'::uuid,
      '{"profile":"atum.app-panel/1","pages":[{"route_id":"home","glyph":"house"}]}'::jsonb
    );

    -- Activate versions with explicit launch_policy and enroll launch eligibility (cohort_gated = false).
    update atum.apps set status = 'active', active_version_id = :'managed_ver'::uuid, connection_required = true, launch_policy = 'linked_only' where id = :'managed_app'::uuid;
    update atum.apps set status = 'active', active_version_id = :'plain_ver'::uuid, connection_required = true, launch_policy = 'linked_only' where id = :'plain_app'::uuid;
    update atum.apps set status = 'active', active_version_id = :'session_free_ver'::uuid, connection_required = true, launch_policy = 'linked_only' where id = :'session_free_app'::uuid;
    update atum.apps set status = 'active', active_version_id = :'bot_v1_ver'::uuid, connection_required = true, launch_policy = 'linked_only' where id = :'bot_v1_app'::uuid;
    update atum.apps set status = 'active', active_version_id = :'bot_v1_hidden_ver'::uuid, connection_required = true, launch_policy = 'linked_only' where id = :'bot_v1_hidden_app'::uuid;
    update atum.apps set status = 'active', active_version_id = :'bot_v2_ver'::uuid, connection_required = true, launch_policy = 'linked_only' where id = :'bot_v2_app'::uuid;

    select atum.configure_app_launch_eligibility(:'managed_app'::uuid, true, 'slice 2 wire seam', false);
    select atum.configure_app_launch_eligibility(:'plain_app'::uuid, true, 'slice 2 wire seam', false);
    select atum.configure_app_launch_eligibility(:'session_free_app'::uuid, true, 'slice 2 wire seam', false);
    select atum.configure_app_launch_eligibility(:'bot_v1_app'::uuid, true, 'slice 2 wire seam', false);
    select atum.configure_app_launch_eligibility(:'bot_v1_hidden_app'::uuid, true, 'slice 2 wire seam', false);
    select atum.configure_app_launch_eligibility(:'bot_v2_app'::uuid, true, 'slice 2 wire seam', false);

    select atum.set_app_launch_endpoint_enabled(id, true)
    from atum.app_launch_endpoints
    where app_version_id in (
      :'managed_ver'::uuid,
      :'session_free_ver'::uuid,
      :'bot_v1_ver'::uuid,
      :'bot_v1_hidden_ver'::uuid,
      :'bot_v2_ver'::uuid
    );

    -- Enroll legacy_turn apps after activation (provisioned without bot_api_app_register -> transport_mode = legacy_turn).
    select atum.app_bot_enroll('wire-seam', :'managed_app'::uuid, '/specialists/wiremanaged.png', repeat('d', 64), 1, 'chat', false);
    select atum.app_bot_provision('wire-seam', 'wiremanaged', 'https://mas.wire.test/', 'WIREMANAGED');

    select atum.app_bot_enroll('wire-seam', :'session_free_app'::uuid, '/specialists/wiresessionfree.png', repeat('d', 64), 1, 'chat', false);
    select atum.app_bot_provision('wire-seam', 'wiresessionfree', 'https://mas.wire.test/', 'WIRESESSIONFREE');

    -- Enroll and register Bot API apps after activation (0340 requires active app + app_bots row).
    select atum.app_bot_enroll('wire-seam', :'bot_v1_app'::uuid, '/specialists/wirebotv1.png', repeat('d', 64), 1, 'chat', false);
    select atum.app_bot_provision('wire-seam', 'wirebotv1', 'https://mas.wire.test/', 'WIREBOTV1');
    select atum.bot_api_app_register(:'bot_v1_app'::uuid);

    -- wirebotv1hidden intentionally skips app_bot_provision so matrix_user stays NULL (excluded from public app_bot_catalog).
    select atum.app_bot_enroll('wire-seam', :'bot_v1_hidden_app'::uuid, '/specialists/wirebotv1hidden.png', repeat('d', 64), 1, 'chat', false);
    select atum.bot_api_app_register(:'bot_v1_hidden_app'::uuid);

    select atum.app_bot_enroll('wire-seam', :'bot_v2_app'::uuid, '/specialists/wirebotv2.png', repeat('d', 64), 1, 'chat', false);
    select atum.app_bot_provision('wire-seam', 'wirebotv2', 'https://mas.wire.test/', 'WIREBOTV2');
    select atum.bot_api_app_register(:'bot_v2_app'::uuid);
  `;
}

/**
 * Reseeds `wiremanaged` in-place on the same disposable database with the exact same
 * app id, version id, launch declaration, panel, launch policy, launch eligibility, and
 * `legacy_turn` bot enrollment, swapping only `manifest_digest` so the seam can prove
 * byte-identical no-header manifest responses with and without `presentation.about` /
 * `surface.manage`.
 */
export function buildReseedManagedAppSql(): string {
  return `
    update atum.apps
    set status = 'disabled', active_version_id = null, launch_policy = 'disabled'
    where id = :'managed_app'::uuid;

    delete from atum.app_panels where app_id = :'managed_app'::uuid;
    delete from atum.app_launch_endpoints where app_id = :'managed_app'::uuid;
    delete from atum.app_trust_events where app_version_id = :'managed_ver'::uuid;
    delete from atum.app_versions where id = :'managed_ver'::uuid;

    insert into atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    )
    values (
      :'managed_ver'::uuid, :'managed_app'::uuid, '1.0.0', 'remote', 'https://wire-managed.example', 0,
      :'managed_digest', repeat('a', 64), 'approved', 'passed', repeat('b', 64)
    );

    select atum.register_app_launch_endpoint(
      :'managed_app'::uuid, :'managed_ver'::uuid, '/atum/launch',
      array['home', 'account', 'account-reader', 'settings'],
      atum.app_launch_declaration_digest(
        :'managed_app'::uuid, :'managed_ver'::uuid, '/atum/launch',
        array['home', 'account', 'account-reader', 'settings']
      )
    );
    select atum.register_app_panel(
      :'managed_app'::uuid, :'managed_ver'::uuid,
      '{"profile":"atum.app-panel/1","pages":[{"route_id":"home","glyph":"house"}]}'::jsonb
    );

    update atum.apps
    set status = 'active', active_version_id = :'managed_ver'::uuid,
        connection_required = true, launch_policy = 'linked_only'
    where id = :'managed_app'::uuid;

    select atum.set_app_launch_endpoint_enabled(id, true)
    from atum.app_launch_endpoints
    where app_version_id = :'managed_ver'::uuid;
  `;
}

export function normalizeSlice2Volatile(
  value: unknown,
  volatileFields: readonly VolatileFieldSpec[] = SLICE2_VOLATILE_FIELDS,
  path = "",
): unknown {
  if (volatileFields.length === 0) return value;
  const byPath = new Map(volatileFields.map((entry) => [entry.path, entry]));
  const walk = (node: unknown, currentPath: string): unknown => {
    if (Array.isArray(node)) {
      return node.map((item, idx) => walk(item, `${currentPath}[${idx}]`));
    }
    if (node && typeof node === "object") {
      const out: Record<string, unknown> = {};
      for (const [key, child] of Object.entries(node)) {
        const fieldPath = currentPath ? `${currentPath}.${key}` : key;
        const spec = byPath.get(fieldPath);
        if (spec && typeof child === "string") {
          if (!spec.pattern.test(child)) {
            throw new Error(`volatile_field_format_mismatch:${fieldPath}`);
          }
          out[key] = spec.placeholder;
        } else {
          out[key] = walk(child, fieldPath);
        }
      }
      return out;
    }
    return node;
  };
  return walk(value, path);
}

export function assertDeclaredWireInventory(packRoot: string, expectedWireFiles: readonly string[]): void {
  const contractPath = resolve(packRoot, "contract.json");
  const contract = JSON.parse(readFileSync(contractPath, "utf8")) as {
    pack_files?: string[];
    fixtures?: Array<{ file: string; message: string; expect: string }>;
  };
  const expectedSorted = [...expectedWireFiles].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
  const declaredPackWire = (contract.pack_files ?? [])
    .filter((file) => file.startsWith("fixtures/wire/") && file.endsWith(".json"))
    .sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
  const declaredFixtureWire = (contract.fixtures ?? [])
    .map((entry) => entry.file)
    .filter((file) => file.startsWith("fixtures/wire/") && file.endsWith(".json"))
    .sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));

  if (JSON.stringify(declaredPackWire) !== JSON.stringify(expectedSorted)) {
    throw new Error(
      `pack_files wire inventory mismatch in ${contractPath}: expected ${JSON.stringify(expectedSorted)}, got ${JSON.stringify(declaredPackWire)}`,
    );
  }
  if (JSON.stringify(declaredFixtureWire) !== JSON.stringify(expectedSorted)) {
    throw new Error(
      `fixtures wire inventory mismatch in ${contractPath}: expected ${JSON.stringify(expectedSorted)}, got ${JSON.stringify(declaredFixtureWire)}`,
    );
  }
}

export function writeWireFixtureBytes(
  filePath: string,
  liveBytes: Buffer,
  baselineBytes?: Buffer,
): void {
  if (baselineBytes !== undefined && Buffer.compare(liveBytes, baselineBytes) !== 0) {
    throw new Error(`baseline_byte_mismatch:${filePath}`);
  }
  mkdirSync(dirname(filePath), { recursive: true });
  writeFileSync(filePath, liveBytes);
}

export function verifyWireFixtureBytes(options: {
  filePath: string;
  liveBytes: Buffer;
  baselineBytes?: Buffer | undefined;
  volatileFields?: readonly VolatileFieldSpec[] | undefined;
}): void {
  const { filePath, liveBytes, baselineBytes, volatileFields = SLICE2_VOLATILE_FIELDS } = options;
  if (!existsSync(filePath)) {
    throw new Error(`missing_wire_fixture:${filePath}`);
  }
  if (baselineBytes !== undefined && Buffer.compare(liveBytes, baselineBytes) !== 0) {
    throw new Error(`baseline_byte_mismatch:${filePath}`);
  }
  const committedBytes = readFileSync(filePath);
  if (volatileFields.length === 0) {
    if (Buffer.compare(liveBytes, committedBytes) !== 0) {
      throw new Error(`wire_fixture_byte_mismatch:${filePath}`);
    }
    return;
  }
  const liveNormalized = normalizeSlice2Volatile(JSON.parse(liveBytes.toString("utf8")), volatileFields);
  const committedNormalized = normalizeSlice2Volatile(JSON.parse(committedBytes.toString("utf8")), volatileFields);
  if (JSON.stringify(liveNormalized) !== JSON.stringify(committedNormalized)) {
    throw new Error(`wire_fixture_semantic_mismatch:${filePath}`);
  }
}
