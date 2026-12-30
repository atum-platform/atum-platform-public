#!/usr/bin/env node
/**
 * Native PostgreSQL 17 seam test suite for Slice P1 (§5.3 rows 1–8).
 * Invoked by `scripts/test-app-promote-native.sh` against a disposable PG17
 * cluster running the complete migration lineage.
 */
import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { createServer as createHttpServer } from "node:http";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import {
  AppRegistrationSchema,
  appRegistrationDigest,
} from "../apps/shell/src/lib/app-registration.ts";
import {
  DEFAULT_APPROVALS_PATH,
  DEFAULT_FIRST_SQL_BODY_PATH,
  DEFAULT_REGISTRATIONS_PATH,
  DEFAULT_SQL_BODY_PATH,
  DEFAULT_STAGED_REGISTRATIONS_PATH,
  REHEARSAL_PROFILE,
  buildFirstActivationPlan,
  buildPromotionPlan,
  createLifecycleCredential,
  revokeLifecycleCredential,
  fileSha256Hex,
  renderBoundExecutionSql,
  runBoundSql as runBoundSqlUnsigned,
  runPlanSpecificLocalSequence,
  runPsql,
  runReadback,
  sha256Hex,
  verifyRehearsalTextIsRollbackOnly,
} from "./app-promote.mjs";
import {
  canonicalRegistrationDocument,
  localRegistryMaterial,
  registryExecutionVariables,
} from "./app-promote-registry.mjs";

const REPO_ROOT = resolve(fileURLToPath(new URL("..", import.meta.url)));

function getArg(name) {
  const idx = process.argv.indexOf(name);
  return idx !== -1 ? process.argv[idx + 1] : null;
}

const DB_URL = getArg("--db-url") ?? process.env.DATABASE_URL;
if (!DB_URL) {
  throw new Error("usage: app-promote-native-seam.mjs --db-url <postgres-url>");
}

function psqlBin() {
  const dir = process.env.PG_BIN ?? process.env.POSTGRES17_BIN;
  return dir ? resolve(dir, "psql") : "psql";
}

function sql(query) {
  return execFileSync(
    psqlBin(),
    ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", DB_URL],
    { input: query, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"] },
  ).trim();
}

const APP_ID = "77770000-0000-4000-8000-000000000001";
const OTHER_APP_ID = "77770000-0000-4000-8000-000000000002";
const CREEK_APP_ID = "77770000-0000-4000-8000-000000000003";
const MARSH_APP_ID = "77770000-0000-4000-8000-000000000004";
const OUTGOING_ID = "77770000-0000-4000-8000-000000000101";
const SUCCESSOR_ID = "77770000-0000-4000-8000-000000000102";
const THIRD_VER_ID = "77770000-0000-4000-8000-000000000103";
const NEVER_VER_ID = "77770000-0000-4000-8000-000000000104";
const UNACTIVATED_VER_ID = "77770000-0000-4000-8000-000000000105";
const V1_ONLY_LC_VER_ID = "77770000-0000-4000-8000-000000000106";
const CRED_ID = "77770000-0000-4000-8000-000000000201";
const BOT_PRINCIPAL_ID = "77770000-0000-4000-8000-000000000301";
const OTHER_BOT_PRINCIPAL_ID = "77770000-0000-4000-8000-000000000302";
const HUMAN_PRINCIPAL_ID = "77770000-0000-4000-8000-000000000303";
const MARSH_BOT_PRINCIPAL_ID = "77770000-0000-4000-8000-000000000304";
const CREEK_OUTGOING_ID = "77770000-0000-4000-8000-000000000401";
const CREEK_V1_SUCC_ID = "77770000-0000-4000-8000-000000000402";
const CREEK_V2_SUCC_ID = "77770000-0000-4000-8000-000000000403";
const CREEK_DISABLED_SUCC_ID = "77770000-0000-4000-8000-000000000404";
const CREEK_ABSENT_SUCC_ID = "77770000-0000-4000-8000-000000000405";
const CREEK_PANEL_SUCC_ID = "77770000-0000-4000-8000-000000000406";
const CREEK_CRED_ID = "77770000-0000-4000-8000-000000000499";
const MARSH_OUTGOING_ID = "77770000-0000-4000-8000-000000000801";
const MARSH_SUCC_ID = "77770000-0000-4000-8000-000000000802";
const MARSH_CRED_ID = "77770000-0000-4000-8000-000000000899";

/**
 * Registration documents by digest. Since 0651 a promotion commits only with an approval
 * bound to the stored document its `manifest_digest` names, so every fixture registration
 * is offered here.
 */
const SEAM_DOCUMENTS = {};
function offerDocument(registration) {
  const { document, digest } = canonicalRegistrationDocument(registration);
  SEAM_DOCUMENTS[digest] = document;
  return digest;
}

/**
 * `runBoundSql` as the rows have always called it. A COMMIT is a real promotion
 * transaction (Wave B, B5): it gets a fresh operation id and a throwaway approval,
 * resolved exactly as the tool's own local sequence resolves them. A caller that passes
 * `registry` (including `null`, for a deliberately unsigned run) is left alone.
 */
function runBoundSql(args) {
  const planSha256 = args.planSha256 ?? sha256Hex(JSON.stringify(args.plan));
  if (args.mode !== "commit" || args.registry !== undefined) {
    return runBoundSqlUnsigned({ ...args, planSha256 });
  }
  return runBoundSqlUnsigned({
    ...args,
    planSha256,
    registry: localRegistryMaterial({
      dbUrl: args.dbUrl,
      plan: args.plan,
      planSha256,
      expectTransition: args.expectTransition,
      bodySqlPath: args.bodySqlPath,
      documents: SEAM_DOCUMENTS,
      runBound: runBoundSqlUnsigned,
    }),
  });
}

const BODY_SHA = fileSha256Hex(DEFAULT_SQL_BODY_PATH);
const FIRST_BODY_SHA = fileSha256Hex(DEFAULT_FIRST_SQL_BODY_PATH);

function makeRiverRegistration(extraRoutes = []) {
  return AppRegistrationSchema.parse({
    appId: APP_ID,
    specialist: {
      id: "river",
      name: "River",
      subtitle: { vi: "Trợ lý River", en: "River assistant" },
      status: "live",
      accent: "#10B3D6",
      verified: true,
      rosterOrder: 10,
      avatar: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/2",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: "https://river.example.com/atum/connect" },
    surface: {
      web_origin: "https://river.example.com",
      panel_menu: [
        { id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" },
        { id: "home", label_vi: "Trang chủ", label_en: "Home", icon: "house", path: "/home" },
        ...extraRoutes,
      ],
      composer_actions: [],
      ios_non_commerce_route_ids: ["chat", "home", ...extraRoutes.map((r) => r.id)],
    },
  });
}

function makeCreekRegistration() {
  return AppRegistrationSchema.parse({
    appId: CREEK_APP_ID,
    specialist: {
      id: "creek",
      name: "Creek",
      subtitle: { vi: "Trợ lý Creek", en: "Creek assistant" },
      status: "live",
      accent: "#10B3D6",
      verified: true,
      rosterOrder: 11,
      avatar: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/2",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: "https://creek.example.com/atum/connect" },
    surface: {
      web_origin: "https://creek.example.com",
      panel_menu: [
        { id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" },
        { id: "home", label_vi: "Trang chủ", label_en: "Home", icon: "house", path: "/home" },
      ],
      composer_actions: [],
      ios_non_commerce_route_ids: ["chat", "home"],
    },
  });
}

const RIVER_REG_V1 = makeRiverRegistration();
const RIVER_REG_V2 = makeRiverRegistration([
  { id: "guide", label_vi: "Hướng dẫn", label_en: "Guide", icon: "book-open", path: "/guide" },
]);
const CREEK_REG = makeCreekRegistration();
const MARSH_REG = AppRegistrationSchema.parse({
  appId: MARSH_APP_ID,
  specialist: {
    id: "marsh",
    name: "Marsh",
    subtitle: { vi: "Trợ lý Marsh", en: "Marsh assistant" },
    status: "live",
    accent: "#10B3D6",
    verified: true,
    rosterOrder: 12,
    avatar: null,
    protocolCapabilities: ["response.streaming"],
    sharedMemoryCategories: [],
  },
  artifactAccess: "linked_subject",
  ordinaryProfile: "atum.turn-memory/2",
  memoryContext: "not_supplied",
  connection: { authorizeUrl: "https://marsh.example.com/atum/connect" },
  surface: {
    web_origin: "https://marsh.example.com",
    panel_menu: [
      { id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" },
      { id: "home", label_vi: "Trang chủ", label_en: "Home", icon: "house", path: "/home" },
      { id: "account", label_vi: "Tài khoản", label_en: "Account", icon: "user", path: "/account" },
      { id: "settings", label_vi: "Cài đặt", label_en: "Settings", icon: "gear", path: "/settings" },
    ],
    composer_actions: [],
    ios_non_commerce_route_ids: ["chat", "home", "account", "settings"],
    manage: { account_route_id: "account", settings_route_id: "settings" },
  },
});

for (const registration of [RIVER_REG_V1, RIVER_REG_V2, CREEK_REG, MARSH_REG]) offerDocument(registration);

const RIVER_DIGEST_V1 = appRegistrationDigest(RIVER_REG_V1);
const RIVER_DIGEST_V2 = appRegistrationDigest(RIVER_REG_V2);
const CREEK_DIGEST = appRegistrationDigest(CREEK_REG);
const MARSH_DIGEST = appRegistrationDigest(MARSH_REG);

function seedBaseline() {
  sql(`
    INSERT INTO atum.apps (id, slug, display_name, verification_tier, status, disabled_reason, launch_policy, advisory_context_profile)
    VALUES
      ('${APP_ID}', 'river', 'River', 'verified', 'disabled', 'seed', 'disabled', 'atum.turn-advisory/1'),
      ('${OTHER_APP_ID}', 'otherapp', 'Other', 'verified', 'disabled', 'seed', 'disabled', NULL),
      ('${CREEK_APP_ID}', 'creek', 'Creek', 'verified', 'disabled', 'seed', 'disabled', NULL),
      ('${MARSH_APP_ID}', 'marsh', 'Marsh', 'verified', 'disabled', 'seed', 'disabled', NULL);

    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${OUTGOING_ID}', '${APP_ID}', 'river-v1+registration.${RIVER_DIGEST_V1.slice(0, 12)}+init.20261201',
      'remote', 'https://river.example.com', 0,
      '${RIVER_DIGEST_V1}', '${"a".repeat(64)}', 'approved', 'passed', '${"b".repeat(64)}'
    );

    INSERT INTO atum.app_service_credentials (id, app_id, direction, secret_hash, scopes, not_before)
    VALUES (
      '${CRED_ID}', '${APP_ID}', 'platform_to_app', '${"1".repeat(64)}',
      ARRAY['lifecycle.deliver']::text[], clock_timestamp() - interval '1 hour'
    );

    INSERT INTO atum.app_claim_return_uris (app_id, app_version_id, return_uri)
    VALUES ('${APP_ID}', '${OUTGOING_ID}', 'https://river.example.com/atum/return');

    INSERT INTO atum.app_lifecycle_endpoints (
      app_id, app_version_id, issuer, audience, delivery_url, credential_id, accepted_profiles, enabled
    ) VALUES (
      '${APP_ID}', '${OUTGOING_ID}', 'https://api.atumplatform.com', 'https://river.example.com',
      'https://river.example.com/api/atum/lifecycle', '${CRED_ID}',
      ARRAY['atum.app-lifecycle/2']::text[], false
    );

    SELECT atum.register_bot_panel_launch(
      '${APP_ID}', '${OUTGOING_ID}', '/atum/launch/panel',
      ARRAY['chat', 'home']::text[], 'https://river.example.com', true
    );

    SELECT atum.register_app_version_network_origin(
      '${APP_ID}', '${OUTGOING_ID}', 'https://cdn.river.example.com', ARRAY['connect']::text[]
    );

    INSERT INTO atum.app_version_action_capabilities (
      app_version_id, app_id, action_kind, action_domain, executor_kind, policy_expires_at
    ) VALUES (
      '${OUTGOING_ID}', '${APP_ID}', 'river.lookup', 'self', 'provider',
      '2030-01-01T00:00:00Z'::timestamptz
    );

    SELECT atum.register_app_panel(
      '${APP_ID}', '${OUTGOING_ID}',
      '{"profile":"atum.app-panel/1","default_page":"home","pages":[{"route_id":"home","glyph":"house"}]}'::jsonb
    );

    UPDATE atum.apps SET status = 'active', active_version_id = '${OUTGOING_ID}' WHERE id = '${APP_ID}';
    SELECT atum.configure_app_launch_eligibility('${APP_ID}', true, 'native seam test', false);
    SELECT atum.configure_app_launch_policy('${APP_ID}', 'linked_only');
    UPDATE atum.app_lifecycle_endpoints SET enabled = true WHERE app_version_id = '${OUTGOING_ID}';
    UPDATE atum.app_launch_endpoints SET enabled = true WHERE app_version_id = '${OUTGOING_ID}';

    INSERT INTO atum.principals (id, kind, state) VALUES
      ('${BOT_PRINCIPAL_ID}', 'app', 'active'),
      ('${OTHER_BOT_PRINCIPAL_ID}', 'app', 'active'),
      ('${HUMAN_PRINCIPAL_ID}', 'human', 'active'),
      ('${MARSH_BOT_PRINCIPAL_ID}', 'app', 'active');

    INSERT INTO atum_private.app_bots (
      app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name, avatar_path, avatar_sha256,
      direct_profile, group_profile, disclosure_version, open_route, purchase_route, state
    ) VALUES (
      '${APP_ID}', 'river', '${BOT_PRINCIPAL_ID}',
      'https://mas.atum.test', 'bot_river', '@river_bot:atum.test',
      'river_bot', 'River', '/specialists/river.png', '${"2".repeat(64)}',
      'atum.turn-memory/1', 'atum.turn-room/1', 2, 'chat', 'chat', 'active'
    ), (
      '${OTHER_APP_ID}', 'otherapp', '${OTHER_BOT_PRINCIPAL_ID}',
      'https://mas.atum.test', 'bot_otherapp', '@otherapp_bot:atum.test',
      'otherapp_bot', 'Other', '/specialists/other.png', '${"3".repeat(64)}',
      'atum.turn-memory/1', 'atum.turn-room/1', 2, 'chat', 'chat', 'active'
    ), (
      -- P1-3: Unbound bot (issuer/mas_user/matrix_user all NULL) WITH a matching device AND bot_api_apps row!
      '${MARSH_APP_ID}', 'marsh', '${MARSH_BOT_PRINCIPAL_ID}',
      NULL, NULL, NULL,
      'marsh_bot', 'Marsh', '/specialists/marsh.png', '${"4".repeat(64)}',
      'atum.turn-memory/1', 'atum.turn-room/1', 2, 'chat', 'chat', 'active'
    );

    INSERT INTO atum_private.app_bot_devices (app_id, generation, device_id)
    VALUES
      ('${APP_ID}', 1, 'RIVERDEV1'),
      ('${OTHER_APP_ID}', 1, 'OTHERDEV1'),
      ('${MARSH_APP_ID}', 1, 'MARSHDEV1');

    INSERT INTO atum_private.bot_api_apps (app_id, bot_id, transport_mode)
    VALUES
      ('${APP_ID}', '${APP_ID}', 'bot_api'),
      ('${MARSH_APP_ID}', '${MARSH_APP_ID}', 'bot_api');

    -- Seed Marsh active v2 version so P1-3 tests readback, plan-time validation, and SQL body on an unbound bot
    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${MARSH_OUTGOING_ID}', '${MARSH_APP_ID}',
      'marsh-v1+registration.${MARSH_DIGEST.slice(0, 12)}+init.20261201',
      'remote', 'https://marsh.example.com', 0,
      '${MARSH_DIGEST}', '${"e".repeat(64)}', 'approved', 'passed', '${"f".repeat(64)}'
    );
    INSERT INTO atum.app_service_credentials (id, app_id, direction, secret_hash, scopes, not_before)
    VALUES (
      '${MARSH_CRED_ID}', '${MARSH_APP_ID}', 'platform_to_app', '${"8".repeat(64)}',
      ARRAY['lifecycle.deliver']::text[], clock_timestamp() - interval '1 hour'
    );
    INSERT INTO atum.app_lifecycle_endpoints (
      app_id, app_version_id, issuer, audience, delivery_url, credential_id, accepted_profiles, enabled
    ) VALUES (
      '${MARSH_APP_ID}', '${MARSH_OUTGOING_ID}', 'https://api.atumplatform.com', 'https://marsh.example.com',
      'https://marsh.example.com/api/atum/lifecycle', '${MARSH_CRED_ID}',
      ARRAY['atum.app-lifecycle/2']::text[], false
    );
    SELECT atum.register_bot_panel_launch(
      '${MARSH_APP_ID}', '${MARSH_OUTGOING_ID}', '/atum/launch/panel',
      ARRAY['chat', 'home', 'account', 'settings']::text[], 'https://marsh.example.com', true
    );
    UPDATE atum.apps SET status = 'active', active_version_id = '${MARSH_OUTGOING_ID}' WHERE id = '${MARSH_APP_ID}';
    SELECT atum.configure_app_launch_eligibility('${MARSH_APP_ID}', true, 'native seam test marsh', false);
    SELECT atum.configure_app_launch_policy('${MARSH_APP_ID}', 'linked_only');
    UPDATE atum.app_lifecycle_endpoints SET enabled = true WHERE app_version_id = '${MARSH_OUTGOING_ID}';
    UPDATE atum.app_launch_endpoints SET enabled = true WHERE app_version_id = '${MARSH_OUTGOING_ID}';

    -- Seed Creek (panelless outgoing v1 app for Row 7 & Row 8)
    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${CREEK_OUTGOING_ID}', '${CREEK_APP_ID}',
      'creek-v1+registration.${CREEK_DIGEST.slice(0, 12)}+init.20261201',
      'remote', 'https://creek.example.com', 0,
      '${CREEK_DIGEST}', '${"c".repeat(64)}', 'approved', 'passed', '${"d".repeat(64)}'
    );

    INSERT INTO atum.app_service_credentials (id, app_id, direction, secret_hash, scopes, not_before)
    VALUES (
      '${CREEK_CRED_ID}', '${CREEK_APP_ID}', 'platform_to_app', '${"9".repeat(64)}',
      ARRAY['lifecycle.deliver']::text[], clock_timestamp() - interval '1 hour'
    );

    INSERT INTO atum.app_lifecycle_endpoints (
      app_id, app_version_id, issuer, audience, delivery_url, credential_id, accepted_profiles, enabled
    ) VALUES (
      '${CREEK_APP_ID}', '${CREEK_OUTGOING_ID}', 'https://api.atumplatform.com', 'https://creek.example.com',
      'https://creek.example.com/api/atum/lifecycle', '${CREEK_CRED_ID}',
      ARRAY['atum.app-lifecycle/2']::text[], false
    );

    SELECT atum.register_app_launch_endpoint(
      '${CREEK_APP_ID}', '${CREEK_OUTGOING_ID}', '/atum/launch', ARRAY['chat']::text[],
      atum.app_launch_declaration_digest('${CREEK_APP_ID}', '${CREEK_OUTGOING_ID}', '/atum/launch', ARRAY['chat']::text[])
    );

    UPDATE atum.apps SET status = 'active', active_version_id = '${CREEK_OUTGOING_ID}' WHERE id = '${CREEK_APP_ID}';
    SELECT atum.configure_app_launch_eligibility('${CREEK_APP_ID}', true, 'native seam test creek', false);
    SELECT atum.configure_app_launch_policy('${CREEK_APP_ID}', 'linked_only');
    UPDATE atum.app_lifecycle_endpoints SET enabled = true WHERE app_version_id = '${CREEK_OUTGOING_ID}';
    UPDATE atum.app_launch_endpoints SET enabled = true WHERE app_version_id = '${CREEK_OUTGOING_ID}';
  `);
}

function snapshotSuccessorDeclarations(versionId) {
  return sql(`
    SELECT jsonb_build_object(
      'version', (
        SELECT jsonb_build_object(
          'id', v.id, 'version', v.version, 'manifest_digest', v.manifest_digest,
          'first_activated_at', to_char(v.first_activated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        )
        FROM atum.app_versions v WHERE v.id = '${versionId}'
      ),
      'return_uris', (SELECT COALESCE(jsonb_agg(r.return_uri ORDER BY r.return_uri), '[]'::jsonb) FROM atum.app_claim_return_uris r WHERE r.app_version_id = '${versionId}'),
      'lifecycle', (SELECT jsonb_build_object('issuer', e.issuer, 'audience', e.audience, 'delivery_url', e.delivery_url, 'credential_id', e.credential_id, 'accepted_profiles', e.accepted_profiles, 'enabled', e.enabled) FROM atum.app_lifecycle_endpoints e WHERE e.app_version_id = '${versionId}'),
      'launch', (SELECT jsonb_build_object('profile', l.launch_profile, 'path', l.path, 'routes', l.session_route_ids, 'audience', l.approved_audience, 'embed', l.embed_host, 'enabled', l.enabled, 'digest', l.declaration_digest) FROM atum.app_launch_endpoints l WHERE l.app_version_id = '${versionId}'),
      'network', (SELECT COALESCE(jsonb_agg(jsonb_build_object('origin', o.origin, 'kinds', o.kinds) ORDER BY o.origin), '[]'::jsonb) FROM atum.app_version_network_origins o WHERE o.app_version_id = '${versionId}'),
      'caps', (SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', c.action_kind, 'domain', c.action_domain, 'exec', c.executor_kind, 'exp', c.policy_expires_at) ORDER BY c.action_kind), '[]'::jsonb) FROM atum.app_version_action_capabilities c WHERE c.app_version_id = '${versionId}'),
      'panel', (SELECT p.panel FROM atum.app_panels p WHERE p.app_version_id = '${versionId}')
    )::text;
  `);
}

function getSeededUsers() {
  const rows = sql(`SELECT id::text FROM auth.users ORDER BY email LIMIT 2;`).split("\n").filter(Boolean);
  assert.ok(rows.length >= 2, "expected at least 2 seeded auth.users");
  return { aliceId: rows[0], bobId: rows[1] };
}

function ensureConversationAndMessage(userId) {
  const convId = "77770000-0000-4000-8000-000000000911";
  const msgId = "77770000-0000-4000-8000-000000000912";
  sql(`
    INSERT INTO atum.account_memberships (user_id, status, email_verified)
    VALUES ('${userId}', 'active', true)
    ON CONFLICT (user_id) DO NOTHING;
    INSERT INTO atum.conversations (id, user_id, specialist)
    VALUES ('${convId}', '${userId}', NULL)
    ON CONFLICT DO NOTHING;
    INSERT INTO atum.conversation_participants (conversation_id, participant_type, user_id)
    VALUES ('${convId}', 'user', '${userId}')
    ON CONFLICT DO NOTHING;
    INSERT INTO atum.messages (id, conversation_id, sender_type, sender_id, content)
    VALUES ('${msgId}', '${convId}', 'user', '${userId}', 'hello')
    ON CONFLICT DO NOTHING;
  `);
  return { convId, msgId };
}

async function main() {
  assert.equal(sql("SELECT current_setting('server_version_num')::integer / 10000;"), "17");
  // Snapshot a clean migrated template DB BEFORE seeding so P1-2 plan-specific local sequence
  // runs against a genuinely fresh full-lineage PG17 database seeded solely from plan.observed!
  const adminUrlObj = new URL(DB_URL);
  adminUrlObj.pathname = "/template1";
  runPsql({
    dbUrl: adminUrlObj.toString(),
    args: ["-X", "-q", "-v", "ON_ERROR_STOP=1"],
    input: "CREATE DATABASE atum_rehearse_template TEMPLATE postgres;",
  });
  const templateUrlObj = new URL(DB_URL);
  templateUrlObj.pathname = "/atum_rehearse_template";
  const TEMPLATE_DB_URL = templateUrlObj.toString();

  seedBaseline();
  console.log("NATIVE_SEAM_SEED_OK");

  // Exercise psql interpolation, the real credential guard and the audit trigger.
  // Only SSM is simulated. No synthetic bearer goes into a SQL command.
  const parameters = new Map();
  const lifecycle = {
    dbUrl: DB_URL, runPsqlImpl: runPsql, environment: "nonprod", operatorLabel: "seam",
    ssmClient: {
      async putParameter({ name, value }) { parameters.set(name, value); },
      async deleteParameter({ name }) {
        assert.ok(parameters.delete(name), "unexpected SSM deletion");
        return { deleted: true };
      },
    },
  };
  const issued = await createLifecycleCredential({ ...lifecycle, slug: "river" });
  assert.equal(issued.authenticated_actor, sql("SELECT session_user;"));
  assert.equal(issued.operator_label, "seam");
  assert.equal(sql(`SELECT secret_hash FROM atum.app_service_credentials WHERE id = '${issued.credential_id}';`),
    sha256Hex(parameters.get(issued.ssm_parameter_name)));
  const staged = "77770000-0000-4000-8000-000000000903";
  sql(`
    INSERT INTO atum.app_versions (id, app_id, version, runtime_kind, config_digest)
      VALUES ('${staged}', '${APP_ID}', 'seam-draft', 'internal', repeat('a',64));
    INSERT INTO atum.app_lifecycle_endpoints (app_id, app_version_id, issuer, audience, delivery_url, credential_id)
      VALUES ('${APP_ID}', '${staged}', 'https://platform.example', 'https://river.example',
        'https://river.example/lifecycle', '${issued.credential_id}');
  `);
  const revokeIssued = () => revokeLifecycleCredential({ ...lifecycle, credentialId: issued.credential_id });
  await assert.rejects(revokeIssued, /refused:credential_still_required:.*rollback_targets=1/);
  assert.equal(parameters.size, 1);
  sql(`UPDATE atum.app_versions SET status = 'retired' WHERE id = '${staged}';`);
  assert.equal((await revokeIssued()).already_revoked, false);
  assert.equal(parameters.size, 0);
  assert.equal(sql(`SELECT count(*) FROM atum.app_trust_events WHERE credential_id = '${issued.credential_id}'
    AND details->>'authenticated_actor' = session_user AND details->>'operator_label' = 'seam';`), "2");
  await assert.rejects(() => createLifecycleCredential({ ...lifecycle, slug: "seam-no-app" }), /refused:app_missing/);
  assert.equal(parameters.size, 0);
  console.log("NATIVE_LIFECYCLE_CREDENTIAL_OK");

  // =========================================================================
  // P1-3 NATIVE CASE: Unbound bot WITH an enrolled bot_api_apps row MUST NOT
  //                   be treated as manage-eligible (matches app_bot_catalog!)
  // =========================================================================
  const catalogBeforeBind = JSON.parse(sql(`SELECT atum.app_bot_catalog('${HUMAN_PRINCIPAL_ID}')::text;`));
  assert.equal(
    catalogBeforeBind.some((b) => b.slug === "river" && b.transport_mode === "bot_api"),
    true,
    "bound river bot with matching device must appear in app_bot_catalog",
  );
  assert.equal(
    catalogBeforeBind.some((b) => b.slug === "marsh"),
    false,
    "unbound marsh bot must be omitted by app_bot_catalog even with bot_api_apps row",
  );

  const rbMarshUnbound = runReadback({
    dbUrl: DB_URL,
    appId: MARSH_APP_ID,
    slug: "marsh",
    successorVersionId: MARSH_SUCC_ID,
  });
  assert.equal(rbMarshUnbound.observed.bot.exists, true);
  assert.equal(rbMarshUnbound.observed.bot.matrix_bound, false);
  assert.equal(rbMarshUnbound.observed.bot.device_generation_present, true);
  assert.equal(rbMarshUnbound.observed.bot.catalog_eligible, false);
  assert.equal(rbMarshUnbound.observed.bot.catalog_transport_mode, "none");
  assert.equal(rbMarshUnbound.observed.bot.transport_mode, "none");
  assert.equal(rbMarshUnbound.observed.bot.raw_bot_api_transport_mode, "bot_api");

  // Planner refuses surface.manage for unbound marsh despite bot_api_apps row
  assert.throws(
    () =>
      buildPromotionPlan({
        slug: "marsh",
        currentRegistration: MARSH_REG,
        candidateRegistration: MARSH_REG,
        readback: rbMarshUnbound,
        tag: "unbound",
        dateYyyymmdd: "20261213",
        successorVersionId: MARSH_SUCC_ID,
        launchMode: "v2",
        launchState: "enabled",
        launchRoutes: ["chat", "home", "account", "settings"],
        embed: true,
        noPanel: true,
        providerUnchanged: true,
        evidenceRecord: "docs/operations/promotions/marsh.md",
        sqlBodySha256: BODY_SHA,
      }),
    /manage_transport_unavailable/,
  );

  // Even a forged plan that bypasses buildPromotionPlan is refused in SQL body!
  const forgedMarshPlan = {
    profile: "atum.app-promotion-plan/1",
    kind: "successor",
    app: { id: MARSH_APP_ID, slug: "marsh" },
    outgoing: { version_id: MARSH_OUTGOING_ID, manifest_digest: MARSH_DIGEST },
    successor: {
      version_id: MARSH_SUCC_ID,
      manifest_digest: MARSH_DIGEST,
      label: `marsh-v1+registration.${MARSH_DIGEST.slice(0, 12)}+forged.20261213`,
      provider_build: {
        changed: false,
        config_digest: "e".repeat(64),
        evidence_digest: "f".repeat(64),
        evidence_record: "docs/operations/promotions/marsh.md",
      },
    },
    observed: rbMarshUnbound.observed,
    expected: {
      version: {
        id: MARSH_SUCC_ID,
        version: `marsh-v1+registration.${MARSH_DIGEST.slice(0, 12)}+forged.20261213`,
        runtime_kind: "remote",
        runtime_base_url: "https://marsh.example.com",
        protocol_version: 0,
        manifest_digest: MARSH_DIGEST,
        config_digest: "e".repeat(64),
        status: "approved",
        conformance_status: "passed",
        conformance_evidence_digest: "f".repeat(64),
      },
      return_uris: [],
      lifecycle: {
        issuer: "https://api.atumplatform.com",
        audience: "https://marsh.example.com",
        delivery_url: "https://marsh.example.com/api/atum/lifecycle",
        credential_id: MARSH_CRED_ID,
        accepted_profiles: ["atum.app-lifecycle/2"],
      },
      launch: {
        state: "enabled",
        profile: "atum.app-launch/2",
        path: "/atum/launch/panel",
        session_route_ids: ["chat", "home", "account", "settings"],
        audience: "https://marsh.example.com",
        embed: true,
      },
      network_origins: [],
      action_capabilities: [],
      panel: null,
      manage: { account_route_id: "account", settings_route_id: "settings" },
    },
    provider: {
      prior_unlink_max: 0,
      forward: { current_version_id: MARSH_SUCC_ID, prior_unlink_version_ids: [] },
      rollback: { current_version_id: MARSH_OUTGOING_ID, prior_unlink_version_ids: [] },
    },
    sql_body_sha256: BODY_SHA,
  };
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: forgedMarshPlan, expectTransition: "promote_insert", mode: "rollback" }),
    /refused:manage_transport_unavailable/,
  );

  // Bind matrix_user on marsh, then remove its device generation -> STILL omitted by app_bot_catalog & refused!
  sql(`
    UPDATE atum_private.app_bots
    SET issuer = 'https://mas.atum.test', mas_user = 'bot_marsh', matrix_user = '@marsh_bot:atum.test'
    WHERE app_id = '${MARSH_APP_ID}';
    DELETE FROM atum_private.app_bot_devices WHERE app_id = '${MARSH_APP_ID}';
  `);
  const catalogNoDevice = JSON.parse(sql(`SELECT atum.app_bot_catalog('${HUMAN_PRINCIPAL_ID}')::text;`));
  assert.equal(catalogNoDevice.some((b) => b.slug === "marsh"), false);
  const rbMarshNoDevice = runReadback({ dbUrl: DB_URL, appId: MARSH_APP_ID, slug: "marsh", successorVersionId: MARSH_SUCC_ID });
  assert.equal(rbMarshNoDevice.observed.bot.matrix_bound, true);
  assert.equal(rbMarshNoDevice.observed.bot.device_generation_present, false);
  assert.equal(rbMarshNoDevice.observed.bot.catalog_eligible, false);
  assert.equal(rbMarshNoDevice.observed.bot.catalog_transport_mode, "none");

  // Restore marsh device generation -> NOW in app_bot_catalog & both plan and SQL body succeed!
  sql(`INSERT INTO atum_private.app_bot_devices (app_id, generation, device_id) VALUES ('${MARSH_APP_ID}', 1, 'MARSHDEV1');`);
  const catalogBoundReady = JSON.parse(sql(`SELECT atum.app_bot_catalog('${HUMAN_PRINCIPAL_ID}')::text;`));
  assert.equal(catalogBoundReady.some((b) => b.slug === "marsh" && b.transport_mode === "bot_api"), true);
  const rbMarshReady = runReadback({ dbUrl: DB_URL, appId: MARSH_APP_ID, slug: "marsh", successorVersionId: MARSH_SUCC_ID });
  assert.equal(rbMarshReady.observed.bot.catalog_eligible, true);
  assert.equal(rbMarshReady.observed.bot.catalog_transport_mode, "bot_api");
  const { plan: marshReadyPlan } = buildPromotionPlan({
    slug: "marsh",
    currentRegistration: MARSH_REG,
    candidateRegistration: MARSH_REG,
    readback: rbMarshReady,
    tag: "bound",
    dateYyyymmdd: "20261213",
    successorVersionId: MARSH_SUCC_ID,
    launchMode: "v2",
    launchState: "enabled",
    launchRoutes: ["chat", "home", "account", "settings"],
    embed: true,
    noPanel: true,
    providerUnchanged: true,
    evidenceRecord: "docs/operations/promotions/marsh.md",
    sqlBodySha256: BODY_SHA,
  });
  const marshRehearse = runBoundSql({ dbUrl: DB_URL, plan: marshReadyPlan, expectTransition: "promote_insert", mode: "rollback" });
  assert.equal(marshRehearse.result.transition, "promote_insert");
  console.log("P1_3_UNBOUND_BOT_CATALOG_ELIGIBILITY_OK");

  // =========================================================================
  // ROW 1 & ROW 3: State machine (P-1 -> P-2 -> R-1 -> R-2 -> P-3 -> R-3)
  //                + window_bot_state + all 4 rehearsal rollback proofs
  // =========================================================================
  const rbInitial = runReadback({ dbUrl: DB_URL, appId: APP_ID, slug: "river", successorVersionId: SUCCESSOR_ID });
  assert.equal(rbInitial.found, true);
  // Legacy successor receipts hash precisely these four fields as PostgreSQL jsonb text.
  assert.equal(Object.hasOwn(rbInitial, "first_context"), false);
  const { found, fingerprint, ...projection } = rbInitial;
  assert.deepEqual(Object.keys(projection).sort(), ["census", "observed", "panel_status", "successor_state"]);
  const legacyDigest = runPsql({
    dbUrl: DB_URL,
    args: ["-X", "-qAt", "-v", "ON_ERROR_STOP=1", "-v", `projection=${JSON.stringify(projection)}`],
    input: "SELECT encode(sha256(convert_to(:'projection'::jsonb::text, 'UTF8')), 'hex');",
  }).trim();
  assert.equal(fingerprint.projection_sha256, legacyDigest);
  console.log("SUCCESSOR_READBACK_LEGACY_FINGERPRINT_OK");
  assert.equal(rbInitial.panel_status.status, "ok");
  assert.equal(rbInitial.successor_state.row_state, "absent");

  const { plan: riverPlan } = buildPromotionPlan({
    slug: "river",
    currentRegistration: RIVER_REG_V1,
    candidateRegistration: RIVER_REG_V2,
    readback: rbInitial,
    tag: "guide",
    dateYyyymmdd: "20261213",
    successorVersionId: SUCCESSOR_ID,
    launchMode: "v2",
    launchState: "enabled",
    launchRoutes: ["chat", "home", "guide"],
    embed: true,
    providerChanged: true,
    configSha: "e".repeat(64),
    evidenceSha: "f".repeat(64),
    evidenceRecord: "docs/operations/promotions/river-guide.evidence.md",
    priorUnlinkForward: [OUTGOING_ID],
    priorUnlinkRollback: [SUCCESSOR_ID],
    priorUnlinkMax: 2,
    windowBotState: "paused",
    sqlBodySha256: BODY_SHA,
  });

  // Bot is still 'active' -> window_bot_state='paused' enforces context_drift!
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_insert", mode: "rollback" }),
    /refused:context_drift/,
  );

  // Pause bot to match window_bot_state='paused'
  sql(`UPDATE atum_private.app_bots SET state = 'paused' WHERE app_id = '${APP_ID}';`);
  const rbPreRehearse = runReadback({ dbUrl: DB_URL, appId: APP_ID, slug: "river", successorVersionId: SUCCESSOR_ID });

  // Row 3: All 4 rollback proofs on P-1 rehearsal
  const rehearseP1 = runBoundSql({
    dbUrl: DB_URL,
    plan: riverPlan,
    expectTransition: "promote_insert",
    mode: "rollback",
  });
  assert.equal(verifyRehearsalTextIsRollbackOnly(rehearseP1.renderedSql), true);
  assert.equal(rehearseP1.finalTag, "ROLLBACK");
  assert.equal(rehearseP1.result.transition, "promote_insert");
  assert.equal(rehearseP1.result.written, true);
  const rbPostRehearse = runReadback({ dbUrl: DB_URL, appId: APP_ID, slug: "river", successorVersionId: SUCCESSOR_ID });
  assert.deepEqual(rbPostRehearse.fingerprint, rbPreRehearse.fingerprint);
  assert.equal(rbPostRehearse.successor_state.row_state, "absent");
  console.log("ROW_3_REHEARSAL_4_PROOFS_OK");

  // P1-1 SQL digest equality: forged plan with mismatched successor.manifest_digest vs expected.version.manifest_digest
  // MUST be refused by app-promote-body.sql itself (even bypassing CLI JS checks)!
  const mismatchedDigestPlan = {
    ...riverPlan,
    expected: {
      ...riverPlan.expected,
      version: { ...riverPlan.expected.version, manifest_digest: "9".repeat(64) },
    },
  };
  assert.throws(
    () =>
      runPsql({
        dbUrl: DB_URL,
        args: [
          "-X",
          "-v",
          "ON_ERROR_STOP=1",
          "-v",
          `plan_json=${JSON.stringify(mismatchedDigestPlan)}`,
          "-v",
          "expect_transition=promote_insert",
          ...registryExecutionVariables({ planSha256: sha256Hex(JSON.stringify(mismatchedDigestPlan)) })
            .flatMap((variable) => ["-v", variable]),
        ],
        input: renderBoundExecutionSql({ bodySql: readFileSync(DEFAULT_SQL_BODY_PATH, "utf8"), mode: "rollback" }),
      }),
    /refused:plan_digest_mismatch/,
  );
  console.log("P1_1_SQL_DIGEST_EQUALITY_OK");

  // P0 + P1-2: Plan-specific local PG17 sequence seeded from riverPlan.observed inside an ephemeral DB
  // Prove that:
  //   (1) target-colliding or non-loopback `--local-db-url` is refused BEFORE any SQL executes;
  //   (2) passing `--local-db-url` pointing to TEMPLATE_DB_URL clones into a fresh ephemeral DB,
  //       leaves TEMPLATE_DB_URL 100% untouched (canary row intact!), and drops the ephemeral DB afterward!
  const riverPlanJson = `${JSON.stringify(riverPlan, null, 2)}\n`;
  const riverPlanSha = sha256Hex(riverPlanJson);

  await assert.rejects(
    () =>
      runPlanSpecificLocalSequence({
        plan: riverPlan,
        planSha256: riverPlanSha,
        bodySqlPath: DEFAULT_SQL_BODY_PATH,
        localDbUrl: DB_URL,
        targetDbUrl: DB_URL,
      }),
    /local_rehearsal_target_collision/,
  );
  await assert.rejects(
    () =>
      runPlanSpecificLocalSequence({
        plan: riverPlan,
        planSha256: riverPlanSha,
        bodySqlPath: DEFAULT_SQL_BODY_PATH,
        localDbUrl: "postgresql://postgres@db.fixtureprojectref000.supabase.co:5432/postgres",
        targetDbUrl: DB_URL,
      }),
    /local_rehearsal_non_loopback/,
  );

  const canaryAppId = "99990000-0000-4000-8000-000000000999";
  runPsql({
    dbUrl: TEMPLATE_DB_URL,
    args: ["-X", "-q", "-v", "ON_ERROR_STOP=1"],
    input: `
      INSERT INTO atum.apps (id, slug, display_name, verification_tier, status, disabled_reason, launch_policy)
      VALUES ('${canaryAppId}', 'template-canary-untouched', 'Template Canary', 'verified', 'disabled', 'p0_canary', 'disabled')
      ON CONFLICT (id) DO NOTHING;
    `,
  });
  const templateCountBefore = runPsql({
    dbUrl: TEMPLATE_DB_URL,
    args: ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1"],
    input: `SELECT count(*)::text FROM atum.apps WHERE id = '${canaryAppId}';`,
  }).trim();
  assert.equal(templateCountBefore, "1");

  const localSeqResult = await runPlanSpecificLocalSequence({
    plan: riverPlan,
    planSha256: riverPlanSha,
    bodySqlPath: DEFAULT_SQL_BODY_PATH,
    localDbUrl: TEMPLATE_DB_URL,
    targetDbUrl: DB_URL,
    registryDocuments: SEAM_DOCUMENTS,
  });
  assert.equal(localSeqResult.passed, true);
  assert.equal(localSeqResult.plan_sha256, riverPlanSha);
  assert.equal(localSeqResult.seeded_from_observed, true);
  assert.equal(localSeqResult.template_untouched, true);
  assert.match(localSeqResult.ephemeral_database, /^atum_rehearse_[0-9a-f]{16}$/u);
  assert.equal(localSeqResult.reapply_byte_identical, true);
  assert.deepEqual(localSeqResult.transitions, [
    "promote_insert",
    "already_promoted",
    "rollback_repin",
    "already_rolled_back",
    "promote_repin",
  ]);

  // Verify TEMPLATE_DB_URL is 100% untouched (zero rows truncated/modified)
  const templateCountAfter = runPsql({
    dbUrl: TEMPLATE_DB_URL,
    args: ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1"],
    input: `SELECT count(*)::text FROM atum.apps WHERE id = '${canaryAppId}';`,
  }).trim();
  assert.equal(templateCountAfter, "1", "template DB canary row MUST remain 100% untouched after rehearsal");

  // Verify ephemeral rehearsal DB was dropped in finally!
  const ephemeralStillExists = sql(
    `SELECT count(*)::text FROM pg_database WHERE datname = '${localSeqResult.ephemeral_database}';`,
  );
  assert.equal(ephemeralStillExists, "0", "ephemeral rehearsal DB MUST be dropped in finally");
  console.log("P0_EPHEMERAL_REHEARSAL_DB_ISOLATION_OK");

  // P1-2: CLI `apply` refuses rehearsal receipts omitting local_sequence or rollback_tree_check BEFORE mutating DB!
  const gateTmp = mkdtempSync(join(tmpdir(), "atum-promote-p12-gate-"));
  try {
    const gatePlanFile = join(gateTmp, "river.plan.json");
    const gateReceiptFile = join(gateTmp, "river.receipt.json");
    const incompleteRehearsalFile = join(gateTmp, "incomplete.rehearsal.json");
    writeFileSync(gatePlanFile, riverPlanJson);
    const baseRehearsal = {
      profile: REHEARSAL_PROFILE,
      plan_sha256: riverPlanSha,
      sql_body_sha256: BODY_SHA,
      op: "promote",
      transition: "promote_insert",
      rehearsed_at: new Date().toISOString(),
      pre_state_fingerprint: rbPreRehearse.fingerprint,
      rollback_proof: {
        rendered_ends_in_rollback_no_commit: true,
        final_command_tag: "ROLLBACK",
        fresh_connection_fingerprint_equal: true,
        successor_absent_on_insert: true,
      },
    };
    writeFileSync(incompleteRehearsalFile, JSON.stringify(baseRehearsal, null, 2));
    const missingSeqRun = spawnSync(
      process.execPath,
      [
        "--conditions=react-server",
        "--experimental-strip-types",
        resolve(REPO_ROOT, "scripts/app-promote.mjs"),
        "apply",
        gatePlanFile,
        "--confirm",
        `river@${RIVER_DIGEST_V2.slice(0, 12)}`,
        "--db-url",
        DB_URL,
        "--rehearsal",
        incompleteRehearsalFile,
        "--receipt",
        gateReceiptFile,
      ],
      { cwd: REPO_ROOT, encoding: "utf8" },
    );
    assert.notEqual(missingSeqRun.status, 0);
    assert.match(missingSeqRun.stderr, /rehearsal_local_sequence_missing/);

    // With local_sequence present but rollback_tree_check omitted -> still refused!
    writeFileSync(
      incompleteRehearsalFile,
      JSON.stringify({ ...baseRehearsal, local_sequence: localSeqResult }, null, 2),
    );
    const missingTreeRun = spawnSync(
      process.execPath,
      [
        "--conditions=react-server",
        "--experimental-strip-types",
        resolve(REPO_ROOT, "scripts/app-promote.mjs"),
        "apply",
        gatePlanFile,
        "--confirm",
        `river@${RIVER_DIGEST_V2.slice(0, 12)}`,
        "--db-url",
        DB_URL,
        "--rehearsal",
        incompleteRehearsalFile,
        "--receipt",
        gateReceiptFile,
      ],
      { cwd: REPO_ROOT, encoding: "utf8" },
    );
    assert.notEqual(missingTreeRun.status, 0);
    assert.match(missingTreeRun.stderr, /rehearsal_rollback_tree_missing/);
    // Confirm DB was untouched!
    assert.equal(
      runReadback({ dbUrl: DB_URL, appId: APP_ID, slug: "river", successorVersionId: SUCCESSOR_ID }).successor_state.row_state,
      "absent",
    );
  } finally {
    rmSync(gateTmp, { recursive: true, force: true });
  }
  console.log("P1_2_PLAN_SPECIFIC_REHEARSAL_AND_APPLY_GATE_OK");

  // P-1 promote_insert (also proves retry after prior rolled-back/failed attempt!)
  const p1 = runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_insert", mode: "commit" });
  assert.equal(p1.finalTag, "COMMIT");
  assert.equal(p1.result.transition, "promote_insert");
  assert.equal(p1.result.written, true);
  assert.equal(p1.result.active_version_id, SUCCESSOR_ID);
  assert.equal(p1.result.panel_status, "ok");
  assert.match(String(p1.result.activation_event_id ?? ""), /^[0-9a-f-]{36}$/u);
  assert.ok(Number.isInteger(p1.result.activation_seq) && p1.result.activation_seq >= 2);
  const snapAfterP1 = snapshotSuccessorDeclarations(SUCCESSOR_ID);

  // P-2 already_promoted (same stable DB transition identity as P-1!)
  const p2 = runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "already_promoted", mode: "commit" });
  assert.equal(p2.result.transition, "already_promoted");
  assert.equal(p2.result.written, false);
  assert.equal(p2.result.activation_event_id, p1.result.activation_event_id);
  assert.equal(p2.result.activation_seq, p1.result.activation_seq);
  assert.equal(snapshotSuccessorDeclarations(SUCCESSOR_ID), snapAfterP1);

  // R-1 rollback_repin (new DB activation event & +1 activation_seq!)
  const rehearseR1 = runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "rollback_repin", mode: "rollback" });
  assert.equal(rehearseR1.finalTag, "ROLLBACK");
  const r1 = runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "rollback_repin", mode: "commit" });
  assert.equal(r1.result.transition, "rollback_repin");
  assert.equal(r1.result.written, true);
  assert.equal(r1.result.active_version_id, OUTGOING_ID);
  assert.notEqual(r1.result.activation_event_id, p1.result.activation_event_id);
  assert.equal(r1.result.activation_seq, p1.result.activation_seq + 1);
  assert.equal(
    sql(`SELECT enabled::text FROM atum.app_lifecycle_endpoints WHERE app_version_id = '${SUCCESSOR_ID}';`),
    "true",
  );

  // R-2 already_rolled_back (same stable DB transition identity as R-1!)
  const r2 = runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "already_rolled_back", mode: "commit" });
  assert.equal(r2.result.transition, "already_rolled_back");
  assert.equal(r2.result.written, false);
  assert.equal(r2.result.activation_event_id, r1.result.activation_event_id);
  assert.equal(r2.result.activation_seq, r1.result.activation_seq);

  // P-3 promote_repin: byte-identical successor row & all 6 declarations, same first_activated_at, NEW activation_event_id!
  const p3 = runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "commit" });
  assert.equal(p3.result.transition, "promote_repin");
  assert.equal(p3.result.written, true);
  assert.equal(p3.result.active_version_id, SUCCESSOR_ID);
  assert.notEqual(p3.result.activation_event_id, p1.result.activation_event_id);
  assert.equal(p3.result.activation_seq, r1.result.activation_seq + 1);
  assert.equal(snapshotSuccessorDeclarations(SUCCESSOR_ID), snapAfterP1);

  // R-3 not_applied on a never-inserted plan
  runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "rollback_repin", mode: "commit" });
  const { plan: neverPlan } = buildPromotionPlan({
    slug: "river",
    currentRegistration: RIVER_REG_V1,
    candidateRegistration: RIVER_REG_V2,
    readback: rbInitial,
    tag: "never",
    dateYyyymmdd: "20261213",
    successorVersionId: NEVER_VER_ID,
    providerUnchanged: true,
    evidenceRecord: "docs/operations/promotions/never.md",
    windowBotState: "paused",
    sqlBodySha256: BODY_SHA,
  });
  const r3 = runBoundSql({ dbUrl: DB_URL, plan: neverPlan, expectTransition: "not_applied", mode: "commit" });
  assert.equal(r3.result.transition, "not_applied");
  assert.equal(r3.result.written, false);
  console.log("ROW_1_STATE_MACHINE_P1_P2_R1_R2_P3_R3_OK");

  // =========================================================================
  // ROW 2: Failure, drift, closed refusal reasons & CLI lost-ack recovery
  // =========================================================================
  const fpBeforeRefusals = runReadback({ dbUrl: DB_URL, appId: APP_ID, slug: "river", successorVersionId: SUCCESSOR_ID }).fingerprint;

  // transition_changed
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_insert", mode: "rollback" }),
    /refused:transition_changed/,
  );
  assert.deepEqual(
    runReadback({ dbUrl: DB_URL, appId: APP_ID, slug: "river", successorVersionId: SUCCESSOR_ID }).fingerprint,
    fpBeforeRefusals,
  );

  // third_pin
  sql(`
    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${THIRD_VER_ID}', '${APP_ID}', 'river-v1+registration.${RIVER_DIGEST_V1.slice(0, 12)}+third.20261213',
      'remote', 'https://river.example.com', 0,
      '${RIVER_DIGEST_V1}', '${"a".repeat(64)}', 'approved', 'passed', '${"b".repeat(64)}'
    );
    UPDATE atum.apps SET active_version_id = '${THIRD_VER_ID}' WHERE id = '${APP_ID}';
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:third_pin/,
  );
  sql(`UPDATE atum.apps SET active_version_id = '${OUTGOING_ID}' WHERE id = '${APP_ID}';`);

  // successor_unactivated
  const { plan: unactPlan } = buildPromotionPlan({
    slug: "river",
    currentRegistration: RIVER_REG_V1,
    candidateRegistration: RIVER_REG_V2,
    readback: rbInitial,
    tag: "unact",
    dateYyyymmdd: "20261213",
    successorVersionId: UNACTIVATED_VER_ID,
    providerUnchanged: true,
    evidenceRecord: "docs/operations/promotions/unact.md",
    windowBotState: "paused",
    sqlBodySha256: BODY_SHA,
  });
  sql(`
    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${UNACTIVATED_VER_ID}', '${APP_ID}', '${unactPlan.successor.label}',
      'remote', 'https://river.example.com', 0,
      '${RIVER_DIGEST_V2}', '${"a".repeat(64)}', 'approved', 'passed', '${"b".repeat(64)}'
    );
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: unactPlan, expectTransition: "promote_insert", mode: "rollback" }),
    /refused:successor_unactivated/,
  );

  // successor_divergent
  sql(`INSERT INTO atum.app_claim_return_uris (app_id, app_version_id, return_uri) VALUES ('${APP_ID}', '${SUCCESSOR_ID}', 'https://river.example.com/extra');`);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:successor_divergent/,
  );
  sql(`DELETE FROM atum.app_claim_return_uris WHERE app_version_id = '${SUCCESSOR_ID}' AND return_uri = 'https://river.example.com/extra';`);

  // outgoing_drift
  sql(`INSERT INTO atum.app_claim_return_uris (app_id, app_version_id, return_uri) VALUES ('${APP_ID}', '${OUTGOING_ID}', 'https://river.example.com/drift');`);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:outgoing_drift/,
  );
  sql(`DELETE FROM atum.app_claim_return_uris WHERE app_version_id = '${OUTGOING_ID}' AND return_uri = 'https://river.example.com/drift';`);

  // context_drift (other app pin changed)
  sql(`UPDATE atum.apps SET status = 'disabled', disabled_reason = 'drift_test', active_version_id = NULL WHERE id = '${CREEK_APP_ID}';`);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:context_drift/,
  );
  sql(`UPDATE atum.apps SET status = 'active', active_version_id = '${CREEK_OUTGOING_ID}' WHERE id = '${CREEK_APP_ID}';`);

  // Lost-ack CLI recovery + P1-1 postcommit catalog verification:
  // commit P-3 with no receipt, then exercise CLI `apply` with omitted catalog, failing catalog, and verified catalog!
  const runCliAsync = (cliArgs, extraEnv = {}) =>
    new Promise((resolveRun, rejectRun) => {
      const child = spawn(
        process.execPath,
        [
          "--conditions=react-server",
          "--experimental-strip-types",
          resolve(REPO_ROOT, "scripts/app-promote.mjs"),
          ...cliArgs,
        ],
        { cwd: REPO_ROOT, env: { ...process.env, ...extraEnv }, stdio: ["ignore", "pipe", "pipe"] },
      );
      let stdout = "";
      let stderr = "";
      child.stdout.on("data", (d) => {
        stdout += String(d);
      });
      child.stderr.on("data", (d) => {
        stderr += String(d);
      });
      child.on("error", rejectRun);
      child.on("close", (status) => resolveRun({ status, stdout, stderr }));
    });

  runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "commit" });
  const cliTmp = mkdtempSync(join(tmpdir(), "atum-promote-cli-seam-"));
  let catalogMode = "omitted_app";
  const catalogServer = createHttpServer((req, res) => {
    if (req.headers.authorization !== "Bearer seam-test-token") {
      res.writeHead(401, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "unauthorized" }));
      return;
    }
    res.writeHead(200, { "Content-Type": "application/json" });
    if (catalogMode === "omitted_app") {
      res.end(JSON.stringify({ apps: [] }));
    } else {
      res.end(
        JSON.stringify({
          apps: [
            {
              app: "river",
              app_id: APP_ID,
              app_version_id: SUCCESSOR_ID,
              manifest_digest: RIVER_DIGEST_V2,
              availability: "available",
            },
          ],
        }),
      );
    }
  });
  await new Promise((resolveListen) => catalogServer.listen(0, "127.0.0.1", resolveListen));
  const catalogPort = catalogServer.address().port;
  const catalogUrl = `http://127.0.0.1:${catalogPort}/api/desktop/v1/apps`;
  try {
    const planFile = join(cliTmp, "river-guide-20261213.plan.json");
    writeFileSync(planFile, `${JSON.stringify(riverPlan, null, 2)}\n`);

    // 1. Omitted --catalog-url -> exits non-zero & records pending_verification (never full live success!)
    const pendingReceiptFile = join(cliTmp, "pending.receipt.json");
    const omittedRun = await runCliAsync([
      "apply",
      planFile,
      "--confirm",
      `river@${RIVER_DIGEST_V2.slice(0, 12)}`,
      "--db-url",
      DB_URL,
      "--receipt",
      pendingReceiptFile,
    ]);
    assert.notEqual(omittedRun.status, 0, "apply without catalog verification must exit non-zero");
    const omittedParsed = JSON.parse(omittedRun.stdout);
    assert.equal(omittedParsed.ok, false);
    assert.equal(omittedParsed.live_verified, false);
    assert.equal(omittedParsed.entry.postcommit_catalog.status, "pending_verification");

    // 2a. Mismatched --catalog-url origin (default Shell domain api.atumplatform.com vs localhost) -> REFUSED!
    const mismatchOriginRun = await runCliAsync(
      [
        "apply",
        planFile,
        "--confirm",
        `river@${RIVER_DIGEST_V2.slice(0, 12)}`,
        "--db-url",
        DB_URL,
        "--receipt",
        join(cliTmp, "mismatch-origin.receipt.json"),
        "--catalog-url",
        catalogUrl,
      ],
      { ATUM_CATALOG_AUTH_TOKEN: "seam-test-token" },
    );
    assert.notEqual(mismatchOriginRun.status, 0, "mismatched --catalog-url origin must be refused");
    assert.match(mismatchOriginRun.stderr, /catalog_url_origin_mismatch/);

    // 2b. Live catalog omits app (e.g. fingerprint_mismatch) -> exits non-zero & records failed!
    const failedReceiptFile = join(cliTmp, "failed.receipt.json");
    const failedRun = await runCliAsync(
      [
        "apply",
        planFile,
        "--confirm",
        `river@${RIVER_DIGEST_V2.slice(0, 12)}`,
        "--db-url",
        DB_URL,
        "--receipt",
        failedReceiptFile,
        "--shell-domain",
        `http://127.0.0.1:${catalogPort}`,
        "--catalog-url",
        catalogUrl,
      ],
      { ATUM_CATALOG_AUTH_TOKEN: "seam-test-token" },
    );
    assert.notEqual(failedRun.status, 0, "apply with omitted app in catalog must exit non-zero");
    const failedParsed = JSON.parse(failedRun.stdout);
    assert.equal(failedParsed.ok, false);
    assert.equal(failedParsed.entry.postcommit_catalog.status, "failed");
    assert.equal(failedParsed.entry.postcommit_catalog.reason, "catalog_app_omitted");

    // 3. Live catalog serves matching promoted version & digest -> exits 0, live_verified=true, recovered=true!
    catalogMode = "verified";
    const verifiedReceiptFile = join(cliTmp, "verified.receipt.json");
    const verifiedRun = await runCliAsync(
      [
        "apply",
        planFile,
        "--confirm",
        `river@${RIVER_DIGEST_V2.slice(0, 12)}`,
        "--db-url",
        DB_URL,
        "--receipt",
        verifiedReceiptFile,
        "--shell-domain",
        `http://127.0.0.1:${catalogPort}`,
        "--catalog-url",
        catalogUrl,
      ],
      { ATUM_CATALOG_AUTH_TOKEN: "seam-test-token" },
    );
    assert.equal(verifiedRun.status, 0, `expected exit 0, stderr=${verifiedRun.stderr}`);
    const parsedCli = JSON.parse(verifiedRun.stdout);
    assert.equal(parsedCli.ok, true);
    assert.equal(parsedCli.live_verified, true);
    assert.equal(parsedCli.entry.transition, "already_promoted");
    assert.equal(parsedCli.entry.written, false);
    assert.equal(parsedCli.entry.recovered, true);
    assert.match(String(parsedCli.entry.db_transition_id ?? ""), /^[0-9a-f]{64}$/u);
    assert.equal(parsedCli.entry.postcommit_catalog.status, "verified");
    assert.equal(parsedCli.entry.postcommit_catalog.observed_version_id, SUCCESSOR_ID);
  } finally {
    await new Promise((resolveClose) => catalogServer.close(resolveClose));
    rmSync(cliTmp, { recursive: true, force: true });
  }
  runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "rollback_repin", mode: "commit" });
  console.log("ROW_2_FAILURE_DRIFT_AND_LOST_ACK_OK");

  // =========================================================================
  // ROW 5: Drain D4 — 4-case 0309 turn predicate + app_bot_turns_unresolved parity
  //        + cross-app isolation
  // =========================================================================
  const turnBase = (id, appId, eventId, state, resCol = "NULL", resAt = "NULL") => `
    INSERT INTO atum_private.app_bot_turns (
      id, app_id, room_id, event_id, request_hash, event_at,
      sender_matrix_user, sender_device, sender_principal, payer_principal,
      room_kind, invocation_kind, profile, state, reconciliation_resolution, reconciliation_resolved_at
    ) VALUES (
      '${id}', '${appId}', '!room:test', '${eventId}', '${"5".repeat(64)}', clock_timestamp(),
      '@user:test', 'DEV1', '${HUMAN_PRINCIPAL_ID}', '${HUMAN_PRINCIPAL_ID}',
      'direct', 'direct', 'atum.turn-memory/1', '${state}', ${resCol}, ${resAt}
    );
  `;
  const tDispatch = "77770000-0000-4000-8000-000000000601";
  const tAnswered = "77770000-0000-4000-8000-000000000602";
  const tReconcilUnres = "77770000-0000-4000-8000-000000000603";
  const tReconcilResolved = "77770000-0000-4000-8000-000000000604";
  const tOtherApp = "77770000-0000-4000-8000-000000000605";

  // 1. dispatching blocks
  sql(turnBase(tDispatch, APP_ID, "$ev-dispatch", "dispatching"));
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:drain_d4/,
  );
  sql(`DELETE FROM atum_private.app_bot_turns WHERE id = '${tDispatch}';`);

  // 2. answered blocks
  sql(turnBase(tAnswered, APP_ID, "$ev-answered", "answered"));
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:drain_d4/,
  );
  sql(`DELETE FROM atum_private.app_bot_turns WHERE id = '${tAnswered}';`);

  // 3. reconciling with NULL resolution blocks AND matches atum.app_bot_turns_unresolved()
  sql(turnBase(tReconcilUnres, APP_ID, "$ev-rec-unres", "reconciling"));
  const unresolvedFromRpc = JSON.parse(sql(`SELECT atum.app_bot_turns_unresolved()::text;`));
  assert.equal(
    unresolvedFromRpc.some((row) => row.turn_id === tReconcilUnres || row.id === tReconcilUnres),
    true,
    "atum.app_bot_turns_unresolved() must include the unresolved reconciling turn",
  );
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:drain_d4/,
  );
  sql(`DELETE FROM atum_private.app_bot_turns WHERE id = '${tReconcilUnres}';`);

  // 4. reconciling with 'not_charged' + unresolved turn on OTHER_APP_ID do NOT block,
  //    and the 'not_charged' row stays byte-identical after commit!
  sql(turnBase(tReconcilResolved, APP_ID, "$ev-rec-resolved", "reconciling", "'not_charged'", "clock_timestamp()"));
  sql(turnBase(tOtherApp, OTHER_APP_ID, "$ev-other-app", "reconciling"));
  const resolvedBefore = sql(`SELECT row_to_json(t)::text FROM atum_private.app_bot_turns t WHERE t.id = '${tReconcilResolved}';`);
  const d4Pass = runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "commit" });
  assert.equal(d4Pass.result.transition, "promote_repin");
  const resolvedAfter = sql(`SELECT row_to_json(t)::text FROM atum_private.app_bot_turns t WHERE t.id = '${tReconcilResolved}';`);
  assert.equal(resolvedAfter, resolvedBefore, "not_charged turn row must stay byte-identical");
  runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "rollback_repin", mode: "commit" });
  sql(`DELETE FROM atum_private.app_bot_turns WHERE id IN ('${tReconcilResolved}', '${tOtherApp}');`);
  console.log("ROW_5_DRAIN_D4_4_CASE_AND_CROSS_APP_OK");

  // =========================================================================
  // ROW 6: Other drains D1 (claims), D2 (live callbacks vs dead letters),
  //        D3 (addressed, specialist, private_advisory turn jobs)
  // =========================================================================
  const { aliceId: userId, bobId: jobUserId } = getSeededUsers();
  const { convId, msgId } = ensureConversationAndMessage(jobUserId);
  const subjId = "77770000-0000-4000-8000-000000000501";
  const instId = "77770000-0000-4000-8000-000000000502";
  const linkId = "77770000-0000-4000-8000-000000000503";
  const claimPendingId = "77770000-0000-4000-8000-000000000504";
  const claimExpiredId = "77770000-0000-4000-8000-000000000505";
  const claimOutboxId = "77770000-0000-4000-8000-000000000506";
  const idEvt1 = "77770000-0000-4000-8000-000000000507";
  const idEvt2 = "77770000-0000-4000-8000-000000000508";
  const idEvt3 = "77770000-0000-4000-8000-000000000509";
  const outboxLiveId = "77770000-0000-4000-8000-000000000510";
  const outboxDeadNonRequeueId = "77770000-0000-4000-8000-000000000511";
  const outboxRequeueRedeemId = "77770000-0000-4000-8000-000000000512";
  const outboxRequeueUnlinkId = "77770000-0000-4000-8000-000000000513";
  const subjectToken = `ps_${"a".repeat(43)}`;
  const extRefHash = "b".repeat(43);

  // D1: unexpired pending claim blocks; expired pending claim does NOT block
  sql(`
    INSERT INTO atum.app_claims (
      id, app_id, app_version_id, external_account_ref, token_hash, return_uri, request_digest, status, expires_at
    ) VALUES (
      '${claimPendingId}', '${APP_ID}', '${OUTGOING_ID}', '${extRefHash}',
      '${"6".repeat(64)}', 'https://river.example.com/atum/return', '${"7".repeat(64)}',
      'pending', clock_timestamp() + interval '10 minutes'
    );
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:drain_d1/,
  );
  sql(`
    DELETE FROM atum.app_claims WHERE id = '${claimPendingId}';
    INSERT INTO atum.app_claims (
      id, app_id, app_version_id, external_account_ref, token_hash, return_uri, request_digest, status, expires_at
    ) VALUES (
      '${claimExpiredId}', '${APP_ID}', '${OUTGOING_ID}', '${extRefHash}',
      '${"8".repeat(64)}', 'https://river.example.com/atum/return', '${"7".repeat(64)}',
      'pending', clock_timestamp() - interval '10 minutes'
    );
  `);
  assert.equal(
    runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }).result.transition,
    "promote_repin",
  );
  sql(`DELETE FROM atum.app_claims WHERE id = '${claimExpiredId}';`);

  // D2 & D5: live callback blocks; non-requeueable dead letter does NOT block
  const histLinkId = "77770000-0000-4000-8000-000000000599";
  sql(`
    INSERT INTO atum.app_subjects (id, app_id, user_id, subject_token)
    VALUES ('${subjId}', '${APP_ID}', '${userId}', '${subjectToken}');
    INSERT INTO atum.app_installations (id, app_id, user_id, subject_id, status, link_epoch)
    VALUES ('${instId}', '${APP_ID}', '${userId}', '${subjId}', 'active', 1);
    INSERT INTO atum.app_account_links (
      id, app_id, installation_id, subject_id, established_app_version_id,
      external_account_ref, link_origin, authority_state, linked_at, unlinked_at
    ) VALUES (
      '${histLinkId}', '${APP_ID}', '${instId}', '${subjId}', '${OUTGOING_ID}',
      '${extRefHash}', 'explicit', 'unlinked', clock_timestamp() - interval '1 minute', clock_timestamp()
    );
    INSERT INTO atum.app_claims (
      id, app_id, app_version_id, external_account_ref, token_hash, return_uri, request_digest,
      status, expires_at, redeemed_user_id, installation_id, link_id, pairwise_subject, redeemed_at
    ) VALUES (
      '${claimOutboxId}', '${APP_ID}', '${OUTGOING_ID}', '${extRefHash}',
      '${"a".repeat(63)}1', 'https://river.example.com/atum/return', '${"7".repeat(64)}',
      'redeemed', clock_timestamp() + interval '5 minutes', '${userId}', '${instId}', '${histLinkId}',
      '${subjectToken}', clock_timestamp()
    );
    INSERT INTO atum.app_identity_events (id, app_id, app_version_id, user_id, subject_id, installation_id, link_id, event_type, idempotency_key)
    VALUES
      ('${idEvt1}', '${APP_ID}', '${OUTGOING_ID}', '${userId}', '${subjId}', '${instId}', '${histLinkId}', 'link_activated', 'claim:${claimOutboxId}'),
      ('${idEvt2}', '${APP_ID}', '${OUTGOING_ID}', '${userId}', '${subjId}', '${instId}', '${histLinkId}', 'link_unlinked', 'seam-evt-2'),
      ('${idEvt3}', '${APP_ID}', '${OUTGOING_ID}', '${userId}', '${subjId}', '${instId}', '${histLinkId}', 'link_unlinked', 'seam-evt-3');
    INSERT INTO atum.app_claim_lifecycle_outbox (
      id, claim_id, app_id, app_version_id, installation_id, identity_event_id,
      event_type, payload, delivered_at, dead_lettered_at
    ) VALUES (
      '${outboxLiveId}', '${claimOutboxId}', '${APP_ID}', '${OUTGOING_ID}', '${instId}', '${idEvt1}',
      'claim.redeemed',
      jsonb_build_object(
        'claim_id', '${claimOutboxId}',
        'installation_id', '${instId}',
        'pairwise_subject', '${subjectToken}',
        'external_account_ref_hash', '${extRefHash}'
      ),
      NULL, NULL
    );
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:drain_d2/,
  );
  await assert.rejects(() => revokeLifecycleCredential({ ...lifecycle, credentialId: CRED_ID }),
    /refused:credential_still_required:.*undelivered_or_requeueable_envelopes=1/);
  // Turn into non-requeueable dead letter (`last_error_code = 'http_500'`) -> does NOT block!
  sql(`
    UPDATE atum.app_claim_lifecycle_outbox
    SET dead_lettered_at = clock_timestamp(), last_error_code = 'http_500'
    WHERE id = '${outboxLiveId}';
  `);
  assert.equal(
    runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }).result.transition,
    "promote_repin",
  );
  sql(`DELETE FROM atum.app_claim_lifecycle_outbox WHERE id = '${outboxLiveId}';`);

  // D3: all three job queues block
  const specJobId = "77770000-0000-4000-8000-000000000701";
  const addrJobId = "77770000-0000-4000-8000-000000000702";
  const roundId = "77770000-0000-4000-8000-000000000703";
  const advJobId = "77770000-0000-4000-8000-000000000704";

  // 3a: specialist_turn_jobs
  sql(`
    INSERT INTO atum.specialist_turn_jobs (id, source_message_id, conversation_id, user_id, app_id, specialist, status)
    VALUES ('${specJobId}', '${msgId}', '${convId}', '${jobUserId}', '${APP_ID}', 'river', 'pending');
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:drain_d3/,
  );
  sql(`DELETE FROM atum.specialist_turn_jobs WHERE id = '${specJobId}';`);

  // 3b: addressed_turn_jobs
  sql(`
    INSERT INTO atum.addressed_turn_jobs (
      id, source_message_id, conversation_id, user_id, target_type, specialist_id,
      target_revision, source_version, display_name, status, app_id,
      actor_membership_epoch, specialist_membership_epoch
    ) VALUES (
      '${addrJobId}', '${msgId}', '${convId}', '${jobUserId}', 'specialist', 'river',
      1, 1, 'River', 'pending', '${APP_ID}', 1, 1
    );
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:drain_d3/,
  );
  sql(`DELETE FROM atum.addressed_turn_jobs WHERE id = '${addrJobId}';`);

  // 3c: private_advisory_turn_jobs (`queued`) — requires an active link for owner_user_id (0112)
  const advLinkId = "77770000-0000-4000-8000-000000000705";
  const advConvId = "77770000-0000-4000-8000-000000000706";
  const advMsgId = "77770000-0000-4000-8000-000000000707";
  sql(`
    INSERT INTO atum.account_memberships (user_id, status, email_verified)
    VALUES ('${userId}', 'active', true)
    ON CONFLICT (user_id) DO NOTHING;
    INSERT INTO atum.app_account_links (
      id, app_id, installation_id, subject_id, established_app_version_id,
      external_account_ref, link_origin, authority_state, linked_at
    ) VALUES (
      '${advLinkId}', '${APP_ID}', '${instId}', '${subjId}', '${OUTGOING_ID}',
      '${extRefHash}', 'explicit', 'active', clock_timestamp()
    );
    INSERT INTO atum.conversations (id, user_id, specialist)
    VALUES ('${advConvId}', '${userId}', NULL);
    INSERT INTO atum.conversation_participants (conversation_id, participant_type, user_id)
    VALUES ('${advConvId}', 'user', '${userId}');
    INSERT INTO atum.messages (id, conversation_id, sender_type, sender_id, content)
    VALUES ('${advMsgId}', '${advConvId}', 'user', '${userId}', 'advisory test');
    INSERT INTO atum.private_advisory_rounds (id, conversation_id, owner_user_id, source_message_id, audience_revision, pass, status)
    VALUES ('${roundId}', '${advConvId}', '${userId}', '${advMsgId}', 1, 1, 'running');
    INSERT INTO atum.private_advisory_turn_jobs (
      id, round_id, conversation_id, owner_user_id, source_message_id,
      audience_revision, slot, target_type, specialist_id, app_id, status
    ) VALUES (
      '${advJobId}', '${roundId}', '${advConvId}', '${userId}', '${advMsgId}',
      1, 1, 'specialist', 'river', '${APP_ID}', 'queued'
    );
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:drain_d3/,
  );
  sql(`
    DELETE FROM atum.private_advisory_turn_jobs WHERE id = '${advJobId}';
    DELETE FROM atum.private_advisory_rounds WHERE id = '${roundId}';
    DELETE FROM atum.app_account_links WHERE id = '${advLinkId}';
  `);
  console.log("ROW_6_DRAIN_D1_D2_D3_D5_OK");

  // =========================================================================
  // ROW 4: Directional coverage C1-C5 (C1, C2, C3, C4 including accepted_profiles & revoked cred)
  // =========================================================================
  // C1: requeueable claim.redeemed under non-current (OUTGOING_ID) refused on forward promote
  sql(`
    INSERT INTO atum.app_claim_lifecycle_outbox (
      id, claim_id, app_id, app_version_id, installation_id, identity_event_id,
      event_type, payload, delivered_at, dead_lettered_at, last_error_code
    ) VALUES (
      '${outboxRequeueRedeemId}', '${claimOutboxId}', '${APP_ID}', '${OUTGOING_ID}', '${instId}', '${idEvt1}',
      'claim.redeemed',
      jsonb_build_object(
        'claim_id', '${claimOutboxId}',
        'installation_id', '${instId}',
        'pairwise_subject', '${subjectToken}',
        'external_account_ref_hash', '${extRefHash}'
      ),
      NULL, clock_timestamp(), 'payload_schema_invalid'
    );
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:coverage_c1/,
  );
  sql(`DELETE FROM atum.app_claim_lifecycle_outbox WHERE id = '${outboxRequeueRedeemId}';`);

  // C3: requeueable link.unlinked under OUTGOING_ID: ALLOWED when listed in forward.prior_unlink, REFUSED when unlisted
  sql(`
    INSERT INTO atum.app_claim_lifecycle_outbox (
      id, claim_id, app_id, app_version_id, installation_id, identity_event_id,
      event_type, payload, delivered_at, dead_lettered_at, last_error_code
    ) VALUES (
      '${outboxRequeueUnlinkId}', NULL, '${APP_ID}', '${OUTGOING_ID}', '${instId}', '${idEvt2}',
      'link.unlinked',
      jsonb_build_object(
        'installation_id', '${instId}',
        'pairwise_subject', '${subjectToken}',
        'external_account_ref_hash', '${extRefHash}'
      ),
      NULL, clock_timestamp(), 'payload_schema_invalid'
    );
  `);
  assert.equal(
    runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "rollback" }).result.transition,
    "promote_repin",
  );
  const emptyPriorPlan = {
    ...riverPlan,
    provider: {
      prior_unlink_max: 0,
      forward: { current_version_id: SUCCESSOR_ID, prior_unlink_version_ids: [] },
      rollback: { current_version_id: OUTGOING_ID, prior_unlink_version_ids: [] },
    },
  };
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: emptyPriorPlan, expectTransition: "promote_repin", mode: "rollback" }),
    /refused:coverage_c3/,
  );
  await assert.rejects(() => revokeLifecycleCredential({ ...lifecycle, credentialId: CRED_ID }),
    /refused:credential_still_required:.*undelivered_or_requeueable_envelopes=1/);
  sql(`DELETE FROM atum.app_claim_lifecycle_outbox WHERE id = '${outboxRequeueUnlinkId}';`);

  // C2: active link under SUCCESSOR_ID on rollback: refused with empty reverse list, allowed with SUCCESSOR_ID listed
  runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "promote_repin", mode: "commit" });
  sql(`
    INSERT INTO atum.app_account_links (
      id, app_id, installation_id, subject_id, established_app_version_id,
      external_account_ref, link_origin, authority_state, linked_at
    ) VALUES (
      '${linkId}', '${APP_ID}', '${instId}', '${subjId}', '${SUCCESSOR_ID}',
      '${extRefHash}', 'explicit', 'active', clock_timestamp()
    );
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: emptyPriorPlan, expectTransition: "rollback_repin", mode: "rollback" }),
    /refused:coverage_c2/,
  );
  assert.equal(
    runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "rollback_repin", mode: "rollback" }).result.transition,
    "rollback_repin",
  );

  await assert.rejects(() => revokeLifecycleCredential({ ...lifecycle, credentialId: CRED_ID }),
    /refused:credential_still_required:.*active_or_provisional_links=1/);

  // C4 (accepted_profiles check): an active link established on a version whose lifecycle endpoint
  // accepts ONLY 'atum.app-lifecycle/1' (missing 'atum.app-lifecycle/2') must be REFUSED by C4!
  sql(`
    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${V1_ONLY_LC_VER_ID}', '${APP_ID}', 'river-v1+registration.${RIVER_DIGEST_V1.slice(0, 12)}+v1lc.20261201',
      'remote', 'https://river.example.com', 0,
      '${RIVER_DIGEST_V1}', '${"a".repeat(64)}', 'approved', 'passed', '${"b".repeat(64)}'
    );
    INSERT INTO atum.app_lifecycle_endpoints (
      app_id, app_version_id, issuer, audience, delivery_url, credential_id, accepted_profiles, enabled
    ) VALUES (
      '${APP_ID}', '${V1_ONLY_LC_VER_ID}', 'https://api.atumplatform.com', 'https://river.example.com',
      'https://river.example.com/api/atum/lifecycle', '${CRED_ID}',
      ARRAY['atum.app-lifecycle/1']::text[], false
    );
    UPDATE atum.apps SET active_version_id = '${V1_ONLY_LC_VER_ID}' WHERE id = '${APP_ID}';
    UPDATE atum.app_lifecycle_endpoints SET enabled = true WHERE app_version_id = '${V1_ONLY_LC_VER_ID}';
    UPDATE atum.apps SET active_version_id = '${SUCCESSOR_ID}' WHERE id = '${APP_ID}';
    DELETE FROM atum.app_account_links WHERE id = '${linkId}';
    INSERT INTO atum.app_account_links (
      id, app_id, installation_id, subject_id, established_app_version_id,
      external_account_ref, link_origin, authority_state, linked_at
    ) VALUES (
      '${linkId}', '${APP_ID}', '${instId}', '${subjId}', '${V1_ONLY_LC_VER_ID}',
      '${extRefHash}', 'explicit', 'active', clock_timestamp()
    );
  `);
  const withV1LcPriorPlan = {
    ...riverPlan,
    provider: {
      prior_unlink_max: 2,
      forward: { current_version_id: SUCCESSOR_ID, prior_unlink_version_ids: [OUTGOING_ID, V1_ONLY_LC_VER_ID] },
      rollback: { current_version_id: OUTGOING_ID, prior_unlink_version_ids: [SUCCESSOR_ID, V1_ONLY_LC_VER_ID] },
    },
  };
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: withV1LcPriorPlan, expectTransition: "rollback_repin", mode: "rollback" }),
    /refused:coverage_c4/,
  );

  // C4 (disabled lifecycle endpoint on covered version): disable V1_ONLY_LC_VER_ID endpoint
  sql(`UPDATE atum.app_lifecycle_endpoints SET enabled = false WHERE app_version_id = '${V1_ONLY_LC_VER_ID}';`);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: withV1LcPriorPlan, expectTransition: "rollback_repin", mode: "rollback" }),
    /refused:coverage_c4/,
  );

  // C4 (revoked credential — LAST operation on river because revoked_at is immutable!)
  sql(`
    DELETE FROM atum.app_account_links WHERE id = '${linkId}';
    INSERT INTO atum.app_account_links (
      id, app_id, installation_id, subject_id, established_app_version_id,
      external_account_ref, link_origin, authority_state, linked_at
    ) VALUES (
      '${linkId}', '${APP_ID}', '${instId}', '${subjId}', '${SUCCESSOR_ID}',
      '${extRefHash}', 'explicit', 'active', clock_timestamp()
    );
    UPDATE atum.app_service_credentials SET revoked_at = clock_timestamp() - interval '1 second' WHERE id = '${CRED_ID}';
  `);
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: riverPlan, expectTransition: "rollback_repin", mode: "rollback" }),
    /refused:coverage_c4/,
  );
  console.log("ROW_4_DIRECTIONAL_COVERAGE_C1_C5_OK");

  // =========================================================================
  // ROW 7 & ROW 8: Launch states (v1, v1->v2 upgrade, disabled, absent)
  //                + Panel loss refusal in SQL + Rollback to panelless predecessor
  // =========================================================================
  // 7a: Creek starts on v1 enabled, panelless -> promote v1 enabled successor
  const rbCreek0 = runReadback({ dbUrl: DB_URL, appId: CREEK_APP_ID, slug: "creek", successorVersionId: CREEK_V1_SUCC_ID });
  assert.equal(rbCreek0.panel_status.status, "none");
  const { plan: creekV1Plan } = buildPromotionPlan({
    slug: "creek",
    currentRegistration: CREEK_REG,
    candidateRegistration: CREEK_REG,
    readback: rbCreek0,
    tag: "v1keep",
    dateYyyymmdd: "20261213",
    successorVersionId: CREEK_V1_SUCC_ID,
    launchMode: "v1",
    launchState: "enabled",
    launchPath: "/atum/launch",
    launchRoutes: ["chat", "home"],
    noPanel: true,
    providerUnchanged: true,
    evidenceRecord: "docs/operations/promotions/creek-v1.md",
    sqlBodySha256: BODY_SHA,
  });
  const resV1 = runBoundSql({ dbUrl: DB_URL, plan: creekV1Plan, expectTransition: "promote_insert", mode: "commit" });
  assert.equal(resV1.result.launch_declaration.profile, "atum.app-launch/1");
  assert.equal(resV1.result.launch_declaration.embed, null);
  assert.equal(
    sql(`SELECT approved_audience IS NULL AND embed_host IS FALSE FROM atum.app_launch_endpoints WHERE app_version_id = '${CREEK_V1_SUCC_ID}';`),
    "t",
  );

  // 7b: v1 -> v2 upgrade (embed = true, audience = web_origin) + add panel!
  const rbCreek1 = runReadback({ dbUrl: DB_URL, appId: CREEK_APP_ID, slug: "creek", successorVersionId: CREEK_V2_SUCC_ID });
  const creekPanel = {
    profile: "atum.app-panel/1",
    default_page: "home",
    pages: [{ route_id: "home", glyph: "house" }],
  };
  const { plan: creekV2Plan } = buildPromotionPlan({
    slug: "creek",
    currentRegistration: CREEK_REG,
    candidateRegistration: CREEK_REG,
    readback: rbCreek1,
    tag: "v2panel",
    dateYyyymmdd: "20261213",
    successorVersionId: CREEK_V2_SUCC_ID,
    launchMode: "v2",
    launchState: "enabled",
    launchPath: "/atum/launch/panel",
    launchRoutes: ["chat", "home"],
    embed: true,
    panelOverride: creekPanel,
    providerUnchanged: true,
    evidenceRecord: "docs/operations/promotions/creek-v2.md",
    sqlBodySha256: BODY_SHA,
  });
  const resV2 = runBoundSql({ dbUrl: DB_URL, plan: creekV2Plan, expectTransition: "promote_insert", mode: "commit" });
  assert.equal(resV2.result.launch_declaration.profile, "atum.app-launch/2");
  assert.deepEqual(resV2.result.launch_declaration.embed, { profile: "atum.panel/1", chrome: "host" });
  assert.equal(resV2.result.panel_status, "ok");
  assert.equal(
    sql(`SELECT approved_audience || '|' || embed_host::text FROM atum.app_launch_endpoints WHERE app_version_id = '${CREEK_V2_SUCC_ID}';`),
    "https://creek.example.com|true",
  );

  // Row 8a: SQL body itself refuses panel_loss when expected.panel is null after a panel-bearing version was activated
  const rbCreek2 = runReadback({ dbUrl: DB_URL, appId: CREEK_APP_ID, slug: "creek", successorVersionId: CREEK_DISABLED_SUCC_ID });
  const { plan: creekDisabledPlan } = buildPromotionPlan({
    slug: "creek",
    currentRegistration: CREEK_REG,
    candidateRegistration: CREEK_REG,
    readback: rbCreek2,
    tag: "disabled",
    dateYyyymmdd: "20261213",
    successorVersionId: CREEK_DISABLED_SUCC_ID,
    launchMode: "v2",
    launchState: "disabled",
    launchPath: "/atum/launch/panel",
    launchRoutes: ["chat", "home"],
    embed: false,
    panelOverride: creekPanel,
    providerUnchanged: true,
    evidenceRecord: "docs/operations/promotions/creek-disabled.md",
    sqlBodySha256: BODY_SHA,
  });
  const forgedNoPanelPlan = {
    ...creekDisabledPlan,
    expected: { ...creekDisabledPlan.expected, panel: null },
  };
  assert.throws(
    () => runBoundSql({ dbUrl: DB_URL, plan: forgedNoPanelPlan, expectTransition: "promote_insert", mode: "rollback" }),
    /refused:panel_loss/,
  );

  // Row 8b: Rollback R-1 from panel-bearing CREEK_V2_SUCC_ID back to panelless CREEK_V1_SUCC_ID -> ALLOWED & reports rolled_back_to_panelless_version!
  const rbPanelless = runBoundSql({ dbUrl: DB_URL, plan: creekV2Plan, expectTransition: "rollback_repin", mode: "commit" });
  assert.equal(rbPanelless.result.transition, "rollback_repin");
  assert.equal(rbPanelless.result.panel_status, "rolled_back_to_panelless_version");
  // Re-promote back to CREEK_V2_SUCC_ID (P-3) so we can test disabled & absent launch states
  runBoundSql({ dbUrl: DB_URL, plan: creekV2Plan, expectTransition: "promote_repin", mode: "commit" });

  // 7c: launch.state = 'disabled' -> raw row present and enabled=false, app_launch_declaration IS NULL
  const resDisabled = runBoundSql({ dbUrl: DB_URL, plan: creekDisabledPlan, expectTransition: "promote_insert", mode: "commit" });
  assert.equal(resDisabled.result.launch_declaration, null);
  assert.equal(
    sql(`SELECT count(*)::text || '|' || bool_or(enabled)::text FROM atum.app_launch_endpoints WHERE app_version_id = '${CREEK_DISABLED_SUCC_ID}';`),
    "1|false",
  );

  // 7d: launch.state = 'absent' -> 0 rows in app_launch_endpoints, app_launch_declaration IS NULL
  const rbCreek3 = runReadback({ dbUrl: DB_URL, appId: CREEK_APP_ID, slug: "creek", successorVersionId: CREEK_ABSENT_SUCC_ID });
  const { plan: creekAbsentPlan } = buildPromotionPlan({
    slug: "creek",
    currentRegistration: CREEK_REG,
    candidateRegistration: CREEK_REG,
    readback: rbCreek3,
    tag: "absent",
    dateYyyymmdd: "20261213",
    successorVersionId: CREEK_ABSENT_SUCC_ID,
    launchMode: "absent",
    panelOverride: creekPanel,
    providerUnchanged: true,
    evidenceRecord: "docs/operations/promotions/creek-absent.md",
    sqlBodySha256: BODY_SHA,
  });
  const resAbsent = runBoundSql({ dbUrl: DB_URL, plan: creekAbsentPlan, expectTransition: "promote_insert", mode: "commit" });
  assert.equal(resAbsent.result.launch_declaration, null);
  assert.equal(
    sql(`SELECT count(*)::text FROM atum.app_launch_endpoints WHERE app_version_id = '${CREEK_ABSENT_SUCC_ID}';`),
    "0",
  );
  console.log("ROW_7_8_LAUNCH_STATES_AND_PANEL_CONTINUITY_OK");

  // =========================================================================
  // ROW 9 (Slice P1b): First activation (`kind: "first"`, F-1 through F-5)
  // =========================================================================
  await runRow9FirstActivationSeam({ dbUrl: DB_URL, templateDbUrl: TEMPLATE_DB_URL, turnBase, msgId, convId, jobUserId });
  console.log("APP_PROMOTE_NATIVE_SEAM_ALL_OK");
}

async function runRow9FirstActivationSeam({ dbUrl, templateDbUrl, turnBase, msgId, convId, jobUserId }) {
  const PINE_APP_ID = "88880000-0000-4000-8000-000000000001";
  const PINE_DRAFT_ID = "88880000-0000-4000-8000-000000000101";
  const PINE_SUCC_ID = "88880000-0000-4000-8000-000000000102";
  const PINE_THIRD_VER_ID = "88880000-0000-4000-8000-000000000103";
  const PINE_COLLIDE_VER_ID = "88880000-0000-4000-8000-000000000104";
  const PINE_INVOKE_CRED_ID = "88880000-0000-4000-8000-000000000201";
  const PINE_LC_CRED_ID = "88880000-0000-4000-8000-000000000202";
  const PINE_LAUNCH_CRED_ID = "88880000-0000-4000-8000-000000000203";
  const PINE_CLAIM_CRED_ID = "88880000-0000-4000-8000-000000000204";
  const PINE_EXTRA_CRED_ID = "88880000-0000-4000-8000-000000000205";
  const PINE_BOT_PRINCIPAL_ID = "88880000-0000-4000-8000-000000000301";
  const PINE_COHORT_USER_ID = "88880000-0000-4000-8000-000000000399";

  // Second unactivated app with empty prior roster (`prior.roster = []`) to prove roster_policy_clear on F-4
  const CEDAR_APP_ID = "88880000-0000-4000-8000-000000000051";
  const CEDAR_DRAFT_ID = "88880000-0000-4000-8000-000000000501";
  const CEDAR_SUCC_ID = "88880000-0000-4000-8000-000000000502";
  const CEDAR_LC_CRED_ID = "88880000-0000-4000-8000-000000000511";
  const CEDAR_BOT_PRINCIPAL_ID = "88880000-0000-4000-8000-000000000521";

  const pineReg = AppRegistrationSchema.parse({
    appId: PINE_APP_ID,
    specialist: {
      id: "pine",
      name: "Pine",
      subtitle: { vi: "Trợ lý Pine", en: "Pine assistant" },
      status: "live",
      accent: "#2D8A6B",
      verified: true,
      rosterOrder: 15,
      avatar: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/2",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: "https://pine.example.com/atum/connect" },
    surface: {
      web_origin: "https://pine.example.com",
      panel_menu: [
        { id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" },
        { id: "home", label_vi: "Trang chủ", label_en: "Home", icon: "house", path: "/home" },
      ],
      composer_actions: [],
      ios_non_commerce_route_ids: ["chat", "home"],
    },
  });
  const pineDigest = appRegistrationDigest(pineReg);
  offerDocument(pineReg);

  const cedarReg = AppRegistrationSchema.parse({
    appId: CEDAR_APP_ID,
    specialist: {
      id: "cedar",
      name: "Cedar",
      subtitle: { vi: "Trợ lý Cedar", en: "Cedar assistant" },
      status: "live",
      accent: "#2D8A6B",
      verified: true,
      rosterOrder: 16,
      avatar: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/2",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: "https://cedar.example.com/atum/connect" },
    surface: {
      web_origin: "https://cedar.example.com",
      panel_menu: [
        { id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" },
      ],
      composer_actions: [],
      ios_non_commerce_route_ids: ["chat"],
    },
  });
  offerDocument(cedarReg);

  // Seed unactivated Pine (disabled, null pin, source draft, 4 live creds, paused bot + published device, coming_soon roster)
  sql(`
    INSERT INTO auth.users (id) VALUES ('${PINE_COHORT_USER_ID}') ON CONFLICT (id) DO NOTHING;

    INSERT INTO atum.apps (id, slug, display_name, verification_tier, status, disabled_reason, launch_policy)
    VALUES
      ('${PINE_APP_ID}', 'pine', 'Pine', 'unverified', 'disabled', 'first_activation_pre_seed', 'disabled'),
      ('${CEDAR_APP_ID}', 'cedar', 'Cedar', 'unverified', 'disabled', 'first_activation_pre_seed', 'disabled');

    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${PINE_DRAFT_ID}', '${PINE_APP_ID}', 'pine-v0+draft',
      'remote', 'https://pine.example.com', 0,
      '${"1".repeat(64)}', '${"2".repeat(64)}', 'draft', 'untested', NULL
    ), (
      '${CEDAR_DRAFT_ID}', '${CEDAR_APP_ID}', 'cedar-v0+draft',
      'remote', 'https://cedar.example.com', 0,
      '${"1".repeat(64)}', '${"2".repeat(64)}', 'draft', 'untested', NULL
    );

    INSERT INTO atum.app_service_credentials (id, app_id, direction, secret_hash, scopes, not_before)
    VALUES
      ('${PINE_INVOKE_CRED_ID}', '${PINE_APP_ID}', 'platform_to_app', '${"a".repeat(64)}', ARRAY['invoke']::text[], clock_timestamp() - interval '1 hour'),
      ('${PINE_LC_CRED_ID}', '${PINE_APP_ID}', 'platform_to_app', '${"b".repeat(64)}', ARRAY['lifecycle.deliver']::text[], clock_timestamp() - interval '1 hour'),
      ('${PINE_LAUNCH_CRED_ID}', '${PINE_APP_ID}', 'app_to_platform', '${"c".repeat(64)}', ARRAY['launch.redeem']::text[], clock_timestamp() - interval '1 hour'),
      ('${PINE_CLAIM_CRED_ID}', '${PINE_APP_ID}', 'app_to_platform', '${"d".repeat(64)}', ARRAY['identity.claim.create']::text[], clock_timestamp() - interval '1 hour'),
      ('${CEDAR_LC_CRED_ID}', '${CEDAR_APP_ID}', 'platform_to_app', '${"e".repeat(64)}', ARRAY['lifecycle.deliver']::text[], clock_timestamp() - interval '1 hour');

    INSERT INTO atum.principals (id, kind, state) VALUES
      ('${PINE_BOT_PRINCIPAL_ID}', 'app', 'active'),
      ('${CEDAR_BOT_PRINCIPAL_ID}', 'app', 'active');

    INSERT INTO atum_private.app_bots (
      app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name,
      avatar_path, avatar_sha256, guest_enabled, direct_profile, group_profile,
      groups_enabled, retrieval_enabled, disclosure_version, open_route, purchase_route, state
    ) VALUES (
      '${PINE_APP_ID}', 'pine', '${PINE_BOT_PRINCIPAL_ID}',
      'https://auth.example.test/', 'bot_pine', '@app-pine:example.test',
      'pine_bot', 'Pine', '/specialists/pine.png', '${"3".repeat(64)}',
      true, 'atum.turn-memory/2', 'atum.turn-room/1',
      false, false, 1, 'chat', 'chat', 'paused'
    ), (
      '${CEDAR_APP_ID}', 'cedar', '${CEDAR_BOT_PRINCIPAL_ID}',
      'https://auth.example.test/', 'bot_cedar', '@app-cedar:example.test',
      'cedar_bot', 'Cedar', '/specialists/cedar.png', '${"4".repeat(64)}',
      true, 'atum.turn-memory/2', 'atum.turn-room/1',
      false, false, 1, 'chat', 'chat', 'paused'
    );

    INSERT INTO atum_private.app_bot_devices (
      app_id, generation, device_id, ed25519, curve25519, published_at, retired_at
    ) VALUES (
      '${PINE_APP_ID}', 1, 'ATUM_APP_BOT_PINE_1', '${"A".repeat(43)}', '${"B".repeat(43)}',
      clock_timestamp() - interval '10 minutes', NULL
    ), (
      '${CEDAR_APP_ID}', 1, 'ATUM_APP_BOT_CEDAR_1', '${"C".repeat(43)}', '${"D".repeat(43)}',
      clock_timestamp() - interval '10 minutes', NULL
    );

    SELECT atum.roster_policy_set(
      'pine-pre-seed', '88880000-0000-4000-8000-000000000901'::uuid,
      'app', '${PINE_APP_ID}', 'public', true, 15, 'coming_soon', 'Pine coming soon before first activation'
    );
  `);

  const pineCredentials = [
    { id: PINE_INVOKE_CRED_ID, direction: "platform_to_app", scopes: ["invoke"] },
    { id: PINE_LC_CRED_ID, direction: "platform_to_app", scopes: ["lifecycle.deliver"] },
    { id: PINE_LAUNCH_CRED_ID, direction: "app_to_platform", scopes: ["launch.redeem"] },
    { id: PINE_CLAIM_CRED_ID, direction: "app_to_platform", scopes: ["identity.claim.create"] },
  ].sort((a, b) => a.id.localeCompare(b.id));

  const pineBotSpec = {
    slug: "pine",
    state: "paused",
    guest_enabled: true,
    direct_profile: "atum.turn-memory/2",
    groups_enabled: false,
    retrieval_enabled: false,
    issuer: "https://auth.example.test/",
    matrix_user: "@app-pine:example.test",
    open_route: "chat",
    purchase_route: "chat",
    disclosure_version: 1,
    device_id: "ATUM_APP_BOT_PINE_1",
    acceptance_principals: [],
  };

  const pinePriorRoster = [
    { audience: "public", roster_default: true, roster_order: 15, roster_state: "coming_soon" },
  ];

  const rbPine0 = runReadback({
    dbUrl,
    appId: PINE_APP_ID,
    slug: "pine",
    draftVersionId: PINE_DRAFT_ID,
    successorVersionId: PINE_SUCC_ID,
    includeFirstContext: true,
  });
  assert.equal(rbPine0.found, true);
  assert.equal(rbPine0.observed.app.active_version_id, null);
  assert.equal(rbPine0.first_context.draft.id, PINE_DRAFT_ID);
  assert.equal(rbPine0.first_context.bot_detail.device_published, true);
  assert.equal(rbPine0.first_context.eligibility.exists, false);

  const { plan: pinePlan } = buildFirstActivationPlan({
    slug: "pine",
    currentRegistration: pineReg,
    candidateRegistration: pineReg,
    readback: rbPine0,
    sourceDraftId: PINE_DRAFT_ID,
    expected: {
      return_uris: ["https://pine.example.com/atum/connect/complete"],
      lifecycle: {
        issuer: "https://api.atumplatform.com",
        audience: "https://pine.example.com",
        delivery_url: "https://pine.example.com/api/atum/link-events",
        credential_id: PINE_LC_CRED_ID,
        accepted_profiles: ["atum.app-lifecycle/2"],
      },
      launch: {
        state: "enabled",
        profile: "atum.app-launch/2",
        path: "/atum/launch/panel",
        session_route_ids: ["chat", "home"],
        audience: "https://pine.example.com",
        embed: true,
      },
      network_origins: [{ origin: "https://cdn.pine.example.com", kinds: ["connect"] }],
      action_capabilities: [],
      panel: {
        profile: "atum.app-panel/1",
        default_page: "home",
        pages: [{ route_id: "home", glyph: "house" }],
      },
    },
    grants: {
      verification_tier: "verified",
      launch_policy: "linked_only",
      eligibility: {
        enabled: true,
        cohort_gated: false,
        reason: "Pine production first activation",
      },
      roster: {
        audience: "public",
        default: true,
        state: "available",
        order: 15,
        note: "Pine activated: conformant, bot active",
      },
      bot_state: "active",
      operator: "pine-first-activation",
    },
    evidence: {
      config_digest: "3".repeat(64),
      evidence_digest: "4".repeat(64),
      evidence_record: "docs/operations/app-registration.md",
    },
    credentials: pineCredentials,
    bot: pineBotSpec,
    prior: {
      status: "disabled",
      active_version_id: null,
      launch_policy: "disabled",
      verification_tier: "unverified",
      roster: pinePriorRoster,
      eligibility_exists: false,
      cohort_member_count: 0,
    },
    restored: {
      status: "disabled",
      active_version_id: null,
      launch_policy: "disabled",
      verification_tier: "unverified",
      roster: pinePriorRoster,
      bot_state: "paused",
      eligibility_exists: false,
      cohort_member_count: 0,
      launch_endpoints_enabled: false,
      lifecycle_endpoint_enabled: false,
      rollback_reason: "Pine first activation rollback",
      roster_note: "Pine rolled back to coming_soon",
    },
    tag: "first",
    dateYyyymmdd: "20261213",
    successorVersionId: PINE_SUCC_ID,
    sqlBodySha256: FIRST_BODY_SHA,
  });

  // -------------------------------------------------------------------------
  // 9a. Every partial-provisioning refusal (`prerequisite_missing` + others)
  // -------------------------------------------------------------------------
  const fpClean = runReadback({
    dbUrl,
    appId: PINE_APP_ID,
    slug: "pine",
    draftVersionId: PINE_DRAFT_ID,
    successorVersionId: PINE_SUCC_ID,
    includeFirstContext: true,
  }).fingerprint;

  // (i) Missing credential (extra credential required by plan that does not exist in DB)
  const missingCredPlan = {
    ...pinePlan,
    credentials: [
      ...pinePlan.credentials,
      { id: PINE_EXTRA_CRED_ID, direction: "platform_to_app", scopes: ["invoke"] },
    ],
  };
  assert.throws(
    () => runBoundSql({ dbUrl, plan: missingCredPlan, expectTransition: "first_activate", mode: "rollback" }),
    /refused:prerequisite_missing: credential/,
  );

  // (ii) Extra unexpected live credential in DB
  sql(`
    INSERT INTO atum.app_service_credentials (id, app_id, direction, secret_hash, scopes, not_before)
    VALUES ('${PINE_EXTRA_CRED_ID}', '${PINE_APP_ID}', 'platform_to_app', '${"f".repeat(64)}', ARRAY['invoke']::text[], clock_timestamp() - interval '1 hour');
  `);
  assert.throws(
    () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_activate", mode: "rollback" }),
    /refused:prerequisite_missing: live scoped credentials/,
  );
  sql(`
    DELETE FROM atum.app_trust_events WHERE credential_id = '${PINE_EXTRA_CRED_ID}';
    DELETE FROM atum.app_service_credentials WHERE id = '${PINE_EXTRA_CRED_ID}';
  `);

  // (iii) Bot not paused (`active`)
  sql(`UPDATE atum_private.app_bots SET state = 'active' WHERE app_id = '${PINE_APP_ID}';`);
  assert.throws(
    () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_activate", mode: "rollback" }),
    /refused:prerequisite_missing: bot state is active, expected paused/,
  );
  sql(`UPDATE atum_private.app_bots SET state = 'paused' WHERE app_id = '${PINE_APP_ID}';`);

  // (iv) Device unpublished
  sql(`UPDATE atum_private.app_bot_devices SET ed25519 = NULL, curve25519 = NULL, published_at = NULL WHERE app_id = '${PINE_APP_ID}';`);
  assert.throws(
    () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_activate", mode: "rollback" }),
    /refused:prerequisite_missing: bot device .* is not published/,
  );
  sql(`
    UPDATE atum_private.app_bot_devices
    SET ed25519 = '${"A".repeat(43)}', curve25519 = '${"B".repeat(43)}', published_at = clock_timestamp() - interval '10 minutes'
    WHERE app_id = '${PINE_APP_ID}';
  `);

  // (v) Eligibility already present
  sql(`SELECT atum.configure_app_launch_eligibility('${PINE_APP_ID}', true, 'pre-existing eligibility', false);`);
  assert.throws(
    () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_activate", mode: "rollback" }),
    /refused:prerequisite_missing: eligibility row already present/,
  );

  // (vi) Cohort members already present (requires eligibility row via FK; also verify cohort count check!)
  sql(`SELECT atum.set_app_launch_cohort_member('${PINE_APP_ID}', '${PINE_COHORT_USER_ID}', true, 'pre-existing cohort');`);
  assert.equal(
    sql(`SELECT count(*)::text FROM atum.app_launch_cohort_members WHERE app_id = '${PINE_APP_ID}';`),
    "1",
  );
  assert.throws(
    () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_activate", mode: "rollback" }),
    /refused:prerequisite_missing: 1 cohort member/,
  );
  sql(`SELECT atum.configure_app_launch_eligibility('${PINE_APP_ID}', false, 'cleanup pre-existing eligibility');`);

  // (vii) Label collision (another version row already occupies plan.successor.label)
  sql(`
    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${PINE_COLLIDE_VER_ID}', '${PINE_APP_ID}', '${pinePlan.successor.label}',
      'remote', 'https://pine.example.com', 0,
      '${pineDigest}', '${"3".repeat(64)}', 'draft', 'untested', NULL
    );
  `);
  assert.throws(
    () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_activate", mode: "rollback" }),
    /refused:prerequisite_missing: label_collision/,
  );
  sql(`
    DELETE FROM atum.app_trust_events WHERE app_version_id = '${PINE_COLLIDE_VER_ID}';
    DELETE FROM atum.app_versions WHERE id = '${PINE_COLLIDE_VER_ID}';
  `);

  // (viii) Pre-inserted unactivated successor -> refused:successor_unactivated
  sql(`
    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${PINE_SUCC_ID}', '${PINE_APP_ID}', '${pinePlan.successor.label}',
      'remote', 'https://pine.example.com', 0,
      '${pineDigest}', '${"3".repeat(64)}', 'approved', 'passed', '${"4".repeat(64)}'
    );
  `);
  assert.throws(
    () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_activate", mode: "rollback" }),
    /refused:successor_unactivated/,
  );
  sql(`
    DELETE FROM atum.app_trust_events WHERE app_version_id = '${PINE_SUCC_ID}';
    DELETE FROM atum.app_versions WHERE id = '${PINE_SUCC_ID}';
  `);

  // (ix) Third pin -> refused:third_pin
  sql(`
    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      '${PINE_THIRD_VER_ID}', '${PINE_APP_ID}', 'pine-v0+registration.${pineDigest.slice(0, 12)}+third',
      'remote', 'https://pine.example.com', 0,
      '${pineDigest}', '${"3".repeat(64)}', 'approved', 'passed', '${"4".repeat(64)}'
    );
    UPDATE atum.apps SET active_version_id = '${PINE_THIRD_VER_ID}', status = 'active' WHERE id = '${PINE_APP_ID}';
  `);
  assert.throws(
    () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_activate", mode: "rollback" }),
    /refused:third_pin/,
  );
  sql(`
    UPDATE atum.apps SET active_version_id = NULL, status = 'disabled', disabled_reason = 'restore_after_third_pin' WHERE id = '${PINE_APP_ID}';
    DELETE FROM atum.app_trust_events WHERE app_id = '${PINE_APP_ID}';
    DELETE FROM atum.app_versions WHERE id = '${PINE_THIRD_VER_ID}';
  `);

  // Verify DB fingerprint after all refusals matches clean state
  assert.deepEqual(
    runReadback({
      dbUrl,
      appId: PINE_APP_ID,
      slug: "pine",
      draftVersionId: PINE_DRAFT_ID,
      successorVersionId: PINE_SUCC_ID,
      includeFirstContext: true,
    }).fingerprint,
    fpClean,
  );
  console.log("ROW_9_PARTIAL_PROVISIONING_REFUSALS_OK");

  // -------------------------------------------------------------------------
  // 9b. End-to-end CLI `rehearse` on `kind: "first"` against native PG17
  //     (4 rollback proofs + local PG17 F-1->F-2->F-4->F-5->F-3 + rollback-tree)
  // -------------------------------------------------------------------------
  const rehearseTmp = mkdtempSync(join(tmpdir(), "atum-p1b-rehearse-"));
  try {
    const baseRegs = JSON.parse(readFileSync(DEFAULT_REGISTRATIONS_PATH, "utf8"));
    const baseStaged = JSON.parse(readFileSync(DEFAULT_STAGED_REGISTRATIONS_PATH, "utf8"));
    const baseApprovals = JSON.parse(readFileSync(DEFAULT_APPROVALS_PATH, "utf8"));
    const regsPath = join(rehearseTmp, "app-registrations.json");
    const stagedPath = join(rehearseTmp, "app-registrations.staged.json");
    const approvalsPath = join(rehearseTmp, "app-registration-approvals.json");
    const planPath = join(rehearseTmp, "pine-first.plan.json");
    const rehearsalPath = join(rehearseTmp, "pine-first.rehearsal.json");

    writeFileSync(regsPath, `${JSON.stringify([...baseRegs, pineReg], null, 2)}\n`);
    writeFileSync(stagedPath, `${JSON.stringify(baseStaged, null, 2)}\n`);
    writeFileSync(
      approvalsPath,
      `${JSON.stringify(
        {
          ...baseApprovals,
          apps: [
            ...baseApprovals.apps,
            {
              slug: "pine",
              appId: PINE_APP_ID,
              versions: [
                {
                  appVersionId: PINE_SUCC_ID,
                  digest: pineDigest,
                  label: pinePlan.successor.label,
                  state: "active",
                  record: "docs/operations/app-registration.md",
                },
              ],
            },
          ],
        },
        null,
        2,
      )}\n`,
    );
    writeFileSync(planPath, `${JSON.stringify(pinePlan, null, 2)}\n`);

    const rehearseFirst = (op) => execFileSync(
      process.execPath,
      [
        "--conditions=react-server",
        "--experimental-strip-types",
        resolve(REPO_ROOT, "scripts/app-promote.mjs"),
        "rehearse",
        planPath,
        "--op",
        op,
        "--db-url",
        dbUrl,
        "--local-template-db-url",
        templateDbUrl,
        "--registrations-file",
        regsPath,
        "--staged-registrations-file",
        stagedPath,
        "--approvals-file",
        approvalsPath,
        "--out",
        rehearsalPath,
      ],
      { cwd: REPO_ROOT, encoding: "utf8" },
    );
    const parsedRehearse = JSON.parse(rehearseFirst("activate"));
    assert.equal(parsedRehearse.ok, true);
    assert.equal(parsedRehearse.rehearsal.plan_kind, "first");
    assert.equal(parsedRehearse.rehearsal.op, "activate");
    assert.equal(parsedRehearse.rehearsal.transition, "first_activate");
    assert.equal(parsedRehearse.rehearsal.rollback_proof.rendered_ends_in_rollback_no_commit, true);
    assert.equal(parsedRehearse.rehearsal.rollback_proof.final_command_tag, "ROLLBACK");
    assert.equal(parsedRehearse.rehearsal.rollback_proof.fresh_connection_fingerprint_equal, true);
    assert.equal(parsedRehearse.rehearsal.rollback_proof.successor_absent_on_insert, true);
    assert.equal(parsedRehearse.rehearsal.local_sequence.passed, true);
    assert.equal(parsedRehearse.rehearsal.local_sequence.restored_snapshot_verified, true);
    assert.equal(parsedRehearse.rehearsal.local_sequence.retained_history_verified, true);
    assert.equal(parsedRehearse.rehearsal.local_sequence.reactivate_byte_identical, true);
    assert.deepEqual(parsedRehearse.rehearsal.local_sequence.transitions, [
      "first_activate",
      "already_first_activated",
      "first_rollback",
      "already_first_rolled_back",
      "first_reactivate",
    ]);
    assert.equal(parsedRehearse.rehearsal.rollback_tree_check.passed, true);
    assert.equal(parsedRehearse.rehearsal.rollback_tree_check.restored_versions_empty, true);
    assert.equal(parsedRehearse.rehearsal.rollback_tree_check.registration_check_passed, true);
    assert.equal(parsedRehearse.rehearsal.rollback_tree_check.approvals_test_passed, true);

    // Confirm target DB is 100% untouched after rehearse
    assert.deepEqual(
      runReadback({
        dbUrl,
        appId: PINE_APP_ID,
        slug: "pine",
        draftVersionId: PINE_DRAFT_ID,
        successorVersionId: PINE_SUCC_ID,
        includeFirstContext: true,
      }).fingerprint,
      fpClean,
    );
    console.log("ROW_9_FIRST_REHEARSE_END_TO_END_OK");

    const disabledPlan = structuredClone(pinePlan);
    disabledPlan.expected.launch.state = "disabled";
    const disabledSequence = await runPlanSpecificLocalSequence({
      plan: disabledPlan, planSha256: sha256Hex(JSON.stringify(disabledPlan)),
      localTemplateDbUrl: templateDbUrl, targetDbUrl: dbUrl,
      registryDocuments: SEAM_DOCUMENTS,
    });
    assert.equal(disabledSequence.reactivate_byte_identical, true);
    console.log("ROW_9_DISABLED_LAUNCH_REACTIVATION_OK");

    // -----------------------------------------------------------------------
    // 9c. Failure before COMMIT (killed session leaves zero partial state)
    // -----------------------------------------------------------------------
    const bodySql = readFileSync(DEFAULT_FIRST_SQL_BODY_PATH, "utf8");
    const preCommitKillSql = [
      "BEGIN;",
      "SELECT set_config('app_promotion.plan', :'plan_json', true), set_config('app_promotion.expect', 'first_activate', true),",
      `  set_config('app_promotion.plan_sha256', '${sha256Hex(JSON.stringify(pinePlan))}', true);`,
      bodySql.trimEnd(),
      "SELECT 'before_commit:' || (current_setting('app_promotion.result')::jsonb ->> 'transition');",
      "SELECT pg_terminate_backend(pg_backend_pid());",
      "COMMIT;",
    ].join("\n");
    const killProc = spawnSync(
      psqlBin(),
      [
        "-X",
        "-v",
        "ON_ERROR_STOP=1",
        "-v",
        `plan_json=${JSON.stringify(pinePlan)}`,
        dbUrl,
      ],
      { input: preCommitKillSql, encoding: "utf8" },
    );
    assert.notEqual(killProc.status, 0);
    assert.match(killProc.stdout, /before_commit:first_activate/);
    assert.match(killProc.stderr, /terminating connection due to administrator command/);
    const rbAfterKill = runReadback({
      dbUrl,
      appId: PINE_APP_ID,
      slug: "pine",
      draftVersionId: PINE_DRAFT_ID,
      successorVersionId: PINE_SUCC_ID,
      includeFirstContext: true,
    });
    assert.deepEqual(rbAfterKill.fingerprint, fpClean);
    assert.equal(rbAfterKill.successor_state.row_state, "absent");
    assert.equal(rbAfterKill.observed.app.status, "disabled");
    assert.equal(rbAfterKill.observed.app.active_version_id, null);
    console.log("ROW_9_FAILURE_BEFORE_COMMIT_OK");

    // -----------------------------------------------------------------------
    // 9d. F-1 (`first_activate`) -> retry (`F-2`) + Lost acknowledgement CLI recovery
    // -----------------------------------------------------------------------
    const f1 = runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_activate", mode: "commit" });
    assert.equal(f1.finalTag, "COMMIT");
    assert.equal(f1.result.transition, "first_activate");
    assert.equal(f1.result.written, true);
    assert.equal(f1.result.active_version_id, PINE_SUCC_ID);
    assert.equal(f1.result.status, "active");
    assert.equal(f1.result.verification_tier, "verified");
    assert.equal(f1.result.launch_policy, "linked_only");
    assert.equal(f1.result.bot_state, "active");
    assert.equal(f1.result.lifecycle_enabled, true);
    assert.equal(f1.result.launch_enabled, true);
    assert.equal(f1.result.launch_declaration.profile, "atum.app-launch/2");
    assert.deepEqual(f1.result.launch_declaration.embed, { profile: "atum.panel/1", chrome: "host" });
    assert.equal(f1.result.panel_status, "ok");

    const snapAfterF1 = snapshotSuccessorDeclarations(PINE_SUCC_ID);
    const firstActivatedAt = sql(
      `SELECT to_char(first_activated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') FROM atum.app_versions WHERE id = '${PINE_SUCC_ID}';`,
    );
    assert.ok(firstActivatedAt.length > 0);

    // Retry F-2 (`already_first_activated`)
    const f2 = runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "already_first_activated", mode: "commit" });
    assert.equal(f2.result.transition, "already_first_activated");
    assert.equal(f2.result.written, false);
    assert.equal(f2.result.trust_event_id, f1.result.trust_event_id);
    assert.equal(f2.result.trust_event_seq, f1.result.trust_event_seq);

    // Lost acknowledgement recovery via real CLI `activate`: no prior receipt exists, DB already committed!
    const catalogSrv = createHttpServer((req, res) => {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          apps: [
            {
              app: "pine",
              app_id: PINE_APP_ID,
              app_version_id: PINE_SUCC_ID,
              manifest_digest: pineDigest,
              availability: "available",
            },
          ],
        }),
      );
    });
    await new Promise((resolveListen) => catalogSrv.listen(0, "127.0.0.1", resolveListen));
    const catalogPort = catalogSrv.address().port;
    const receiptPath = join(rehearseTmp, "pine-first.receipt.json");
    const runActivateCliAsync = () =>
      new Promise((resolveRun, rejectRun) => {
        const child = spawn(
          process.execPath,
          [
            "--conditions=react-server",
            "--experimental-strip-types",
            resolve(REPO_ROOT, "scripts/app-promote.mjs"),
            "activate",
            planPath,
            "--confirm",
            `pine@${pineDigest.slice(0, 12)}`,
            "--db-url",
            dbUrl,
            "--shell-domain",
            `http://127.0.0.1:${catalogPort}`,
            "--catalog-url",
            `http://127.0.0.1:${catalogPort}/api/apps`,
            "--receipt",
            receiptPath,
          ],
          {
            cwd: REPO_ROOT,
            env: { ...process.env, ATUM_CATALOG_AUTH_TOKEN: "test-token-p1b" },
            stdio: ["ignore", "pipe", "pipe"],
          },
        );
        let stdout = "";
        let stderr = "";
        child.stdout.on("data", (d) => {
          stdout += d.toString("utf8");
        });
        child.stderr.on("data", (d) => {
          stderr += d.toString("utf8");
        });
        child.on("error", rejectRun);
        child.on("close", (code) => {
          if (code !== 0) {
            rejectRun(new Error(`activate CLI exited ${code}: ${stderr || stdout}`));
            return;
          }
          resolveRun(stdout);
        });
      });
    try {
      const recoveryOut = await runActivateCliAsync();
      const parsedRecovery = JSON.parse(recoveryOut);
      assert.equal(parsedRecovery.ok, true);
      assert.equal(parsedRecovery.live_verified, true);
      assert.equal(parsedRecovery.entry.transition, "already_first_activated");
      assert.equal(parsedRecovery.entry.written, false);
      assert.equal(parsedRecovery.entry.recovered, true);
      assert.equal(parsedRecovery.entry.cycle_index, 1);

      // Second CLI activate retry -> recovered: false, same cycle
      const retryOut = await runActivateCliAsync();
      const parsedRetry = JSON.parse(retryOut);
      assert.equal(parsedRetry.ok, true);
      assert.equal(parsedRetry.entry.recovered, false);
      assert.equal(parsedRetry.entry.cycle_index, 1);
    } finally {
      await new Promise((resolveClose) => catalogSrv.close(resolveClose));
    }
    console.log("ROW_9_F1_F2_AND_LOST_ACK_RECOVERY_OK");

    // -----------------------------------------------------------------------
    // 9e. F-4 refused on active link AND on requeueable unlink with zero active links
    // -----------------------------------------------------------------------
    const pineInstId = "88880000-0000-4000-8000-000000000701";
    const pineSubjId = "88880000-0000-4000-8000-000000000702";
    const pineLinkId = "88880000-0000-4000-8000-000000000703";
    const pineOutboxId = "88880000-0000-4000-8000-000000000704";
    const pineIdEvtId = "88880000-0000-4000-8000-000000000705";
    const pineHistLinkId = "88880000-0000-4000-8000-000000000706";
    const pineExtHash = "A".repeat(43);
    const pineSubjectToken = `ps_${"P".repeat(43)}`;

    sql(`
      INSERT INTO atum.app_subjects (id, app_id, user_id, subject_token)
      VALUES ('${pineSubjId}', '${PINE_APP_ID}', '${PINE_COHORT_USER_ID}', '${pineSubjectToken}');
      INSERT INTO atum.app_installations (id, app_id, user_id, subject_id, status, link_epoch)
      VALUES ('${pineInstId}', '${PINE_APP_ID}', '${PINE_COHORT_USER_ID}', '${pineSubjId}', 'active', 1);
      INSERT INTO atum.app_account_links (
        id, app_id, installation_id, subject_id, established_app_version_id,
        external_account_ref, link_origin, authority_state, linked_at
      ) VALUES (
        '${pineLinkId}', '${PINE_APP_ID}', '${pineInstId}', '${pineSubjId}', '${PINE_SUCC_ID}',
        '${pineExtHash}', 'explicit', 'active', clock_timestamp()
      );
    `);
    assert.throws(
      () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_rollback", mode: "rollback" }),
      /refused:first_rollback_active_links/,
    );

    // Remove active link (0 active links!), insert requeueable link.unlinked outbox row -> refused:first_rollback_requeueable_lifecycle
    sql(`
      DELETE FROM atum.app_account_links WHERE id = '${pineLinkId}';
      INSERT INTO atum.app_account_links (
        id, app_id, installation_id, subject_id, established_app_version_id,
        external_account_ref, link_origin, authority_state, linked_at, unlinked_at
      ) VALUES (
        '${pineHistLinkId}', '${PINE_APP_ID}', '${pineInstId}', '${pineSubjId}', '${PINE_SUCC_ID}',
        '${pineExtHash}', 'explicit', 'unlinked', clock_timestamp() - interval '2 minutes', clock_timestamp() - interval '1 minute'
      );
      INSERT INTO atum.app_identity_events (
        id, app_id, app_version_id, user_id, subject_id, installation_id, link_id, event_type, idempotency_key
      ) VALUES (
        '${pineIdEvtId}', '${PINE_APP_ID}', '${PINE_SUCC_ID}', '${PINE_COHORT_USER_ID}',
        '${pineSubjId}', '${pineInstId}', '${pineHistLinkId}', 'link_unlinked', 'pine-requeue-unlink-1'
      );
      INSERT INTO atum.app_claim_lifecycle_outbox (
        id, claim_id, app_id, app_version_id, installation_id, identity_event_id,
        event_type, wire_profile, link_epoch, payload, delivered_at, dead_lettered_at, last_error_code
      ) VALUES (
        '${pineOutboxId}', NULL, '${PINE_APP_ID}', '${PINE_SUCC_ID}', '${pineInstId}', '${pineIdEvtId}',
        'link.unlinked', 'atum.app-lifecycle/2', 1,
        jsonb_build_object(
          'installation_id', '${pineInstId}',
          'pairwise_subject', '${pineSubjectToken}',
          'external_account_ref_hash', '${pineExtHash}',
          'link_epoch', 1
        ),
        NULL,
        clock_timestamp() - interval '1 minute',
        'payload_schema_invalid'
      );
    `);
    assert.equal(sql(`SELECT count(*)::text FROM atum.app_account_links WHERE app_id = '${PINE_APP_ID}' AND authority_state = 'active';`), "0");
    assert.throws(
      () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_rollback", mode: "rollback" }),
      /refused:first_rollback_requeueable_lifecycle/,
    );
    console.log("ROW_9_F4_ACTIVE_LINK_AND_REQUEUEABLE_UNLINK_REFUSALS_OK");

    // Exercise the first body itself, independently of the ordinary successor drain tests.
    const attemptRollback = () => runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_rollback", mode: "rollback" });
    sql(`UPDATE atum.app_claim_lifecycle_outbox SET dead_lettered_at = NULL, last_error_code = NULL WHERE id = '${pineOutboxId}';`);
    assert.throws(attemptRollback, /refused:drain_d2/);
    sql(`DELETE FROM atum.app_claim_lifecycle_outbox WHERE id = '${pineOutboxId}';`);
    sql(`INSERT INTO atum.app_claims (
      id, app_id, app_version_id, external_account_ref, token_hash, return_uri, request_digest, status, expires_at
    ) VALUES (
      gen_random_uuid(), '${PINE_APP_ID}', '${PINE_SUCC_ID}', '${pineExtHash}', '${"9".repeat(64)}',
      '${pinePlan.expected.return_uris[0]}', '${"7".repeat(64)}', 'pending', clock_timestamp() + interval '10 minutes'
    );`);
    assert.throws(attemptRollback, /refused:drain_d1/);
    sql(`DELETE FROM atum.app_claims WHERE app_id = '${PINE_APP_ID}';`);
    sql(`INSERT INTO atum.specialist_turn_jobs (id, source_message_id, conversation_id, user_id, app_id, specialist, status)
      VALUES (gen_random_uuid(), '${msgId}', '${convId}', '${jobUserId}', '${PINE_APP_ID}', 'pine', 'pending');`);
    assert.throws(attemptRollback, /refused:drain_d3/);
    sql(`DELETE FROM atum.specialist_turn_jobs WHERE app_id = '${PINE_APP_ID}';`);
    sql(turnBase("88880000-0000-4000-8000-000000000707", PINE_APP_ID, "$pine-dispatch", "dispatching"));
    assert.throws(attemptRollback, /refused:drain_d4/);
    sql(`DELETE FROM atum_private.app_bot_turns WHERE app_id = '${PINE_APP_ID}';`);
    console.log("ROW_9_F4_D1_D2_D3_D4_REFUSALS_OK");

    // -----------------------------------------------------------------------
    // 9f. Enabled F-1 -> F-4 (proving restored snapshot row-by-row + pin clear
    //     permitted by 0025:266-285 + retained history) -> F-5 -> F-3 (retained
    //     history + restored active launch & lifecycle projections)
    // -----------------------------------------------------------------------
    const rollbackRehearsal = JSON.parse(rehearseFirst("rollback")).rehearsal;
    assert.equal(rollbackRehearsal.transition, "first_rollback");
    assert.equal(rollbackRehearsal.rollback_proof.fresh_connection_fingerprint_equal, true);
    const noShellProof = spawnSync(process.execPath, [
      "--conditions=react-server", "--experimental-strip-types", resolve(REPO_ROOT, "scripts/app-promote.mjs"),
      "rollback", planPath, "--confirm", `pine@${pineDigest.slice(0, 12)}`, "--db-url", dbUrl,
      "--registrations-file", regsPath, "--staged-registrations-file", stagedPath,
      "--rehearsal", rehearsalPath, "--receipt", receiptPath,
    ], { cwd: REPO_ROOT, encoding: "utf8" });
    assert.equal(noShellProof.status, 1);
    assert.match(noShellProof.stderr, /shell_proof_invalid: --shell-commit/);
    assert.equal(sql(`SELECT active_version_id FROM atum.apps WHERE id = '${PINE_APP_ID}';`), PINE_SUCC_ID);
    console.log("ROW_9_F4_REHEARSAL_AND_SHELL_PROOF_REQUIRED_OK");

    const f4 = runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_rollback", mode: "commit" });
    assert.equal(f4.finalTag, "COMMIT");
    assert.equal(f4.result.transition, "first_rollback");
    assert.equal(f4.result.written, true);
    assert.equal(f4.result.active_version_id, null);
    assert.equal(f4.result.status, "disabled");
    assert.equal(f4.result.launch_policy, "disabled");
    assert.equal(f4.result.verification_tier, "unverified");
    assert.equal(f4.result.bot_state, "paused");
    assert.equal(f4.result.lifecycle_enabled, false);
    assert.equal(f4.result.launch_enabled, false);
    assert.equal(f4.result.launch_declaration, null);
    assert.equal(f4.result.network_declaration, null);
    assert.equal(f4.result.panel_declaration, null);

    // Row-by-row direct SQL verification of restored snapshot & retained history
    assert.equal(
      sql(`SELECT status || '|' || COALESCE(active_version_id::text, 'NULL') || '|' || launch_policy || '|' || verification_tier FROM atum.apps WHERE id = '${PINE_APP_ID}';`),
      "disabled|NULL|disabled|unverified",
    );
    assert.equal(sql(`SELECT count(*)::text FROM atum.app_launch_eligible_apps WHERE app_id = '${PINE_APP_ID}';`), "0");
    assert.equal(sql(`SELECT count(*)::text FROM atum.app_launch_cohort_members WHERE app_id = '${PINE_APP_ID}';`), "0");
    assert.equal(sql(`SELECT state FROM atum_private.app_bots WHERE app_id = '${PINE_APP_ID}';`), "paused");
    assert.equal(
      sql(`SELECT roster_state || '|' || roster_order::text FROM atum_private.roster_policy WHERE entry_kind = 'app' AND entry_id = '${PINE_APP_ID}' AND audience = 'public';`),
      "coming_soon|15",
    );
    assert.equal(sql(`SELECT count(*)::text FROM atum.app_launch_endpoints WHERE app_id = '${PINE_APP_ID}' AND enabled;`), "0");
    assert.equal(sql(`SELECT enabled::text FROM atum.app_launch_endpoints WHERE app_version_id = '${PINE_SUCC_ID}';`), "false");
    assert.equal(sql(`SELECT enabled::text FROM atum.app_lifecycle_endpoints WHERE app_version_id = '${PINE_SUCC_ID}';`), "false");
    assert.equal(
      sql(`SELECT to_char(first_activated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') FROM atum.app_versions WHERE id = '${PINE_SUCC_ID}';`),
      firstActivatedAt,
    );
    assert.equal(
      sql(`SELECT count(*)::text FROM atum.app_trust_events WHERE app_id = '${PINE_APP_ID}' AND app_version_id = '${PINE_SUCC_ID}' AND event_type = 'version_activated';`),
      "1",
    );

    // Retry F-5 (`already_first_rolled_back`)
    const f5 = runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "already_first_rolled_back", mode: "commit" });
    assert.equal(f5.result.transition, "already_first_rolled_back");
    assert.equal(f5.result.written, false);
    assert.equal(f5.result.active_version_id, null);

    const divergent = structuredClone(pinePlan);
    divergent.expected.launch.path = "/different-path";
    assert.throws(() => runBoundSql({ dbUrl, plan: divergent, expectTransition: "first_reactivate", mode: "rollback" }),
      /refused:successor_divergent/);
    const drifted = structuredClone(pinePlan);
    drifted.prior.verification_tier = drifted.restored.verification_tier = "verified";
    assert.throws(() => runBoundSql({ dbUrl, plan: drifted, expectTransition: "first_reactivate", mode: "rollback" }),
      /refused:context_drift/);

    // Reactivate F-3 (`first_reactivate`) — no insert, no registrar call, retained history, restored projections
    const f3 = runBoundSql({ dbUrl, plan: pinePlan, expectTransition: "first_reactivate", mode: "commit" });
    assert.equal(f3.finalTag, "COMMIT");
    assert.equal(f3.result.transition, "first_reactivate");
    assert.equal(f3.result.written, true);
    assert.equal(f3.result.active_version_id, PINE_SUCC_ID);
    assert.equal(f3.result.status, "active");
    assert.equal(f3.result.verification_tier, "verified");
    assert.equal(f3.result.launch_policy, "linked_only");
    assert.equal(f3.result.bot_state, "active");
    assert.equal(f3.result.lifecycle_enabled, true);
    assert.equal(f3.result.launch_enabled, true);
    assert.equal(f3.result.launch_declaration.profile, "atum.app-launch/2");
    assert.deepEqual(f3.result.launch_declaration.embed, { profile: "atum.panel/1", chrome: "host" });
    assert.equal(f3.result.panel_status, "ok");
    assert.equal(snapshotSuccessorDeclarations(PINE_SUCC_ID), snapAfterF1);
    assert.equal(
      sql(`SELECT to_char(first_activated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') FROM atum.app_versions WHERE id = '${PINE_SUCC_ID}';`),
      firstActivatedAt,
    );
    assert.equal(
      sql(`SELECT count(*)::text FROM atum.app_trust_events WHERE app_id = '${PINE_APP_ID}' AND app_version_id = '${PINE_SUCC_ID}' AND event_type = 'version_activated';`),
      "2",
    );
    console.log("ROW_9_F4_F5_F3_RESTORED_SNAPSHOT_AND_REACTIVATION_OK");

    // -----------------------------------------------------------------------
    // 9g. Bonus proof: empty prior.roster (`[]`) clears roster cleanly on F-4 via roster_policy_clear
    // -----------------------------------------------------------------------
    const rbCedar0 = runReadback({
      dbUrl,
      appId: CEDAR_APP_ID,
      slug: "cedar",
      draftVersionId: CEDAR_DRAFT_ID,
      successorVersionId: CEDAR_SUCC_ID,
      includeFirstContext: true,
    });
    const { plan: cedarPlan } = buildFirstActivationPlan({
      slug: "cedar",
      currentRegistration: cedarReg,
      candidateRegistration: cedarReg,
      readback: rbCedar0,
      sourceDraftId: CEDAR_DRAFT_ID,
      expected: {
        return_uris: [],
        lifecycle: {
          issuer: "https://api.atumplatform.com",
          audience: "https://cedar.example.com",
          delivery_url: "https://cedar.example.com/api/atum/link-events",
          credential_id: CEDAR_LC_CRED_ID,
          accepted_profiles: ["atum.app-lifecycle/2"],
        },
        launch: { state: "absent" },
        network_origins: [],
        action_capabilities: [],
        panel: null,
      },
      grants: {
        verification_tier: "official",
        launch_policy: "disabled",
        eligibility: { enabled: false, cohort_gated: true, reason: "Cedar launch disabled initially" },
        roster: { audience: "internal", default: false, state: "available", order: 16, note: "Cedar internal launch" },
        bot_state: "acceptance",
        operator: "cedar-first-activation",
      },
      evidence: {
        config_digest: "6".repeat(64),
        evidence_digest: "7".repeat(64),
        evidence_record: "docs/operations/app-registration.md",
      },
      credentials: [{ id: CEDAR_LC_CRED_ID, direction: "platform_to_app", scopes: ["lifecycle.deliver"] }],
      bot: {
        slug: "cedar",
        state: "paused",
        guest_enabled: true,
        direct_profile: "atum.turn-memory/2",
        groups_enabled: false,
        retrieval_enabled: false,
        issuer: "https://auth.example.test/",
        matrix_user: "@app-cedar:example.test",
        open_route: "chat",
        purchase_route: "chat",
        disclosure_version: 1,
        device_id: "ATUM_APP_BOT_CEDAR_1",
        acceptance_principals: [],
      },
      prior: {
        status: "disabled",
        active_version_id: null,
        launch_policy: "disabled",
        verification_tier: "unverified",
        roster: [],
        eligibility_exists: false,
        cohort_member_count: 0,
      },
      restored: {
        status: "disabled",
        active_version_id: null,
        launch_policy: "disabled",
        verification_tier: "unverified",
        roster: [],
        bot_state: "paused",
        eligibility_exists: false,
        cohort_member_count: 0,
        launch_endpoints_enabled: false,
        lifecycle_endpoint_enabled: false,
        rollback_reason: "Cedar first activation rollback",
        roster_note: "Cedar roster cleared on rollback",
      },
      tag: "first",
      dateYyyymmdd: "20261213",
      successorVersionId: CEDAR_SUCC_ID,
      sqlBodySha256: FIRST_BODY_SHA,
    });
    const cedarF1 = runBoundSql({ dbUrl, plan: cedarPlan, expectTransition: "first_activate", mode: "commit" });
    assert.equal(cedarF1.result.transition, "first_activate");
    assert.equal(sql(`SELECT count(*)::text FROM atum_private.roster_policy WHERE entry_kind = 'app' AND entry_id = '${CEDAR_APP_ID}';`), "1");
    const cedarF4 = runBoundSql({ dbUrl, plan: cedarPlan, expectTransition: "first_rollback", mode: "commit" });
    assert.equal(cedarF4.result.transition, "first_rollback");
    assert.equal(sql(`SELECT count(*)::text FROM atum_private.roster_policy WHERE entry_kind = 'app' AND entry_id = '${CEDAR_APP_ID}';`), "0");
    const cedarF3 = runBoundSql({ dbUrl, plan: cedarPlan, expectTransition: "first_reactivate", mode: "commit" });
    assert.equal(cedarF3.result.transition, "first_reactivate");
    assert.equal(sql(`SELECT count(*)::text FROM atum_private.roster_policy WHERE entry_kind = 'app' AND entry_id = '${CEDAR_APP_ID}';`), "1");
    console.log("ROW_9_EMPTY_ROSTER_CLEAR_AND_REACTIVATE_OK");
  } finally {
    rmSync(rehearseTmp, { recursive: true, force: true });
  }
}

main().catch((error) => {
  console.error(error);
  process.exit(1);
});
