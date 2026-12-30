import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { createServer as createHttpServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { deflateSync } from "node:zlib";

import { appSubmissionDigest } from "@atum/protocol";

import {
  AppRegistrationSchema,
  appRegistrationDigest,
  isIosCommerceRoute,
} from "../apps/shell/src/lib/app-registration.ts";
import { checkBundledRegistrations } from "../apps/shell/src/lib/app-registration-approvals.ts";
import {
  projectAppManage,
  projectAppPanel,
  projectSurfaceRoutes,
} from "../apps/shell/src/lib/app-manifest-projection.ts";
import {
  DEFAULT_APPROVALS_PATH,
  DEFAULT_REGISTRATIONS_PATH,
  DEFAULT_STAGED_REGISTRATIONS_PATH,
  DEFAULT_SHELL_DOMAIN,
  DEFAULT_FIRST_SQL_BODY_PATH,
  DEFAULT_SQL_BODY_PATH,
  DEFAULT_SQL_READBACK_PATH,
  DEFAULT_SUPABASE_PROD_PROJECT_REF,
  DEFAULT_VECTOR_MANIFEST_PATH,
  DEFAULT_VERCEL_API_ORIGIN,
  DEFAULT_VERCEL_ORG_ID,
  DEFAULT_VERCEL_PROJECT_ID,
  EXPECTED_FIRST_LOCAL_SEQUENCE_TRANSITIONS,
  REHEARSAL_PROFILE,
  REQUIRED_SUBMISSION_PASS_CHECK_IDS,
  SHELL_DEPLOY_RECORD_PROFILE,
  VERCEL_ENV_PULL_MAX_BYTES,
  appendReceipt,
  applyLookPackIdempotent,
  assertLookTargetMatchesDbUrl,
  assertPlanDigestEquality,
  assertSafeLocalRehearsalDbUrl,
  assertSubmissionEvidenceBoundary,
  attestRegistrationsOverrideValue,
  buildDbTransitionId,
  buildFirstActivationPlan,
  buildPromotionPlan,
  buildTransitionToken,
  classifyFirstActivationTransition,
  classifyTransition,
  computeCycleAndRecovery,
  defaultSqlBodyPathForPlan,
  extractSupabaseProjectRefFromDbUrl,
  fetchDeploymentRuntimeEnv,
  fileSha256Hex,
  finalizeStagedRegistration,
  loadAndVerifySubmissionBundle,
  mergeLegacySurfaceAdapter,
  mergeSubmissionIntoRegistration,
  parseVercelInspectOutput,
  prepareGitRollbackState,
  recordReceiptAtomically,
  renderBoundExecutionSql,
  resolveCatalogBotTransportMode,
  resolveVercelAuthToken,
  runPlanSpecificLocalSequence,
  runPsql,
  sanitizeSecretText,
  seedLocalRehearsalDatabase,
  sha256Hex,
  unstageRegistration,
  updateApprovalsForPlan,
  validateDeclarationsForPlan,
  validatePostcommitCatalogConfig,
  validateProviderCoverageShape,
  validateReceiptBeforeMutation,
  validateRehearsalReceipt,
  verifyDeployedShellProof,
  verifyOverrideRegistrationsJson,
  verifyPostcommitCatalog,
  verifyPostcommitCatalogOmitted,
  verifyRehearsalTextIsRollbackOnly,
  verifyRollbackTree,
  withPromotionLock,
} from "./app-promote.mjs";

const REPO_ROOT = resolve(fileURLToPath(new URL("..", import.meta.url)));

const SKINEXA_EXPECTED_CANDIDATE_DIGEST =
  "66af69f35dd690b23ec34c111e40329d97dd7594199dd2c218e894644eb48776";

// Exact surface.json payload from Skinexa 7b557040d (`apps/web/src/lib/atum/surface.json`).
const SKINEXA_LEGACY_SURFACE_JSON = {
  web_origin: "https://skinexa.ai",
  panel_menu: [
    { id: "chat", label_vi: "Chat", label_en: "Chat", icon: "message", path: "/chat" },
    {
      id: "product-check",
      label_vi: "Tìm sản phẩm",
      label_en: "Find a product",
      icon: "magnifying-glass",
      path: "/reader/product-check",
    },
    {
      id: "beauty-knowledge",
      label_vi: "Kiến thức làm đẹp",
      label_en: "Beauty knowledge",
      icon: "books",
      path: "/reader/beauty-knowledge",
    },
    {
      id: "dna-analysis",
      label_vi: "Phân tích DNA",
      label_en: "DNA analysis",
      icon: "flask",
      path: "/reader/dna-analysis",
    },
    {
      id: "faq",
      label_vi: "Câu hỏi thường gặp",
      label_en: "FAQ",
      icon: "question",
      path: "/reader/faq",
    },
  ],
  composer_actions: [
    {
      id: "product-check",
      label_vi: "Tìm sản phẩm",
      label_en: "Find a product",
      icon: "magnifying-glass",
      path: "/reader/product-check",
    },
  ],
  ios_non_commerce_route_ids: ["product-check", "beauty-knowledge", "dna-analysis", "faq"],
  chat_chips: true,
  starter_chips: [
    {
      id: "routine",
      label: { vi: "Xây Routine", en: "Build a routine" },
      icon: "clock",
      action: {
        kind: "reply",
        text: {
          vi: "Bạn biết xây routine không?",
          en: "Can you help me build a skincare routine?",
        },
      },
    },
    {
      id: "questions",
      label: { vi: "Hỏi đáp kiến thức", en: "Ask a question" },
      icon: "question",
      action: {
        kind: "reply",
        text: { vi: "Cho tôi hỏi cái này?", en: "Can I ask you a skincare question?" },
      },
    },
    {
      id: "improve",
      label: { vi: "Cải thiện da", en: "Improve my skin" },
      icon: "sparkle",
      action: {
        kind: "reply",
        text: { vi: "Tôi muốn đẹp", en: "I’d like to improve my skin." },
      },
    },
    {
      id: "skin_factors",
      label: { vi: "Yếu tố cơ địa", en: "My skin traits" },
      icon: "flask",
      action: {
        kind: "reply",
        text: {
          vi: "Giải thích cơ địa giúp tôi với",
          en: "Can you explain what shapes my skin’s natural traits?",
        },
      },
    },
  ],
};

function makeSyntheticRegistration(overrides = {}) {
  return AppRegistrationSchema.parse({
    appId: "11111111-1111-4111-8111-111111111111",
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
        {
          id: "account",
          label_vi: "Tài khoản",
          label_en: "Account",
          icon: "user",
          path: "/account",
          ios_route: { id: "account-reader", path: "/reader/account" },
        },
        {
          id: "settings",
          label_vi: "Cài đặt",
          label_en: "Settings",
          icon: "gear",
          path: "/settings",
        },
        { id: "top-up", label_vi: "Nạp", label_en: "Top up", icon: "coins", path: "/top-up" },
      ],
      composer_actions: [],
      ios_non_commerce_route_ids: ["chat", "home", "account-reader", "settings"],
    },
    ...overrides,
  });
}

function makeSyntheticReadback(registration, overrides = {}) {
  const outgoingDigest = appRegistrationDigest(registration);
  const outgoingId = "22222222-2222-4222-8222-222222222222";
  const credId = "33333333-3333-4333-8333-333333333333";
  return {
    found: true,
    observed: {
      app: {
        id: registration.appId,
        slug: registration.specialist.id,
        status: "active",
        launch_policy: "linked_only",
        verification_tier: "verified",
        active_version_id: outgoingId,
      },
      outgoing: {
        version: {
          id: outgoingId,
          version: `river-v1+registration.${outgoingDigest.slice(0, 12)}+init.20261201`,
          runtime_kind: "remote",
          runtime_base_url: "https://river.example.com",
          protocol_version: 0,
          manifest_digest: outgoingDigest,
          config_digest: "a".repeat(64),
          status: "approved",
          conformance_status: "passed",
          conformance_evidence_digest: "b".repeat(64),
          activated: true,
        },
        return_uris: ["https://river.example.com/atum/return"],
        lifecycle: {
          issuer: "https://api.atumplatform.com",
          audience: "https://river.example.com",
          delivery_url: "https://river.example.com/api/atum/lifecycle",
          credential_id: credId,
          accepted_profiles: ["atum.app-lifecycle/2"],
          enabled: true,
        },
        launch: {
          profile: "atum.app-launch/2",
          path: "/atum/launch/panel",
          session_route_ids: ["chat", "home", "account", "settings", "account-reader"],
          approved_audience: "https://river.example.com",
          embed_host: true,
          enabled: true,
          declaration_digest: "c".repeat(64),
        },
        network_origins: [{ origin: "https://cdn.river.example.com", kinds: ["connect"] }],
        action_capabilities: [],
        panel: {
          profile: "atum.app-panel/1",
          default_page: "home",
          pages: [{ route_id: "home", glyph: "house" }],
        },
      },
      lifecycle_source: null,
      credentials: [
        {
          id: credId,
          direction: "platform_to_app",
          scopes: ["lifecycle.deliver"],
          usable: true,
        },
      ],
      bot: {
        exists: true,
        slug: registration.specialist.id,
        state: "active",
        open_route: "chat",
        purchase_route: "top-up",
        disclosure_version: 2,
        matrix_bound: true,
        device_generation_present: true,
        catalog_eligible: true,
        catalog_transport_mode: "bot_api",
        transport_mode: "bot_api",
        raw_bot_api_transport_mode: "bot_api",
        access_revoked: false,
        launch_eligible: true,
        cohort_gated: false,
        roster: [],
      },
      other_apps: [],
    },
    panel_status: {
      status: "ok",
      active_has_panel: true,
      prior_activated_panel_count: 0,
      staged_unactivated_panel_count: 0,
      later_activated_panel_count: 0,
    },
    successor_state: null,
    census: {
      active_links_by_version: {},
      requeueable_envelopes: [],
      unexpired_pending_claims: 0,
      live_callbacks: 0,
      queued_addressed_turn_jobs: 0,
      queued_specialist_turn_jobs: 0,
      queued_private_advisory_turn_jobs: 0,
      unresolved_bot_turns: 0,
      outstanding_launch_codes: 0,
    },
    fingerprint: {
      active_version_id: outgoingId,
      successor_row_state: "absent",
      has_activation_history: false,
      projection_sha256: "f".repeat(64),
    },
    ...overrides,
  };
}

function makeValidRehearsalReceipt({
  planSha256 = "1".repeat(64),
  bodySha256 = "2".repeat(64),
  outgoingDigest = "3".repeat(64),
  op = "promote",
  transition = "promote_insert",
  fp = {
    active_version_id: "22222222-2222-4222-8222-222222222222",
    successor_row_state: "absent",
    has_activation_history: false,
    projection_sha256: "f".repeat(64),
  },
} = {}) {
  return {
    profile: REHEARSAL_PROFILE,
    plan_sha256: planSha256,
    sql_body_sha256: bodySha256,
    op,
    transition,
    rehearsed_at: new Date().toISOString(),
    pre_state_fingerprint: fp,
    rollback_proof: {
      rendered_ends_in_rollback_no_commit: true,
      final_command_tag: "ROLLBACK",
      fresh_connection_fingerprint_equal: true,
      successor_absent_on_insert: transition === "promote_insert" ? true : null,
    },
    local_sequence: {
      passed: true,
      plan_sha256: planSha256,
      sql_body_sha256: bodySha256,
      seeded_from_observed: true,
      transitions: [
        "promote_insert",
        "already_promoted",
        "rollback_repin",
        "already_rolled_back",
        "promote_repin",
      ],
      reapply_byte_identical: true,
      executed_at: new Date().toISOString(),
    },
    rollback_tree_check: {
      passed: true,
      plan_sha256: planSha256,
      restored_digest: outgoingDigest,
      registrations_sha256: "4".repeat(64),
      approvals_sha256: "5".repeat(64),
      tree_digest: "6".repeat(64),
      registration_check_passed: true,
      approvals_test_passed: true,
      checked_at: new Date().toISOString(),
    },
  };
}

function makeBuilderDeployRecord({
  deploymentId = "dpl_AbCdEf123456",
  commit = "a".repeat(40),
  projectId = DEFAULT_VERCEL_PROJECT_ID,
  orgId = "team_CCCCCCCCCCCCCCCCCCCCCCCC",
  domain = DEFAULT_SHELL_DOMAIN,
  inspectStatus = "Ready",
  override = null,
} = {}) {
  const effectiveOverride = override ?? {
    present: false,
    defined: false,
    source: "deploy_env_pull_id",
    bound_deployment_id: deploymentId,
    sha256: null,
    slug_digests: {},
  };
  return {
    profile: SHELL_DEPLOY_RECORD_PROFILE,
    deployment_id: deploymentId,
    commit,
    vercel_project_id: projectId,
    vercel_org_id: orgId,
    vercel_scope: "minh-nguyens-projects-3a747261",
    domain,
    inspect_status: inspectStatus,
    override: effectiveOverride,
    deployed_at: new Date().toISOString(),
  };
}

test("SQL bodies and readback static purity: zero hardcoded slugs, UUIDs, URLs, 64-hex literals, or COMMIT in bodies", () => {
  const bodySql = readFileSync(DEFAULT_SQL_BODY_PATH, "utf8");
  const firstBodySql = readFileSync(DEFAULT_FIRST_SQL_BODY_PATH, "utf8");
  const readbackSql = readFileSync(DEFAULT_SQL_READBACK_PATH, "utf8");

  for (const [name, sql] of [
    ["app-promote-body.sql", bodySql],
    ["app-promote-first-body.sql", firstBodySql],
    ["app-promote-readback.sql", readbackSql],
  ]) {
    assert.equal(/slug\s*=\s*'/iu.test(sql), false, `${name} must not branch on literal slug`);
    assert.equal(
      /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/iu.test(sql),
      false,
      `${name} must not contain UUID literals`,
    );
    assert.equal(/https?:\/\//iu.test(sql), false, `${name} must not contain http(s):// literals`);
    assert.equal(/\b[0-9a-f]{64}\b/iu.test(sql), false, `${name} must not contain 64-hex literals`);
  }
  assert.equal(/\bCOMMIT\b/iu.test(bodySql), false, "app-promote-body.sql must never contain COMMIT");
  assert.equal(/\bCOMMIT\b/iu.test(firstBodySql), false, "app-promote-first-body.sql must never contain COMMIT");
});

test("pure projection module has zero @/ aliases, zero server-only, and imports in plain Node", () => {
  const source = readFileSync(
    resolve(REPO_ROOT, "apps/shell/src/lib/app-manifest-projection.ts"),
    "utf8",
  );
  assert.equal(/(?:from|import)\s+["']@\//u.test(source), false, "app-manifest-projection.ts must not import @/ path aliases");
  assert.equal(/import\s+["']server-only["']/u.test(source), false, "app-manifest-projection.ts must not import server-only");

  const out = execFileSync(
    process.execPath,
    [
      "--experimental-strip-types",
      "-e",
      'import("./apps/shell/src/lib/app-manifest-projection.ts").then(m => console.log(JSON.stringify(Object.keys(m).sort())))',
    ],
    { cwd: REPO_ROOT, encoding: "utf8" },
  );
  const exportsList = JSON.parse(out.trim());
  assert.deepEqual(exportsList, [
    "mergeSurfaceRoutes",
    "projectAppManage",
    "projectAppManageWithTransportResolver",
    "projectAppPanel",
    "projectSurfaceRoutes",
  ]);
});

test("--surface legacy pre-parse adapter proves exact Skinexa candidate digest 66af69f35dd6… and refuses bad inputs", () => {
  const bundled = JSON.parse(readFileSync(DEFAULT_REGISTRATIONS_PATH, "utf8"));
  const skinexa = AppRegistrationSchema.parse(bundled.find((entry) => entry.specialist.id === "skinexa"));

  const adapted = mergeLegacySurfaceAdapter(skinexa, SKINEXA_LEGACY_SURFACE_JSON);
  assert.equal(adapted.digest, SKINEXA_EXPECTED_CANDIDATE_DIGEST);
  assert.equal(adapted.registration.surface.web_origin, "https://skinexa.ai");
  assert.equal(adapted.registration.surface.chat_chips, true);

  const { web_origin: _omitted, ...withoutOrigin } = SKINEXA_LEGACY_SURFACE_JSON;
  assert.equal(mergeLegacySurfaceAdapter(skinexa, withoutOrigin).digest, SKINEXA_EXPECTED_CANDIDATE_DIGEST);

  assert.throws(
    () =>
      mergeLegacySurfaceAdapter(skinexa, {
        ...SKINEXA_LEGACY_SURFACE_JSON,
        web_origin: "https://evil.example.com",
      }),
    /surface_web_origin_mismatch/,
  );

  const disallowedKeys = [
    ["appId", "337ead93-5add-4977-b4c9-88a6cdc531bc"],
    ["declared_origin", "https://skinexa.ai"],
    ["audience", "https://skinexa.ai"],
    ["embed", true],
    ["connection", { authorizeUrl: "https://skinexa.ai/atum/connect" }],
    ["specialist", { id: "skinexa" }],
    ["agentSources", []],
    ["intake_profile", "atum.app-intake-direct/1"],
    ["verification_tier", "official"],
    ["launch_policy", "linked_only"],
    ["network_origins", []],
    ["return_uris", []],
    ["lifecycle", {}],
    ["version_id", "5314152a-a97a-4299-a9ba-f3fc728dc11c"],
    ["manifest_digest", SKINEXA_EXPECTED_CANDIDATE_DIGEST],
  ];
  for (const [key, value] of disallowedKeys) {
    assert.throws(
      () =>
        mergeLegacySurfaceAdapter(skinexa, {
          ...SKINEXA_LEGACY_SURFACE_JSON,
          [key]: value,
        }),
      new RegExp(`surface_disallowed_key:.*"${key}"`),
    );
  }
});

test("panel and manage declaration validation including P1-3 catalog eligibility (§3.5, §5.3 row 8)", () => {
  const reg = makeSyntheticRegistration({
    surface: {
      ...makeSyntheticRegistration().surface,
      manage: { account_route_id: "account", settings_route_id: "settings" },
    },
  });
  const rb = makeSyntheticReadback(reg);

  const validV2Launch = {
    state: "enabled",
    profile: "atum.app-launch/2",
    path: "/atum/launch/panel",
    session_route_ids: ["chat", "home", "account", "settings", "account-reader"],
    audience: "https://river.example.com",
    embed: true,
  };
  const validPanel = {
    profile: "atum.app-panel/1",
    default_page: "home",
    pages: [{ route_id: "home", glyph: "house" }],
  };

  // Valid catalog-eligible bot passes
  validateDeclarationsForPlan({
    registration: reg,
    observed: rb.observed,
    panelStatus: rb.panel_status,
    expectedLaunch: validV2Launch,
    expectedPanel: validPanel,
  });

  // P1-3: Enrolled bot_api_apps row on an UNBOUND bot (matrix_bound=false, catalog_eligible=false) MUST be refused!
  assert.equal(
    resolveCatalogBotTransportMode({
      ...rb.observed.bot,
      matrix_bound: false,
      catalog_eligible: false,
      catalog_transport_mode: "none",
      transport_mode: "bot_api",
      raw_bot_api_transport_mode: "bot_api",
    }),
    "unknown",
  );
  assert.throws(
    () =>
      validateDeclarationsForPlan({
        registration: reg,
        observed: {
          ...rb.observed,
          bot: {
            ...rb.observed.bot,
            matrix_bound: false,
            catalog_eligible: false,
            catalog_transport_mode: "none",
            transport_mode: "none",
            raw_bot_api_transport_mode: "bot_api",
          },
        },
        panelStatus: { status: "ok" },
        expectedLaunch: validV2Launch,
        expectedPanel: validPanel,
      }),
    /manage_transport_unavailable/,
  );

  // P1-3: Bound bot missing matching app_bot_devices row (device_generation_present=false) MUST be refused!
  assert.throws(
    () =>
      validateDeclarationsForPlan({
        registration: reg,
        observed: {
          ...rb.observed,
          bot: {
            ...rb.observed.bot,
            matrix_bound: true,
            device_generation_present: false,
            catalog_eligible: false,
            catalog_transport_mode: "none",
            transport_mode: "none",
            raw_bot_api_transport_mode: "bot_api",
          },
        },
        panelStatus: { status: "ok" },
        expectedLaunch: validV2Launch,
        expectedPanel: validPanel,
      }),
    /manage_transport_unavailable/,
  );

  // Refuses --no-panel when outgoing panel is healthy (`ok`), MISSING_APP_PANEL, or rolled_back_to_panelless_version
  for (const status of ["ok", "MISSING_APP_PANEL", "rolled_back_to_panelless_version"]) {
    assert.throws(
      () =>
        validateDeclarationsForPlan({
          registration: reg,
          observed: rb.observed,
          panelStatus: { status },
          expectedLaunch: validV2Launch,
          expectedPanel: null,
          noPanel: true,
        }),
      /panel_loss/,
    );
  }
  for (const status of ["none", "staged_only"]) {
    validateDeclarationsForPlan({
      registration: reg,
      observed: rb.observed,
      panelStatus: { status },
      expectedLaunch: validV2Launch,
      expectedPanel: null,
      noPanel: true,
    });
  }

  // Edited panel naming hold-only route fails iOS reviewed projection
  assert.throws(
    () =>
      validateDeclarationsForPlan({
        registration: reg,
        observed: rb.observed,
        panelStatus: { status: "ok" },
        expectedLaunch: validV2Launch,
        expectedPanel: {
          profile: "atum.app-panel/1",
          default_page: "home",
          pages: [
            { route_id: "home", glyph: "house" },
            { route_id: "top-up", glyph: "coins" },
          ],
        },
      }),
    /panel_invalid_ios_reviewed/,
  );

  // Manage with bot_api + v1 launch refused
  assert.throws(
    () =>
      validateDeclarationsForPlan({
        registration: reg,
        observed: rb.observed,
        panelStatus: { status: "ok" },
        expectedLaunch: {
          state: "enabled",
          profile: "atum.app-launch/1",
          path: "/atum/launch",
          session_route_ids: ["chat", "home", "account", "settings", "account-reader"],
          audience: null,
          embed: null,
        },
        expectedPanel: validPanel,
      }),
    /manage_role_dropped_desktop:.*rule 5/,
  );

  // Manage with bot_api + v2 launch missing iOS variant refused
  assert.throws(
    () =>
      validateDeclarationsForPlan({
        registration: reg,
        observed: rb.observed,
        panelStatus: { status: "ok" },
        expectedLaunch: {
          ...validV2Launch,
          session_route_ids: ["chat", "home", "account", "settings"],
        },
        expectedPanel: validPanel,
      }),
    /manage_role_dropped_desktop:.*account_route_id \(rule 5\)/,
  );

  // v2 launch whose audience differs from surface.web_origin refused
  assert.throws(
    () =>
      validateDeclarationsForPlan({
        registration: reg,
        observed: rb.observed,
        panelStatus: { status: "ok" },
        expectedLaunch: {
          ...validV2Launch,
          audience: "https://other.example.com",
        },
        expectedPanel: validPanel,
      }),
    /launch_v2_audience_mismatch/,
  );

  // Direct pure helper check
  const projected = projectSurfaceRoutes({
    panelMenu: reg.surface.panel_menu,
    composerActions: reg.surface.composer_actions,
    iosNonCommerceRouteIds: reg.surface.ios_non_commerce_route_ids,
    sessionRouteIds: validV2Launch.session_route_ids,
    reviewedRoutes: true,
    purchaseRouteId: "top-up",
    isCommerceRoute: isIosCommerceRoute,
  });
  assert.equal(projected.ok, true);
  assert.equal(
    projectAppPanel({
      panel: validPanel,
      routes: projected.routes,
      reviewedRouteIds: projected.reviewedRouteIds,
      openRouteId: "chat",
    }).ok,
    true,
  );
  const managed = projectAppManage({
    manage: reg.surface.manage,
    routes: projected.routes,
    reviewedRouteIds: projected.reviewedRouteIds,
    parentVariant: projected.parentVariant,
    sessionRouteIds: validV2Launch.session_route_ids,
    hasLaunchDeclaration: true,
    declarationProfile: "atum.app-launch/2",
    openRouteId: "chat",
    iosTransport: true,
    reviewedRoutes: true,
    transportMode: "bot_api",
  });
  assert.deepEqual(managed.dropped, []);
  assert.deepEqual(managed.appManage, {
    profile: "atum.app-manage/1",
    account_route_id: "account-reader",
    settings_route_id: "settings",
  });
});

test("buildPromotionPlan & assertPlanDigestEquality enforce provider_build, C5, window_bot_state, and digest equality (P1-1)", () => {
  const reg = makeSyntheticRegistration();
  const rb = makeSyntheticReadback(reg);
  const bodySha = sha256Hex(readFileSync(DEFAULT_SQL_BODY_PATH, "utf8"));
  const succId = "44444444-4444-4444-8444-444444444444";

  assert.throws(
    () =>
      buildPromotionPlan({
        slug: "river",
        currentRegistration: reg,
        candidateRegistration: reg,
        readback: rb,
        successorVersionId: succId,
        evidenceRecord: "docs/operations/promotions/river.md",
        sqlBodySha256: bodySha,
      }),
    /provider_build_required/,
  );

  assert.throws(
    () =>
      buildPromotionPlan({
        slug: "river",
        currentRegistration: reg,
        candidateRegistration: reg,
        readback: rb,
        successorVersionId: succId,
        providerChanged: true,
        configSha: "a".repeat(64),
        evidenceSha: "e".repeat(64),
        evidenceRecord: "docs/operations/promotions/river.md",
        sqlBodySha256: bodySha,
      }),
    /provider_build_unchanged_digests/,
  );

  assert.throws(
    () =>
      validateProviderCoverageShape(
        {
          prior_unlink_max: 0,
          forward: { current_version_id: succId, prior_unlink_version_ids: [rb.observed.app.active_version_id] },
          rollback: { current_version_id: rb.observed.app.active_version_id, prior_unlink_version_ids: [] },
        },
        rb.observed.app.active_version_id,
        succId,
      ),
    /coverage_c5:.*exceeds prior_unlink_max/,
  );

  const built = buildPromotionPlan({
    slug: "river",
    currentRegistration: reg,
    candidateRegistration: reg,
    readback: rb,
    tag: "readers",
    dateYyyymmdd: "20261213",
    successorVersionId: succId,
    providerChanged: true,
    configSha: "d".repeat(64),
    evidenceSha: "e".repeat(64),
    evidenceRecord: "docs/operations/promotions/river.evidence.md",
    windowBotState: "paused",
    sqlBodySha256: bodySha,
  });
  assert.equal(built.plan.observed.bot.state, "active");
  assert.equal(built.plan.observed.bot.window_bot_state, "paused");
  assert.equal(assertPlanDigestEquality(built.plan), true);

  // P1-1: Divergent top-level successor.manifest_digest vs expected.version.manifest_digest MUST fail closed!
  const tamperedSuccDigest = {
    ...built.plan,
    expected: {
      ...built.plan.expected,
      version: { ...built.plan.expected.version, manifest_digest: "9".repeat(64) },
    },
  };
  assert.throws(() => assertPlanDigestEquality(tamperedSuccDigest), /plan_digest_mismatch/);

  // Divergent candidate digest also fails closed
  assert.throws(() => assertPlanDigestEquality(built.plan, "8".repeat(64)), /plan_digest_mismatch/);

  // Divergent outgoing digest fails closed
  const tamperedOutgoingDigest = {
    ...built.plan,
    outgoing: { ...built.plan.outgoing, manifest_digest: "7".repeat(64) },
  };
  assert.throws(() => assertPlanDigestEquality(tamperedOutgoingDigest), /plan_digest_mismatch/);
});

test("P1-2: rehearsal receipt requires all 4 rollback proofs, plan-specific local sequence, AND rollback-tree checks", () => {
  const bodySql = readFileSync(DEFAULT_SQL_BODY_PATH, "utf8");
  const rollbackSql = renderBoundExecutionSql({ bodySql, mode: "rollback" });
  const commitSql = renderBoundExecutionSql({ bodySql, mode: "commit" });

  assert.equal(verifyRehearsalTextIsRollbackOnly(rollbackSql), true);
  assert.throws(() => verifyRehearsalTextIsRollbackOnly(commitSql), /rehearsal_proof_failed/);

  const valid = makeValidRehearsalReceipt();
  const fp = valid.pre_state_fingerprint;

  assert.equal(
    validateRehearsalReceipt({
      rehearsal: valid,
      planSha256: valid.plan_sha256,
      bodySha256: valid.sql_body_sha256,
      outgoingDigest: valid.rollback_tree_check.restored_digest,
      op: "promote",
      transition: "promote_insert",
      preStateFingerprint: fp,
    }),
    true,
  );

  // Missing local_sequence refused
  const { local_sequence: _omitSeq, ...withoutSeq } = valid;
  assert.throws(
    () =>
      validateRehearsalReceipt({
        rehearsal: withoutSeq,
        planSha256: valid.plan_sha256,
        bodySha256: valid.sql_body_sha256,
        op: "promote",
        transition: "promote_insert",
        preStateFingerprint: fp,
      }),
    /rehearsal_local_sequence_missing/,
  );

  // Failed or wrong-plan local_sequence refused
  assert.throws(
    () =>
      validateRehearsalReceipt({
        rehearsal: { ...valid, local_sequence: { ...valid.local_sequence, plan_sha256: "9".repeat(64) } },
        planSha256: valid.plan_sha256,
        bodySha256: valid.sql_body_sha256,
        op: "promote",
        transition: "promote_insert",
        preStateFingerprint: fp,
      }),
    /rehearsal_local_sequence_mismatch/,
  );
  assert.throws(
    () =>
      validateRehearsalReceipt({
        rehearsal: { ...valid, local_sequence: { ...valid.local_sequence, reapply_byte_identical: false } },
        planSha256: valid.plan_sha256,
        bodySha256: valid.sql_body_sha256,
        op: "promote",
        transition: "promote_insert",
        preStateFingerprint: fp,
      }),
    /rehearsal_local_sequence_invalid/,
  );

  // Missing rollback_tree_check refused
  const { rollback_tree_check: _omitTree, ...withoutTree } = valid;
  assert.throws(
    () =>
      validateRehearsalReceipt({
        rehearsal: withoutTree,
        planSha256: valid.plan_sha256,
        bodySha256: valid.sql_body_sha256,
        op: "promote",
        transition: "promote_insert",
        preStateFingerprint: fp,
      }),
    /rehearsal_rollback_tree_missing/,
  );

  // Failed approvals test or mismatched restored_digest in rollback_tree_check refused
  assert.throws(
    () =>
      validateRehearsalReceipt({
        rehearsal: {
          ...valid,
          rollback_tree_check: { ...valid.rollback_tree_check, approvals_test_passed: false },
        },
        planSha256: valid.plan_sha256,
        bodySha256: valid.sql_body_sha256,
        op: "promote",
        transition: "promote_insert",
        preStateFingerprint: fp,
      }),
    /rehearsal_rollback_tree_failed/,
  );
  assert.throws(
    () =>
      validateRehearsalReceipt({
        rehearsal: valid,
        planSha256: valid.plan_sha256,
        bodySha256: valid.sql_body_sha256,
        outgoingDigest: "0".repeat(64),
        op: "promote",
        transition: "promote_insert",
        preStateFingerprint: fp,
      }),
    /rehearsal_rollback_tree_mismatch/,
  );
});

test("P1-2: verifyRollbackTree runs real app-registration.mjs --check AND approvals test against a disposable prepared revert tree", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-rollback-tree-unit-"));
  try {
    const bundled = JSON.parse(readFileSync(DEFAULT_REGISTRATIONS_PATH, "utf8"));
    const approvals = JSON.parse(readFileSync(DEFAULT_APPROVALS_PATH, "utf8"));
    const skinexaIdx = bundled.findIndex((e) => e.specialist.id === "skinexa");
    const oldSkinexa = bundled[skinexaIdx];
    const oldDigest = appRegistrationDigest(AppRegistrationSchema.parse(oldSkinexa));
    const oldVersionId = approvals.apps.find((a) => a.appId === oldSkinexa.appId)
      .versions.find((v) => v.state === "active" && v.digest === oldDigest).appVersionId;
    const newVersionId = "99999999-9999-4999-8999-999999999999";

    // Keep a distinct successor even after the original reader surface has shipped.
    const surface = structuredClone(SKINEXA_LEGACY_SURFACE_JSON);
    surface.panel_menu[0].label_en += " (test)";
    const adapted = mergeLegacySurfaceAdapter(AppRegistrationSchema.parse(oldSkinexa), surface);
    assert.notEqual(adapted.digest, oldDigest);
    const promotedRegs = [...bundled];
    promotedRegs[skinexaIdx] = adapted.registration;
    const promotedApprovals = {
      ...approvals,
      apps: approvals.apps.map((a) =>
        a.slug === "skinexa"
          ? {
              ...a,
              versions: [
                ...a.versions.map((v) => ({ ...v, state: "superseded" })),
                {
                  appVersionId: newVersionId,
                  digest: adapted.digest,
                  label: `skinexa-v1.19.1+registration.${adapted.digest.slice(0, 12)}+readers.20261213`,
                  state: "active",
                  record: "docs/operations/promotions/README.md",
                },
              ],
            }
          : a,
      ),
    };

    const regsPath = join(dir, "app-registrations.json");
    const approvalsPath = join(dir, "app-registration-approvals.json");
    writeFileSync(regsPath, JSON.stringify(promotedRegs, null, 2));
    writeFileSync(approvalsPath, JSON.stringify(promotedApprovals, null, 2));

    const fakePlan = {
      profile: "atum.app-promotion-plan/1",
      kind: "successor",
      app: { id: oldSkinexa.appId, slug: "skinexa" },
      outgoing: { version_id: oldVersionId, manifest_digest: oldDigest },
      successor: {
        version_id: newVersionId,
        manifest_digest: adapted.digest,
        label: `skinexa-v1.19.1+registration.${adapted.digest.slice(0, 12)}+readers.20261213`,
      },
      observed: { outgoing: { version: { id: oldVersionId, manifest_digest: oldDigest } } },
      expected: {
        version: {
          id: newVersionId,
          version: `skinexa-v1.19.1+registration.${adapted.digest.slice(0, 12)}+readers.20261213`,
          manifest_digest: adapted.digest,
        },
      },
    };
    const planSha = sha256Hex(JSON.stringify(fakePlan));

    const result = verifyRollbackTree({
      plan: fakePlan,
      planSha256: planSha,
      registrationsPath: regsPath,
      approvalsPath,
      readCommitRegistrations: () => JSON.stringify(bundled),
    });

    assert.equal(result.passed, true);
    assert.equal(result.plan_sha256, planSha);
    assert.equal(result.restored_digest, oldDigest);
    assert.equal(result.registration_check_passed, true);
    assert.equal(result.approvals_test_passed, true);
    assert.match(result.tree_digest, /^[0-9a-f]{64}$/u);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1-1: deployed-Shell proof enforces builder record, project/domain/Ready binding, deployment-bound override, and postcommit catalog check", async () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-shell-proof-test-"));
  try {
    const reg = makeSyntheticRegistration();
    const targetDigest = appRegistrationDigest(reg);
    const sha = "a".repeat(40);
    const dpl = "dpl_AbCdEf123456";
    const recordPath = join(dir, "deploy.json");
    writeFileSync(recordPath, JSON.stringify(makeBuilderDeployRecord({ deploymentId: dpl, commit: sha })));

    // 1. Passing full proof (no override)
    const proof = await verifyDeployedShellProof({
      slug: "river",
      targetDigest,
      shellCommit: sha,
      shellDeployment: dpl,
      deploymentRecordPath: recordPath,
      readCommitRegistrations: () => JSON.stringify([reg]),
      execInspect: () => `  id        ${dpl}\n  status    Ready\n  aliases   ${DEFAULT_SHELL_DOMAIN}`,
      execDeploymentInspect: () => ({
        id: dpl,
        projectId: DEFAULT_VERCEL_PROJECT_ID,
        readyState: "READY",
        aliases: [DEFAULT_SHELL_DOMAIN],
      }),
      execEnvList: () => "NEXT_PUBLIC_SUPABASE_URL   Production\n",
    });
    assert.equal(proof.override_state, "absent");
    assert.equal(proof.shell_deployment, dpl);
    assert.equal(proof.vercel_project_id, DEFAULT_VERCEL_PROJECT_ID);

    // 2. Rejects hand-crafted non-builder JSON record lacking profile/project/override attestation
    const handCraftedPath = join(dir, "handcrafted.json");
    writeFileSync(handCraftedPath, JSON.stringify({ deployment_id: dpl, commit: sha }));
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: handCraftedPath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execInspect: () => `  id ${dpl}\n  status Ready`,
          execEnvList: () => "",
        }),
      /shell_proof_invalid_record/,
    );

    // 3. Rejects wrong Vercel project ID
    const wrongProjPath = join(dir, "wrong-proj.json");
    writeFileSync(
      wrongProjPath,
      JSON.stringify(makeBuilderDeployRecord({ deploymentId: dpl, commit: sha, projectId: "prj_WrongProject999" })),
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: wrongProjPath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execInspect: () => `  id ${dpl}\n  status Ready`,
          execEnvList: () => "",
        }),
      /shell_proof_record_project_mismatch/,
    );

    // 4. Rejects non-Ready inspect status or failed domain inspect
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: recordPath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execInspect: () => `  id ${dpl}\n  status Error`,
          execEnvList: () => "",
        }),
      /shell_proof_inspect_not_ready/,
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: recordPath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execInspect: () => {
            throw new Error("domain inspect error");
          },
          execEnvList: () => "",
        }),
      /shell_proof_inspect_failed/,
    );

    // 5. Rejects STALE deployment-bound override (e.g. promoted predecessor retaining a different override)
    //    even when live project env has NO override!
    const staleOverrideRecordPath = join(dir, "stale-override.json");
    writeFileSync(
      staleOverrideRecordPath,
      JSON.stringify(
        makeBuilderDeployRecord({
          deploymentId: dpl,
          commit: sha,
          override: {
            present: true,
            defined: true,
            source: "deploy_env_pull_id",
            bound_deployment_id: dpl,
            sha256: "e".repeat(64),
            slug_digests: { river: "0".repeat(64) },
          },
        }),
      ),
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: staleOverrideRecordPath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execInspect: () => `  id ${dpl}\n  status Ready`,
          execEnvList: () => "NEXT_PUBLIC_SUPABASE_URL   Production\n",
        }),
      /shell_proof_override_mismatch/,
    );

    // 6. Rejects UNREADABLE / defined-empty live override (NEVER silently falls back to bundled registrations!)
    assert.throws(() => verifyOverrideRegistrationsJson("", "river", targetDigest), /shell_proof_override_invalid_json/);
    assert.throws(() => verifyOverrideRegistrationsJson("{not-json", "river", targetDigest), /shell_proof_override_invalid_json/);
    assert.throws(() => verifyOverrideRegistrationsJson(undefined, "river", targetDigest), /shell_proof_override_unreadable/);
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: recordPath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execInspect: () => `  id ${dpl}\n  status Ready`,
          execEnvList: () => "ATUM_APP_REGISTRATIONS_JSON  Encrypted  Production\n",
          execEnvPullOverrideJson: () => "",
        }),
      /shell_proof_override_invalid_json/,
    );

    // 7. Passing proof with matching deployment-bound + live override
    const matchedOverrideRecordPath = join(dir, "matched-override.json");
    const overrideJson = JSON.stringify([reg]);
    writeFileSync(
      matchedOverrideRecordPath,
      JSON.stringify(
        makeBuilderDeployRecord({
          deploymentId: dpl,
          commit: sha,
          override: {
            present: true,
            defined: true,
            source: "deploy_env_pull_id",
            bound_deployment_id: dpl,
            sha256: sha256Hex(overrideJson),
            slug_digests: { river: targetDigest },
          },
        }),
      ),
    );
    const matchedProof = await verifyDeployedShellProof({
      slug: "river",
      targetDigest,
      shellCommit: sha,
      shellDeployment: dpl,
      deploymentRecordPath: matchedOverrideRecordPath,
      readCommitRegistrations: () => JSON.stringify([reg]),
      execInspect: () => `  id ${dpl}\n  status Ready`,
      execEnvList: () => "ATUM_APP_REGISTRATIONS_JSON  Encrypted  Production\n",
      execEnvPullOverrideJson: () => overrideJson,
    });
    assert.equal(matchedProof.override_state, "matched");

    // 8. Postcommit catalog verification: omitted, omitted-app, mismatched version, mismatched digest, and passing!
    const versionId = "44444444-4444-4444-8444-444444444444";
    const omittedProbe = await verifyPostcommitCatalog({
      slug: "river",
      appId: reg.appId,
      expectedVersionId: versionId,
      expectedDigest: targetDigest,
    });
    assert.equal(omittedProbe.verified, false);
    assert.equal(omittedProbe.status, "pending_verification");

    const omittedApp = await verifyPostcommitCatalog({
      slug: "river",
      appId: reg.appId,
      expectedVersionId: versionId,
      expectedDigest: targetDigest,
      probeCatalog: async () => ({ apps: [] }),
    });
    assert.equal(omittedApp.verified, false);
    assert.equal(omittedApp.reason, "catalog_app_omitted");

    const wrongVersion = await verifyPostcommitCatalog({
      slug: "river",
      appId: reg.appId,
      expectedVersionId: versionId,
      expectedDigest: targetDigest,
      probeCatalog: async () => ({
        apps: [{ app: "river", app_id: reg.appId, app_version_id: "22222222-2222-4222-8222-222222222222" }],
      }),
    });
    assert.equal(wrongVersion.verified, false);
    assert.equal(wrongVersion.reason, "catalog_version_mismatch");

    const wrongDigest = await verifyPostcommitCatalog({
      slug: "river",
      appId: reg.appId,
      expectedVersionId: versionId,
      expectedDigest: targetDigest,
      probeCatalog: async () => ({
        apps: [{ app: "river", app_id: reg.appId, app_version_id: versionId, manifest_digest: "0".repeat(64) }],
      }),
    });
    assert.equal(wrongDigest.verified, false);
    assert.equal(wrongDigest.reason, "catalog_digest_mismatch");

    const okCatalog = await verifyPostcommitCatalog({
      slug: "river",
      appId: reg.appId,
      expectedVersionId: versionId,
      expectedDigest: targetDigest,
      probeCatalog: async () => ({
        apps: [
          {
            app: "river",
            app_id: reg.appId,
            app_version_id: versionId,
            manifest_digest: targetDigest,
            availability: "available",
          },
        ],
      }),
    });
    assert.equal(okCatalog.verified, true);
    assert.equal(okCatalog.status, "verified");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1-4: psql never puts DB URL or password in argv, sanitizes spawn errors, and cleans up mode-0600 PGPASSFILE", () => {
  const secretPw = "SuperSecretPass_987654!";
  const secretUrl = `postgresql://app_user:${encodeURIComponent(secretPw)}@db.example.internal:5432/atum_prod?sslmode=require`;

  let capturedArgs = null;
  let capturedEnv = null;
  let pgpassPathSeen = null;
  let pgpassMode = null;
  let pgpassContent = null;

  const out = runPsql({
    dbUrl: secretUrl,
    args: ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1"],
    input: "SELECT 1;",
    execFileSyncImpl: (_bin, args, opts) => {
      capturedArgs = args;
      capturedEnv = opts.env;
      pgpassPathSeen = opts.env.PGPASSFILE;
      if (pgpassPathSeen) {
        pgpassMode = statSync(pgpassPathSeen).mode & 0o777;
        pgpassContent = readFileSync(pgpassPathSeen, "utf8");
      }
      return "1\n";
    },
  });

  assert.equal(out, "1\n");
  // argv NEVER contains the connection URL or password
  for (const arg of capturedArgs) {
    assert.equal(arg.includes(secretPw), false);
    assert.equal(arg.includes("postgres://"), false);
    assert.equal(arg.includes("postgresql://"), false);
  }
  assert.equal(capturedEnv.PGHOST, "db.example.internal");
  assert.equal(capturedEnv.PGPORT, "5432");
  assert.equal(capturedEnv.PGUSER, "app_user");
  assert.equal(capturedEnv.PGDATABASE, "atum_prod");
  assert.equal(capturedEnv.PGSSLMODE, "require");
  assert.equal(capturedEnv.PGPASSWORD, undefined);
  assert.equal(capturedEnv.DATABASE_URL, undefined);
  assert.ok(pgpassPathSeen);
  assert.equal(pgpassMode, 0o600);
  assert.equal(pgpassContent, `db.example.internal:5432:atum_prod:app_user:${secretPw}\n`);
  // Cleaned up in finally!
  assert.equal(existsSync(pgpassPathSeen), false);

  // Failed child launch WITHOUT stderr (e.g. ENOENT where error.message holds command/URL) MUST NOT leak credentials!
  let caughtMsg = "";
  try {
    runPsql({
      dbUrl: secretUrl,
      args: ["-X"],
      input: "SELECT 1;",
      execFileSyncImpl: () => {
        const err = new Error(`spawnSync psql ENOENT ${secretUrl} password=${secretPw}`);
        err.code = "ENOENT";
        throw err;
      },
    });
  } catch (error) {
    caughtMsg = error.message;
  }
  assert.ok(caughtMsg.includes("ENOENT"));
  assert.equal(caughtMsg.includes(secretPw), false);
  assert.equal(caughtMsg.includes(secretUrl), false);
  assert.equal(caughtMsg.includes("db.example.internal"), false);

  // Sanitizer scrubs literal secrets, URLs, JWTs, bearer tokens
  const scrubbed = sanitizeSecretText(
    `failed on ${secretUrl} with Bearer tok_abc123 and eyJhbGciOiJIUzI1NiJ9.payload.sig and customSecretVal`,
    ["customSecretVal"],
  );
  assert.equal(scrubbed.includes(secretPw), false);
  assert.equal(scrubbed.includes("payload"), false);
  assert.equal(scrubbed.includes("tok_abc123"), false);
  assert.equal(scrubbed.includes("customSecretVal"), false);
});

test("P1-4: with-shell-prod-env.sh requires values from pulled file (never ambient env), checks project-ref, and redacts arbitrary secrets", () => {
  const wrapper = resolve(REPO_ROOT, "scripts/ops/with-shell-prod-env.sh");
  execFileSync("bash", ["-n", wrapper], { cwd: REPO_ROOT });

  const dir = mkdtempSync(join(tmpdir(), "atum-env-wrapper-test-"));
  try {
    // 1. Good pulled file with arbitrary non-JWT service secret -> redacted by literal value!
    const goodEnv = join(dir, "good.env");
    const arbitrarySecret = "plain_arbitrary_key_99887766";
    writeFileSync(
      goodEnv,
      `NEXT_PUBLIC_SUPABASE_URL="https://fixtureprojectref000.supabase.co"\nSUPABASE_SERVICE_ROLE_KEY="${arbitrarySecret}"\n`,
    );
    chmodSync(goodEnv, 0o600);

    const out = execFileSync(
      "bash",
      [wrapper, "--", "sh", "-c", 'echo "url=$NEXT_PUBLIC_SUPABASE_URL key=$SUPABASE_SERVICE_ROLE_KEY"'],
      {
        cwd: REPO_ROOT,
        encoding: "utf8",
        env: { ...process.env, ATUM_PREPULLED_PROD_ENV_FILE: goodEnv, ATUM_OPS_TMPDIR: dir },
      },
    );
    assert.match(out, /url=https:\/\/fixtureprojectref000\.supabase\.co/);
    assert.match(out, /key=<redacted>/);
    assert.equal(out.includes(arbitrarySecret), false);

    // 2. Pulled file missing SUPABASE_SERVICE_ROLE_KEY MUST fail even when set in ambient env!
    const incompleteEnv = join(dir, "incomplete.env");
    writeFileSync(incompleteEnv, 'NEXT_PUBLIC_SUPABASE_URL="https://fixtureprojectref000.supabase.co"\n');
    chmodSync(incompleteEnv, 0o600);
    assert.throws(
      () =>
        execFileSync("bash", [wrapper, "--", "true"], {
          cwd: REPO_ROOT,
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
          env: {
            ...process.env,
            NEXT_PUBLIC_SUPABASE_URL: "https://fixtureprojectref000.supabase.co",
            SUPABASE_SERVICE_ROLE_KEY: "ambient_should_never_be_inherited",
            ATUM_PREPULLED_PROD_ENV_FILE: incompleteEnv,
            ATUM_OPS_TMPDIR: dir,
          },
        }),
      /MISSING_ENV/,
    );

    // 3. --require-registrations-override fails even if ATUM_APP_REGISTRATIONS_JSON is set in ambient env!
    assert.throws(
      () =>
        execFileSync("bash", [wrapper, "--require-registrations-override", "--", "true"], {
          cwd: REPO_ROOT,
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
          env: {
            ...process.env,
            ATUM_APP_REGISTRATIONS_JSON: "[{\"ambient\":true}]",
            ATUM_PREPULLED_PROD_ENV_FILE: goodEnv,
            ATUM_OPS_TMPDIR: dir,
          },
        }),
      /MISSING_OVERRIDE/,
    );

    // 4. Wrong project ref refused
    const wrongEnv = join(dir, "wrong.env");
    writeFileSync(
      wrongEnv,
      'NEXT_PUBLIC_SUPABASE_URL="https://wrongprojectref.supabase.co"\nSUPABASE_SERVICE_ROLE_KEY="sb_secret_12345"\n',
    );
    chmodSync(wrongEnv, 0o600);
    assert.throws(
      () =>
        execFileSync("bash", [wrapper, "--", "true"], {
          cwd: REPO_ROOT,
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
          env: { ...process.env, ATUM_PREPULLED_PROD_ENV_FILE: wrongEnv, ATUM_OPS_TMPDIR: dir },
        }),
      /WRONG_PROJECT/,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1-4: idempotent look handler checks published head AND pending_review, enforces same-target binding, and never misreports pending_review as published", () => {
  const targetDigest = "a".repeat(64);
  const oldDigest = "b".repeat(64);
  const packId = "55555555-5555-4555-8555-555555555555";
  const prodDbUrl = `postgresql://postgres:pw@db.${DEFAULT_SUPABASE_PROD_PROJECT_REF}.supabase.co:5432/postgres`;
  const stagingDbUrl = "postgresql://postgres:pw@db.fixtureprojectref002.supabase.co:5432/postgres";
  const poolerProdDbUrl = `postgresql://postgres.${DEFAULT_SUPABASE_PROD_PROJECT_REF}:pw@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres`;

  // 0. Target-binding checks: same-project direct & pooler URLs pass; mismatched project or loopback->prod refused BEFORE import!
  assert.equal(extractSupabaseProjectRefFromDbUrl(prodDbUrl).projectRef, DEFAULT_SUPABASE_PROD_PROJECT_REF);
  assert.equal(extractSupabaseProjectRefFromDbUrl(poolerProdDbUrl).projectRef, DEFAULT_SUPABASE_PROD_PROJECT_REF);
  assert.equal(
    assertLookTargetMatchesDbUrl({ dbUrl: poolerProdDbUrl, lookProjectRef: DEFAULT_SUPABASE_PROD_PROJECT_REF }).projectRef,
    DEFAULT_SUPABASE_PROD_PROJECT_REF,
  );
  assert.throws(
    () => assertLookTargetMatchesDbUrl({ dbUrl: stagingDbUrl, lookProjectRef: DEFAULT_SUPABASE_PROD_PROJECT_REF }),
    /look_target_mismatch/,
  );
  assert.throws(
    () =>
      assertLookTargetMatchesDbUrl({
        dbUrl: "postgresql://postgres@127.0.0.1:5432/postgres",
        lookProjectRef: DEFAULT_SUPABASE_PROD_PROJECT_REF,
      }),
    /look_target_mismatch/,
  );

  let mismatchedImportCalls = 0;
  const refusedMismatch = applyLookPackIdempotent({
    slug: "river",
    appId: "11111111-1111-4111-8111-111111111111",
    packPath: "look.json",
    dbUrl: stagingDbUrl,
    lookProjectRef: DEFAULT_SUPABASE_PROD_PROJECT_REF,
    dryRunLook: () => ({ state: "dry_run", pack: { digest: targetDigest } }),
    readLookState: () => ({ published: null, pending_reviews: [] }),
    applyLook: () => {
      mismatchedImportCalls += 1;
      return { state: { state: "published" }, pack: { pack_id: packId, version: 1, digest: targetDigest } };
    },
  });
  assert.equal(mismatchedImportCalls, 0, "mismatched target environment must be refused BEFORE invoking importer");
  assert.equal(refusedMismatch.status, "not_applied");
  assert.equal(refusedMismatch.published, false);
  assert.match(refusedMismatch.error, /look_target_mismatch/);

  // 1. P-2 retry when live published head ALREADY matches target -> skips duplicate import (`already_published`)!
  let applyCalls = 0;
  const skipped = applyLookPackIdempotent({
    slug: "river",
    appId: "11111111-1111-4111-8111-111111111111",
    packPath: "look.json",
    dbUrl: prodDbUrl,
    lookProjectRef: DEFAULT_SUPABASE_PROD_PROJECT_REF,
    dryRunLook: () => ({ state: "dry_run", pack: { digest: targetDigest } }),
    readLookState: () => ({ published: { pack_id: packId, version: 3, digest: targetDigest }, pending_reviews: [] }),
    applyLook: () => {
      applyCalls += 1;
      return { state: { state: "published" }, pack: { pack_id: packId, version: 4, digest: targetDigest } };
    },
  });
  assert.equal(applyCalls, 0, "must NOT re-import when live head already matches target digest");
  assert.equal(skipped.status, "already_published");
  assert.equal(skipped.state, "published");
  assert.equal(skipped.published, true);
  assert.equal(skipped.verified_digest, targetDigest);
  assert.equal(skipped.imported, false);

  // 2. Import runs when head differs, and succeeds as `published` when post-import head digest matches
  let dbState = { published: { pack_id: packId, version: 2, digest: oldDigest }, pending_reviews: [] };
  let importCount = 0;
  const applied = applyLookPackIdempotent({
    slug: "river",
    appId: "11111111-1111-4111-8111-111111111111",
    packPath: "look.json",
    dbUrl: prodDbUrl,
    lookProjectRef: DEFAULT_SUPABASE_PROD_PROJECT_REF,
    dryRunLook: () => ({ state: "dry_run", pack: { digest: targetDigest } }),
    readLookState: () => dbState,
    applyLook: () => {
      importCount += 1;
      dbState = { published: { pack_id: packId, version: 3, digest: targetDigest }, pending_reviews: [] };
      return { state: { state: "published" }, pack: dbState.published };
    },
  });
  assert.equal(importCount, 1);
  assert.equal(applied.status, "published");
  assert.equal(applied.state, "published");
  assert.equal(applied.published, true);
  assert.equal(applied.verified_digest, targetDigest);
  assert.equal(applied.imported, true);

  // 3. Pending submission (new art): TWO calls invoke the importer ONCE (NOT twice!),
  //    reporting `pending_review` then `already_pending_review` — NEVER claiming `published`!
  let pendingDbState = { published: { pack_id: packId, version: 2, digest: oldDigest }, pending_reviews: [] };
  let pendingImportCalls = 0;
  const firstPending = applyLookPackIdempotent({
    slug: "river",
    appId: "11111111-1111-4111-8111-111111111111",
    packPath: "look.json",
    dbUrl: prodDbUrl,
    lookProjectRef: DEFAULT_SUPABASE_PROD_PROJECT_REF,
    dryRunLook: () => ({ state: "dry_run", pack: { digest: targetDigest } }),
    readLookState: () => pendingDbState,
    applyLook: () => {
      pendingImportCalls += 1;
      const submittedPack = { pack_id: packId, version: 3, digest: targetDigest };
      pendingDbState = {
        published: { pack_id: packId, version: 2, digest: oldDigest },
        pending_reviews: [
          {
            pack_id: packId,
            publisher_kind: "app",
            app_id: "11111111-1111-4111-8111-111111111111",
            version: 3,
            published: submittedPack,
          },
        ],
      };
      return { state: { state: "pending_review", pack_id: packId, version: 3 }, pack: submittedPack };
    },
  });
  assert.equal(pendingImportCalls, 1);
  assert.equal(firstPending.status, "pending_review");
  assert.equal(firstPending.state, "pending_review");
  assert.equal(firstPending.published, false, "pending_review must NEVER be misreported as published");
  assert.equal(firstPending.imported, true);
  assert.equal(firstPending.version, 3);

  const secondPending = applyLookPackIdempotent({
    slug: "river",
    appId: "11111111-1111-4111-8111-111111111111",
    packPath: "look.json",
    dbUrl: prodDbUrl,
    lookProjectRef: DEFAULT_SUPABASE_PROD_PROJECT_REF,
    dryRunLook: () => ({ state: "dry_run", pack: { digest: targetDigest } }),
    readLookState: () => pendingDbState,
    applyLook: () => {
      pendingImportCalls += 1;
      return { state: { state: "pending_review", pack_id: packId, version: 4 }, pack: { pack_id: packId, version: 4, digest: targetDigest } };
    },
  });
  assert.equal(pendingImportCalls, 1, "retry against matching pending_review MUST NOT invoke importer a second time");
  assert.equal(secondPending.status, "already_pending_review");
  assert.equal(secondPending.state, "pending_review");
  assert.equal(secondPending.published, false, "already_pending_review must NEVER be misreported as published");
  assert.equal(secondPending.imported, false);
  assert.equal(secondPending.version, 3);

  // 4. Fails loudly when post-import DB has NEITHER matching published head NOR matching pending_review
  const mismatched = applyLookPackIdempotent({
    slug: "river",
    appId: "11111111-1111-4111-8111-111111111111",
    packPath: "look.json",
    dbUrl: prodDbUrl,
    lookProjectRef: DEFAULT_SUPABASE_PROD_PROJECT_REF,
    dryRunLook: () => ({ state: "dry_run", pack: { digest: targetDigest } }),
    readLookState: () => ({ published: { pack_id: packId, version: 2, digest: oldDigest }, pending_reviews: [] }),
    applyLook: () => ({ state: { state: "pending_review" }, pack: { pack_id: packId, version: 3, digest: targetDigest } }),
  });
  assert.equal(mismatched.status, "not_applied");
  assert.equal(mismatched.published, false);
  assert.match(mismatched.message, /state mismatch/);
  assert.equal(mismatched.observed_digest, oldDigest);
});

test("P1-5: pre-mutation receipt validation, exact reapply recovery token, and concurrent receipt appends lose zero entries", async () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-receipt-p15-test-"));
  try {
    const planSha = "a".repeat(64);
    const O = "22222222-2222-4222-8222-222222222222";
    const S = "44444444-4444-4444-8444-444444444444";

    // 1. Pre-mutation validation catches corrupt JSON and wrong plan_sha256 before DB write
    const corruptPath = join(dir, "corrupt.receipt.json");
    writeFileSync(corruptPath, "{broken-json");
    assert.throws(() => validateReceiptBeforeMutation(corruptPath, planSha), /receipt_invalid/);

    const otherPlanPath = join(dir, "other.receipt.json");
    appendReceipt(otherPlanPath, "b".repeat(64), { seq: 1 });
    assert.throws(() => validateReceiptBeforeMutation(otherPlanPath, planSha), /receipt_plan_mismatch/);

    const cycleReceiptPath = join(dir, "cycle.receipt.json");
    assert.equal(validateReceiptBeforeMutation(cycleReceiptPath, planSha), true);

    // 2. Exact cycle & recovery token across reapply (P-1 -> R-1 -> lost-ack P-3 -> retry P-2 -> idempotent P-2)
    const c1 = recordReceiptAtomically({
      receiptPath: cycleReceiptPath,
      planSha256: planSha,
      op: "promote",
      transition: "promote_insert",
      written: true,
      outgoingVersionId: O,
      successorVersionId: S,
      buildEntry: (info) => ({ op: "promote", transition: "promote_insert", written: true, ...info }),
    });
    assert.equal(c1.cycleInfo.recovered, false);
    assert.equal(c1.cycleInfo.cycle_index, 1);
    assert.equal(
      c1.cycleInfo.transition_token,
      buildTransitionToken({ planSha256: planSha, op: "promote", fromVersionId: O, targetVersionId: S, cycleIndex: 1 }),
    );

    const c2 = recordReceiptAtomically({
      receiptPath: cycleReceiptPath,
      planSha256: planSha,
      op: "rollback",
      transition: "rollback_repin",
      written: true,
      outgoingVersionId: O,
      successorVersionId: S,
      buildEntry: (info) => ({ op: "rollback", transition: "rollback_repin", written: true, ...info }),
    });
    assert.equal(c2.cycleInfo.recovered, false);
    assert.equal(c2.cycleInfo.cycle_index, 2);

    // Now suppose P-3 (reapply O -> S) committed in DB, but lost its ack (no receipt entry written!).
    // Next `apply` sees DB at S -> classifies `already_promoted` (written=false).
    // MUST detect `recovered: true` with `cycle_index: 3` (NEVER false-matching Cycle 1's promote_insert!)
    const c3 = recordReceiptAtomically({
      receiptPath: cycleReceiptPath,
      planSha256: planSha,
      op: "promote",
      transition: "already_promoted",
      written: false,
      outgoingVersionId: O,
      successorVersionId: S,
      buildEntry: (info) => ({ op: "promote", transition: "already_promoted", written: false, ...info }),
    });
    assert.equal(c3.cycleInfo.recovered, true, "reapply lost-ack must be detected as recovered=true despite earlier cycle 1 promote");
    assert.equal(c3.cycleInfo.cycle_index, 3);
    assert.notEqual(c3.cycleInfo.transition_token, c1.cycleInfo.transition_token);

    // Subsequent routine retry of P-2 sees cycle 3 already acknowledged -> recovered: false!
    const c4 = recordReceiptAtomically({
      receiptPath: cycleReceiptPath,
      planSha256: planSha,
      op: "promote",
      transition: "already_promoted",
      written: false,
      outgoingVersionId: O,
      successorVersionId: S,
      buildEntry: (info) => ({ op: "promote", transition: "already_promoted", written: false, ...info }),
    });
    assert.equal(c4.cycleInfo.recovered, false);
    assert.equal(c4.cycleInfo.acknowledged_transition_token, c3.cycleInfo.transition_token);

    // Sanity check pure function directly for R-3 (not_applied)
    const r3Info = computeCycleAndRecovery({
      existingEntries: [],
      planSha256: planSha,
      op: "rollback",
      transition: "not_applied",
      written: false,
      outgoingVersionId: O,
      successorVersionId: S,
    });
    assert.equal(r3Info.recovered, false);

    // 3. Concurrent receipt appends across 8 parallel Node processes lose ZERO entries!
    const concurrentPath = join(dir, "concurrent.receipt.json");
    const workerCount = 8;
    const workerCode = `
      import { appendReceipt } from ${JSON.stringify(resolve(REPO_ROOT, "scripts/app-promote.mjs"))};
      const idx = Number(process.argv[1]);
      appendReceipt(${JSON.stringify(concurrentPath)}, ${JSON.stringify(planSha)}, { worker: idx, pid: process.pid });
    `;
    const workers = Array.from({ length: workerCount }, (_, idx) =>
      new Promise((resolveWorker, rejectWorker) => {
        const child = spawn(
          process.execPath,
          ["--conditions=react-server", "--experimental-strip-types", "--input-type=module", "-e", workerCode, String(idx)],
          { cwd: REPO_ROOT, stdio: ["ignore", "pipe", "pipe"] },
        );
        let stderr = "";
        child.stderr.on("data", (d) => {
          stderr += String(d);
        });
        child.on("close", (code) => {
          if (code === 0) resolveWorker();
          else rejectWorker(new Error(`worker ${idx} exited ${code}: ${stderr}`));
        });
      }),
    );
    await Promise.all(workers);

    const finalDoc = JSON.parse(readFileSync(concurrentPath, "utf8"));
    assert.equal(finalDoc.entries.length, workerCount, "all 8 concurrent receipt appends must be preserved");
    const workerIds = finalDoc.entries.map((e) => e.worker).sort((a, b) => a - b);
    assert.deepEqual(workerIds, [0, 1, 2, 3, 4, 5, 6, 7]);
    assert.equal(existsSync(`${concurrentPath}.lock`), false, "exclusive lockfile must be cleaned up");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("Git rollback helper restores BOTH app-registrations.json and app-registration-approvals.json (§3.4.6)", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-git-rollback-test-"));
  try {
    const bundled = JSON.parse(readFileSync(DEFAULT_REGISTRATIONS_PATH, "utf8"));
    const approvals = JSON.parse(readFileSync(DEFAULT_APPROVALS_PATH, "utf8"));
    const skinexaIdx = bundled.findIndex((e) => e.specialist.id === "skinexa");
    const oldSkinexa = bundled[skinexaIdx];
    const oldDigest = appRegistrationDigest(AppRegistrationSchema.parse(oldSkinexa));
    const oldVersionId = approvals.apps.find((a) => a.appId === oldSkinexa.appId)
      .versions.find((v) => v.state === "active" && v.digest === oldDigest).appVersionId;
    const newVersionId = "99999999-9999-4999-8999-999999999999";

    // Keep a distinct successor even after the original reader surface has shipped.
    const surface = structuredClone(SKINEXA_LEGACY_SURFACE_JSON);
    surface.panel_menu[0].label_en += " (test)";
    const adapted = mergeLegacySurfaceAdapter(AppRegistrationSchema.parse(oldSkinexa), surface);
    assert.notEqual(adapted.digest, oldDigest);
    const promotedRegs = [...bundled];
    promotedRegs[skinexaIdx] = adapted.registration;
    const promotedApprovals = {
      ...approvals,
      apps: approvals.apps.map((a) =>
        a.slug === "skinexa"
          ? {
              ...a,
              versions: [
                ...a.versions.map((v) => ({ ...v, state: "superseded" })),
                {
                  appVersionId: newVersionId,
                  digest: adapted.digest,
                  label: `skinexa-v1.19.1+registration.${adapted.digest.slice(0, 12)}+readers.20261213`,
                  state: "active",
                  record: "docs/operations/promotions/skinexa-readers-20261213.plan.json",
                },
              ],
            }
          : a,
      ),
    };

    const regsPath = join(dir, "app-registrations.json");
    const approvalsPath = join(dir, "app-registration-approvals.json");
    writeFileSync(regsPath, JSON.stringify(promotedRegs, null, 2));
    writeFileSync(approvalsPath, JSON.stringify(promotedApprovals, null, 2));

    const res = prepareGitRollbackState({
      slug: "skinexa",
      outgoingVersionId: oldVersionId,
      successorVersionId: newVersionId,
      outgoingDigest: oldDigest,
      shellCommit: "c".repeat(40),
      registrationsPath: regsPath,
      approvalsPath,
      readCommitRegistrations: () => JSON.stringify(bundled),
    });

    assert.equal(res.restored_digest, oldDigest);
    const afterRegs = JSON.parse(readFileSync(regsPath, "utf8")).map((e) => AppRegistrationSchema.parse(e));
    const afterApprovals = JSON.parse(readFileSync(approvalsPath, "utf8"));
    assert.equal(
      appRegistrationDigest(afterRegs.find((e) => e.specialist.id === "skinexa")),
      oldDigest,
    );
    const skinexaVersions = afterApprovals.apps.find((a) => a.slug === "skinexa").versions;
    assert.equal(skinexaVersions.find((v) => v.appVersionId === oldVersionId).state, "active");
    assert.equal(skinexaVersions.find((v) => v.appVersionId === newVersionId).state, "superseded");
    assert.deepEqual(
      checkBundledRegistrations(
        afterRegs.map((e) => ({ slug: e.specialist.id, appId: e.appId, digest: appRegistrationDigest(e) })),
        afterApprovals,
      ),
      [],
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("CLI enforces --first provider-unchanged refusal and transition classification (successor + first)", () => {
  assert.throws(
    () =>
      execFileSync(
        process.execPath,
        [
          "--conditions=react-server",
          "--experimental-strip-types",
          resolve(REPO_ROOT, "scripts/app-promote.mjs"),
          "plan",
          "skinexa",
          "--first",
          "--provider-unchanged",
        ],
        { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
      ),
    /first_provider_unchanged_forbidden/,
  );

  const O = "22222222-2222-4222-8222-222222222222";
  const S = "44444444-4444-4444-8444-444444444444";
  const X = "66666666-6666-4666-8666-666666666666";
  assert.deepEqual(classifyTransition("promote", O, O, S, { row_state: "absent", has_activation_history: false }), {
    transition: "promote_insert",
    isWrite: true,
  });
  assert.deepEqual(classifyTransition("promote", S, O, S, { row_state: "activated", has_activation_history: true }), {
    transition: "already_promoted",
    isWrite: false,
  });
  assert.deepEqual(classifyTransition("promote", O, O, S, { row_state: "activated", has_activation_history: true }), {
    transition: "promote_repin",
    isWrite: true,
  });
  assert.deepEqual(classifyTransition("rollback", S, O, S, { row_state: "activated", has_activation_history: true }), {
    transition: "rollback_repin",
    isWrite: true,
  });
  assert.deepEqual(classifyTransition("rollback", O, O, S, { row_state: "activated", has_activation_history: true }), {
    transition: "already_rolled_back",
    isWrite: false,
  });
  assert.deepEqual(classifyTransition("rollback", O, O, S, { row_state: "absent", has_activation_history: false }), {
    transition: "not_applied",
    isWrite: false,
  });

  // First-activation transitions F-1..F-5 and refusals
  assert.deepEqual(classifyFirstActivationTransition("activate", null, S, { row_state: "absent", has_activation_history: false }), {
    transition: "first_activate",
    isWrite: true,
  });
  assert.deepEqual(classifyFirstActivationTransition("promote", null, S, { row_state: "absent", has_activation_history: false }), {
    transition: "first_activate",
    isWrite: true,
  });
  assert.deepEqual(classifyFirstActivationTransition("activate", S, S, { row_state: "activated", has_activation_history: true }), {
    transition: "already_first_activated",
    isWrite: false,
  });
  assert.deepEqual(classifyFirstActivationTransition("activate", null, S, { row_state: "activated", has_activation_history: true }), {
    transition: "first_reactivate",
    isWrite: true,
  });
  assert.deepEqual(classifyFirstActivationTransition("rollback", S, S, { row_state: "activated", has_activation_history: true }), {
    transition: "first_rollback",
    isWrite: true,
  });
  assert.deepEqual(classifyFirstActivationTransition("rollback", null, S, { row_state: "activated", has_activation_history: true }), {
    transition: "already_first_rolled_back",
    isWrite: false,
  });
  assert.throws(
    () => classifyFirstActivationTransition("activate", X, S, { row_state: "absent", has_activation_history: false }),
    /third_pin/,
  );
  assert.throws(
    () => classifyFirstActivationTransition("activate", null, S, { row_state: "unactivated", has_activation_history: false }),
    /successor_unactivated/,
  );
  assert.throws(
    () => classifyFirstActivationTransition("activate", null, S, { row_state: "activated", has_activation_history: false }),
    /successor_history_missing/,
  );
  assert.throws(
    () => classifyFirstActivationTransition("rollback", null, S, { row_state: "absent", has_activation_history: false }),
    /context_drift/,
  );
  assert.throws(() => classifyTransition("promote", X, O, S, { row_state: "absent" }), /refused:third_pin/);
  assert.throws(
    () => classifyTransition("promote", O, O, S, { row_state: "unactivated", has_activation_history: false }),
    /refused:successor_unactivated/,
  );
  assert.throws(
    () => classifyTransition("promote", O, O, S, { row_state: "activated", has_activation_history: false }),
    /refused:successor_history_missing/,
  );
});

test("P0: rehearsal refuses non-loopback or target-colliding --local-db-url BEFORE any SQL and blocks direct seeding of non-ephemeral DBs", async () => {
  // 1. Non-loopback host rejected immediately
  assert.throws(
    () =>
      assertSafeLocalRehearsalDbUrl(
        `postgresql://postgres:pw@db.${DEFAULT_SUPABASE_PROD_PROJECT_REF}.supabase.co:5432/postgres`,
        "postgresql://postgres@127.0.0.1:55322/postgres",
      ),
    /local_rehearsal_non_loopback/,
  );
  assert.throws(
    () => assertSafeLocalRehearsalDbUrl("postgresql://postgres:pw@10.0.0.5:5432/postgres"),
    /local_rehearsal_non_loopback/,
  );

  // 2. Target DB collision rejected immediately (both exact match and loopback host alias localhost vs 127.0.0.1)
  assert.throws(
    () =>
      assertSafeLocalRehearsalDbUrl(
        "postgresql://postgres@127.0.0.1:55322/atum_target",
        "postgresql://postgres@127.0.0.1:55322/atum_target",
      ),
    /local_rehearsal_target_collision/,
  );
  assert.throws(
    () =>
      assertSafeLocalRehearsalDbUrl(
        "postgresql://postgres@localhost:55322/atum_target",
        "postgresql://postgres@127.0.0.1:55322/atum_target",
      ),
    /local_rehearsal_target_collision/,
  );

  // 3. Valid distinct loopback template DB accepted
  const safe = assertSafeLocalRehearsalDbUrl(
    "postgresql://postgres@127.0.0.1:55322/atum_template",
    "postgresql://postgres@127.0.0.1:55322/atum_target",
  );
  assert.equal(safe.loopback, true);
  assert.equal(safe.database, "atum_template");

  // 4. Direct call to seedLocalRehearsalDatabase refuses non-ephemeral DB name before invoking psql
  const reg = makeSyntheticRegistration();
  const digest = appRegistrationDigest(reg);
  const minimalPlan = {
    profile: "atum.app-promotion-plan/1",
    kind: "successor",
    app: { id: reg.appId, slug: "river" },
    outgoing: { version_id: "22222222-2222-4222-8222-222222222222", manifest_digest: digest },
    successor: { version_id: "44444444-4444-4444-8444-444444444444", manifest_digest: digest, label: "river-v2" },
    observed: { outgoing: { version: { id: "22222222-2222-4222-8222-222222222222", manifest_digest: digest } } },
    expected: { version: { id: "44444444-4444-4444-8444-444444444444", version: "river-v2", manifest_digest: digest } },
    sql_body_sha256: sha256Hex(readFileSync(DEFAULT_SQL_BODY_PATH)),
  };
  assert.throws(
    () => seedLocalRehearsalDatabase({ dbUrl: "postgresql://postgres@127.0.0.1:55322/postgres", plan: minimalPlan }),
    /refused:seed_requires_ephemeral_rehearsal_db/,
  );

  // 5. runPlanSpecificLocalSequence refuses target-colliding or non-loopback --local-db-url BEFORE executing any SQL
  await assert.rejects(
    () =>
      runPlanSpecificLocalSequence({
        plan: minimalPlan,
        planSha256: sha256Hex(JSON.stringify(minimalPlan)),
        localDbUrl: "postgresql://postgres@127.0.0.1:1/target_db",
        targetDbUrl: "postgresql://postgres@localhost:1/target_db",
      }),
    /local_rehearsal_target_collision/,
  );
  await assert.rejects(
    () =>
      runPlanSpecificLocalSequence({
        plan: minimalPlan,
        planSha256: sha256Hex(JSON.stringify(minimalPlan)),
        localDbUrl: "postgresql://postgres@prod.example.internal:5432/postgres",
        targetDbUrl: "postgresql://postgres@127.0.0.1:1/target_db",
      }),
    /local_rehearsal_non_loopback/,
  );

  // 6. CLI `rehearse` refuses target-colliding --local-db-url BEFORE connecting to any DB (unreachable port 1!)
  const dir = mkdtempSync(join(tmpdir(), "atum-rehearse-p0-cli-"));
  try {
    const planFile = join(dir, "minimal.plan.json");
    writeFileSync(planFile, `${JSON.stringify(minimalPlan, null, 2)}\n`);
    assert.throws(
      () =>
        execFileSync(
          process.execPath,
          [
            "--conditions=react-server",
            "--experimental-strip-types",
            resolve(REPO_ROOT, "scripts/app-promote.mjs"),
            "rehearse",
            planFile,
            "--db-url",
            "postgresql://postgres@127.0.0.1:1/prod_like",
            "--local-db-url",
            "postgresql://postgres@localhost:1/prod_like",
          ],
          { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
        ),
      /local_rehearsal_target_collision/,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// Intercept only in the test process, as in the builder test.
function interceptRuntimeEnvPull(t, server) {
  const realFetch = globalThis.fetch;
  t.mock.method(globalThis, "fetch", (input, options) => {
    const url = new URL(input);
    assert.equal(url.origin, "https://api.vercel.com");
    assert.equal(options.redirect, "error");
    assert.ok(options.signal instanceof AbortSignal);
    return realFetch("http://127.0.0.1:" + server.address().port + url.pathname + url.search, options);
  });
}

test("P1-2: real subprocess vercel CLI stub emitting Vercel 59.11.2 output on stderr (empty stdout) parses ID, Ready, project, and aliases, and reads runtime env directly via HTTP", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "atum-vercel-stderr-test-"));
  const seenApiRequests = [];
  const authToken = "vercel-local-cli-token-p12";
  const mockVercelApi = createHttpServer((req, res) => {
    seenApiRequests.push({ url: req.url, authorization: req.headers.authorization });
    // Simulate a READY `--prebuilt` Prod Shell deployment on `/v13/deployments/<dpl>`:
    // `env` lists runtime env key names without `ATUM_APP_REGISTRATIONS_JSON`.
    res.writeHead(200, { "content-type": "application/json" });
    res.end(
      JSON.stringify({
        id: "dpl_RealCli59Stderr",
        readyState: "READY",
        target: "production",
        projectId: DEFAULT_VERCEL_PROJECT_ID,
        env: ["NEXT_PUBLIC_SUPABASE_URL"],
      }),
    );
  });
  await new Promise((resolveListen) => mockVercelApi.listen(0, "127.0.0.1", resolveListen));
  interceptRuntimeEnvPull(t, mockVercelApi);
  try {
    const reg = makeSyntheticRegistration();
    const targetDigest = appRegistrationDigest(reg);
    const sha = "c".repeat(40);
    const dpl = "dpl_RealCli59Stderr";
    const deployUrl = "https://atum-shell-real59.vercel.app";

    // Fake `vercel` executable matching exact Vercel CLI 59.11.2 stderr stream & formatting
    const fakeVercel = join(dir, "vercel");
    const callLog = join(dir, "calls.log");
    writeFileSync(
      fakeVercel,
      [
        `#!${process.execPath}`,
        'import { appendFileSync } from "node:fs";',
        `const callLog = ${JSON.stringify(callLog)};`,
        'const args = process.argv.slice(2);',
        `if (process.env.XDG_DATA_HOME !== ${JSON.stringify(dir)}) process.exit(3);`,
        'appendFileSync(callLog, JSON.stringify(args) + "\\n");',
        'if (args[0] === "inspect") {',
        '  const target = args[1];',
        `  if (target === ${JSON.stringify(dpl)} || target === ${JSON.stringify(DEFAULT_SHELL_DOMAIN)}) {`,
        '    process.stderr.write(',
        `      'Fetched deployment "atum-shell-real59.vercel.app" in minh-nguyens-projects-3a747261 [120ms]\\n\\n'`,
        '      + "  General\\n\\n"',
        `      + "    \\x1b[36mid\\x1b[39m\\t\\t${dpl}\\n"`,
        '      + "    \\x1b[36mname\\x1b[39m\\tatum-shell\\n"',
        '      + "    \\x1b[36mtarget\\x1b[39m\\tproduction\\n"',
        '      + "    \\x1b[36mstatus\\x1b[39m\\t\\x1b[32m\\u25cf \\x1b[39mReady\\n"',
        `      + "    \\x1b[36murl\\x1b[39m\\t\\t${deployUrl}\\n\\n"`,
        '      + "  Aliases\\n\\n"',
        `      + "    \\x1b[90m\\u2576\\x1b[39m https://${DEFAULT_SHELL_DOMAIN}\\n\\n"`,
        '    );',
        '    // Explicitly empty stdout, just like Vercel CLI 59.11.2 human-readable inspect!',
        '    process.exit(0);',
        '  }',
        '  process.stderr.write("Error: Deployment not found\\n");',
        '  process.exit(1);',
        '}',
        'process.exit(2);',
      ].join("\n"),
      "utf8",
    );
    chmodSync(fakeVercel, 0o755);

    mkdirSync(join(dir, "com.vercel.cli"));
    const authJsonPath = join(dir, "com.vercel.cli", "auth.json");
    writeFileSync(authJsonPath, JSON.stringify({ token: authToken }), { encoding: "utf8", mode: 0o600 });

    const recordPath = join(dir, "deploy.json");
    writeFileSync(
      recordPath,
      JSON.stringify({
        ...makeBuilderDeployRecord({ deploymentId: dpl, commit: sha }),
        deployment_url: deployUrl,
        alias_deployment_id: dpl,
        vercel_project_slug: "atum-shell",
        override: { present: false, defined: false, source: "deploy_env_pull_id", bound_deployment_id: dpl, sha256: null, slug_digests: {} },
      }),
    );

    // Run real subprocess inspect + direct runtime env HTTP path (NO execInspect / execDeploymentInspect / execEnvList mocks!)
    const proof = await verifyDeployedShellProof({
      slug: "river",
      targetDigest,
      shellCommit: sha,
      shellDeployment: dpl,
      deploymentRecordPath: recordPath,
      expectedProjectSlug: "atum-shell",
      vercelBin: fakeVercel,
      env: { XDG_DATA_HOME: dir },
      readCommitRegistrations: () => JSON.stringify([reg]),
    });

    assert.equal(proof.shell_deployment, dpl);
    assert.equal(proof.inspect_status, "Ready");
    assert.equal(proof.direct_inspect_status, "Ready");
    assert.equal(proof.vercel_project_slug, "atum-shell");
    assert.equal(proof.override_state, "absent");
    assert.equal(proof.project_override_present, false);

    // Verify BOTH direct deployment inspect AND alias inspect ran, `vercel env pull` did NOT run,
    // and ONLY `/v13/deployments/<dpl>` ran with the local CLI auth.json token (never `/v3/env/pull/...`)!
    const calls = readFileSync(callLog, "utf8").trim().split("\n").map((line) => JSON.parse(line));
    assert.ok(calls.some((c) => c[0] === "inspect" && c[1] === dpl), "must run real direct `vercel inspect <dpl_id>`");
    assert.ok(calls.some((c) => c[0] === "inspect" && c[1] === DEFAULT_SHELL_DOMAIN), "must run real alias `vercel inspect <domain>`");
    assert.ok(
      !calls.some((c) => c[0] === "env" && c[1] === "pull"),
      "must NOT invoke broken `vercel env pull --id` subprocess",
    );
    assert.deepEqual(seenApiRequests, [
      {
        url: `/v13/deployments/${dpl}?teamId=${DEFAULT_VERCEL_ORG_ID}`,
        authorization: `Bearer ${authToken}`,
      },
    ]);

    // Also verify JSON format parsing from `vercel inspect --format json`
    const jsonParsed = parseVercelInspectOutput(
      JSON.stringify({
        id: dpl,
        name: "atum-shell",
        url: "atum-shell-real59.vercel.app",
        target: "production",
        readyState: "READY",
        aliases: [DEFAULT_SHELL_DOMAIN],
      }),
    );
    assert.equal(jsonParsed.deploymentId, dpl);
    assert.equal(jsonParsed.status, "READY");
    assert.equal(jsonParsed.project, "atum-shell");
    assert.deepEqual(jsonParsed.aliases, [DEFAULT_SHELL_DOMAIN]);
  } finally {
    await new Promise((resolveClose) => mockVercelApi.close(resolveClose));
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1-3: rejects alias/deployment mismatch, defined empty-string override, mismatched catalog origin, and missing catalog auth precommit", async () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p13-test-"));
  try {
    const reg = makeSyntheticRegistration();
    const targetDigest = appRegistrationDigest(reg);
    const sha = "d".repeat(40);
    const dpl = "dpl_CurrentNew123";
    const staleDpl = "dpl_StalePred999";
    const recordPath = join(dir, "deploy.json");
    writeFileSync(recordPath, JSON.stringify(makeBuilderDeployRecord({ deploymentId: dpl, commit: sha })));

    // 1. Alias pointing to stale/different deployment ID while direct inspect matches -> REFUSED!
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: recordPath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execDeploymentInspect: () => `  id ${dpl}\n  name atum-shell\n  status ● Ready\n  Aliases\n    ╶ https://${DEFAULT_SHELL_DOMAIN}`,
          execInspect: () => `  id ${staleDpl}\n  name atum-shell\n  status ● Ready`,
          execEnvList: () => "",
        }),
      /shell_proof_live_deployment_mismatch/,
    );

    // 2. Direct inspect missing production domain in aliases -> REFUSED!
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: recordPath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execDeploymentInspect: () => ({
            id: dpl,
            projectId: DEFAULT_VERCEL_PROJECT_ID,
            readyState: "READY",
            aliases: ["other.example.com"],
          }),
          execInspect: () => `  id ${dpl}\n  status ● Ready`,
          execEnvList: () => "",
        }),
      /shell_proof_deployment_inspect_alias_missing/,
    );

    // 3. Defined empty-string ATUM_APP_REGISTRATIONS_JSON="" matches Shell's exact rule: INVALID JSON (never absent!)
    const unsetAttest = attestRegistrationsOverrideValue(undefined);
    assert.equal(unsetAttest.present, false);
    assert.equal(unsetAttest.defined, false);

    const emptyStrAttest = attestRegistrationsOverrideValue("");
    assert.equal(emptyStrAttest.present, true);
    assert.equal(emptyStrAttest.defined, true);
    assert.equal(emptyStrAttest.invalid_json, true);
    assert.equal(emptyStrAttest.unreadable, true);

    const invalidOverrideRecord = join(dir, "empty-override-deploy.json");
    writeFileSync(
      invalidOverrideRecord,
      JSON.stringify(
        makeBuilderDeployRecord({
          deploymentId: dpl,
          commit: sha,
          override: { ...emptyStrAttest, source: "deploy_env_pull_id", bound_deployment_id: dpl },
        }),
      ),
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: invalidOverrideRecord,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execInspect: () => `  id ${dpl}\n  status ● Ready`,
          execEnvList: () => "",
        }),
      /shell_proof_override_invalid_json/,
    );

    // 4. Precommit catalog URL origin binding & auth validation
    assert.throws(
      () =>
        validatePostcommitCatalogConfig({
          catalogUrl: "https://attacker.example/api/desktop/v1/apps",
          catalogAuthToken: "tok_123",
          expectedDomain: DEFAULT_SHELL_DOMAIN,
          requireProbe: true,
        }),
      /catalog_url_origin_mismatch/,
    );
    assert.throws(
      () =>
        validatePostcommitCatalogConfig({
          catalogUrl: `http://${DEFAULT_SHELL_DOMAIN}/api/desktop/v1/apps`,
          catalogAuthToken: "tok_123",
          expectedDomain: DEFAULT_SHELL_DOMAIN,
          requireProbe: true,
        }),
      /catalog_url_origin_mismatch/,
    );
    assert.throws(
      () =>
        validatePostcommitCatalogConfig({
          catalogUrl: `https://${DEFAULT_SHELL_DOMAIN}/api/desktop/v1/apps`,
          catalogAuthToken: "",
          expectedDomain: DEFAULT_SHELL_DOMAIN,
          requireProbe: true,
        }),
      /catalog_probe_auth_missing/,
    );
    assert.throws(
      () =>
        validatePostcommitCatalogConfig({
          catalogUrl: null,
          catalogAuthToken: "tok_123",
          expectedDomain: DEFAULT_SHELL_DOMAIN,
          requireProbe: true,
        }),
      /catalog_probe_config_missing/,
    );
    const okCfg = validatePostcommitCatalogConfig({
      catalogUrl: `https://${DEFAULT_SHELL_DOMAIN}/api/desktop/v1/apps`,
      catalogAuthToken: "tok_123",
      expectedDomain: DEFAULT_SHELL_DOMAIN,
      requireProbe: true,
    });
    assert.equal(okCfg.configured, true);
    assert.equal(okCfg.origin, `https://${DEFAULT_SHELL_DOMAIN}`);

    // verifyPostcommitCatalog also enforces origin binding directly
    await assert.rejects(
      () =>
        verifyPostcommitCatalog({
          slug: "river",
          appId: reg.appId,
          expectedVersionId: "44444444-4444-4444-8444-444444444444",
          expectedDigest: targetDigest,
          expectedDomain: DEFAULT_SHELL_DOMAIN,
          catalogUrl: "https://wrong-env.example/api/desktop/v1/apps",
          catalogAuthToken: "tok_123",
        }),
      /catalog_url_origin_mismatch/,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1-5: overlapping P-2 recovery + original P-1 writer for one DB commit coalesce onto ONE cycle (never two) and withPromotionLock serializes critical sections", async () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p15-interleave-"));
  try {
    const receiptPath = join(dir, "interleave.receipt.json");
    const planSha = "f".repeat(64);
    const appId = "11111111-1111-4111-8111-111111111111";
    const O = "22222222-2222-4222-8222-222222222222";
    const S = "44444444-4444-4444-8444-444444444444";

    const dbTrans1 = buildDbTransitionId({
      planSha256: planSha,
      appId,
      activeVersionId: S,
      activationEventId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      activationSeq: 2,
    });
    assert.match(dbTrans1, /^[0-9a-f]{64}$/u);

    // Reproduce Sol's exact interleaving:
    // 1. Overlapping P-2 recovery arrives FIRST and records `recovered: true` for dbTrans1 -> cycle 1!
    const p2First = recordReceiptAtomically({
      receiptPath,
      planSha256: planSha,
      op: "promote",
      transition: "already_promoted",
      written: false,
      outgoingVersionId: O,
      successorVersionId: S,
      dbTransitionId: dbTrans1,
      buildEntry: (info) => ({ op: "promote", transition: "already_promoted", written: false, ...info }),
    });
    assert.equal(p2First.cycleInfo.recovered, true);
    assert.equal(p2First.cycleInfo.cycle_index, 1);
    assert.equal(p2First.cycleInfo.db_transition_id, dbTrans1);
    assert.ok(p2First.cycleInfo.transition_token);

    // 2. Original P-1 writer arrives SECOND with `written: true` for the EXACT SAME dbTrans1!
    //    MUST coalesce onto cycle 1 (NEVER allocate cycle 2 or a second transition_token)!
    const p1Delayed = recordReceiptAtomically({
      receiptPath,
      planSha256: planSha,
      op: "promote",
      transition: "promote_insert",
      written: true,
      outgoingVersionId: O,
      successorVersionId: S,
      dbTransitionId: dbTrans1,
      buildEntry: (info) => ({ op: "promote", transition: "promote_insert", written: true, ...info }),
    });
    assert.equal(p1Delayed.cycleInfo.cycle_index, 1, "delayed P-1 writer MUST NOT allocate a second cycle for the same DB commit");
    assert.equal(p1Delayed.cycleInfo.coalesced, true);
    assert.equal(p1Delayed.cycleInfo.transition_token, null);
    assert.equal(p1Delayed.cycleInfo.acknowledged_transition_token, p2First.cycleInfo.transition_token);

    // 3. Subsequent rollback R-1 creates a NEW DB activation event (seq 3) -> cleanly allocates cycle 2!
    const dbTrans2 = buildDbTransitionId({
      planSha256: planSha,
      appId,
      activeVersionId: O,
      activationEventId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
      activationSeq: 3,
    });
    const r1 = recordReceiptAtomically({
      receiptPath,
      planSha256: planSha,
      op: "rollback",
      transition: "rollback_repin",
      written: true,
      outgoingVersionId: O,
      successorVersionId: S,
      dbTransitionId: dbTrans2,
      buildEntry: (info) => ({ op: "rollback", transition: "rollback_repin", written: true, ...info }),
    });
    assert.equal(r1.cycleInfo.cycle_index, 2);
    assert.equal(r1.cycleInfo.coalesced, false);
    assert.equal(r1.cycleInfo.recovered, false);

    // 4. Subsequent reapply P-3 with lost ack (seq 4) -> P-2 recovery allocates cycle 3!
    const dbTrans3 = buildDbTransitionId({
      planSha256: planSha,
      appId,
      activeVersionId: S,
      activationEventId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
      activationSeq: 4,
    });
    const p3Recovered = recordReceiptAtomically({
      receiptPath,
      planSha256: planSha,
      op: "promote",
      transition: "already_promoted",
      written: false,
      outgoingVersionId: O,
      successorVersionId: S,
      dbTransitionId: dbTrans3,
      buildEntry: (info) => ({ op: "promote", transition: "already_promoted", written: false, ...info }),
    });
    assert.equal(p3Recovered.cycleInfo.cycle_index, 3);
    assert.equal(p3Recovered.cycleInfo.recovered, true);

    // 5. withPromotionLock serializes overlapping async critical sections
    const lockReceipt = join(dir, "locked.receipt.json");
    const events = [];
    await Promise.all([
      withPromotionLock(lockReceipt, async () => {
        events.push("A:start");
        await new Promise((r) => setTimeout(r, 80));
        events.push("A:end");
      }),
      (async () => {
        await new Promise((r) => setTimeout(r, 15));
        await withPromotionLock(lockReceipt, async () => {
          events.push("B:start");
          events.push("B:end");
        });
      })(),
    ]);
    assert.deepEqual(events, ["A:start", "A:end", "B:start", "B:end"], "withPromotionLock must strictly serialize overlapping runs");
    assert.equal(existsSync(`${lockReceipt}.lock`), false);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("Sol R3 residuals: require bound_deployment_id + deploy_env_pull_id, reject catalog redirects, and refuse loopback look wrapper fallback", async () => {
  const { createServer } = await import("node:http");
  const dir = mkdtempSync(join(tmpdir(), "atum-r3-residuals-"));
  try {
    const reg = makeSyntheticRegistration();
    const targetDigest = appRegistrationDigest(reg);
    const sha = "f".repeat(40);
    const dpl = "dpl_R3Bound123";

    // 1. Deployment record omitting bound_deployment_id or using non-deployment-scoped source MUST be refused.
    const unboundRecordPath = join(dir, "unbound.json");
    writeFileSync(
      unboundRecordPath,
      JSON.stringify(
        makeBuilderDeployRecord({
          deploymentId: dpl,
          commit: sha,
          override: { present: false, defined: false, source: "deploy_runtime_env", sha256: null, slug_digests: {} },
        }),
      ),
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: unboundRecordPath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execInspect: () => `  id ${dpl}\n  status Ready`,
          execEnvList: () => "",
        }),
      /shell_proof_override_binding_mismatch/,
    );

    const wrongSourcePath = join(dir, "wrong-source.json");
    writeFileSync(
      wrongSourcePath,
      JSON.stringify(
        makeBuilderDeployRecord({
          deploymentId: dpl,
          commit: sha,
          override: { present: false, defined: false, source: "deploy_runtime_env", bound_deployment_id: dpl, sha256: null, slug_digests: {} },
        }),
      ),
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          slug: "river",
          targetDigest,
          shellCommit: sha,
          shellDeployment: dpl,
          deploymentRecordPath: wrongSourcePath,
          readCommitRegistrations: () => JSON.stringify([reg]),
          execInspect: () => `  id ${dpl}\n  status Ready`,
          execEnvList: () => "",
        }),
      /shell_proof_override_unverified/,
    );

    // 2. Postcommit catalog probe MUST reject HTTP 302 cross-origin redirect and never follow it.
    let targetServerHits = 0;
    const versionId = "99999999-9999-4999-8999-999999999999";
    const targetServer = createServer((_req, res) => {
      targetServerHits += 1;
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ apps: [{ slug: "river", app_id: reg.appId, version_id: versionId, manifest_digest: targetDigest }] }));
    });
    await new Promise((resolveListen) => targetServer.listen(0, "127.0.0.1", resolveListen));
    const targetPort = targetServer.address().port;

    const redirectServer = createServer((_req, res) => {
      res.writeHead(302, { Location: `http://127.0.0.1:${targetPort}/api/matrix/v1/apps` });
      res.end();
    });
    await new Promise((resolveListen) => redirectServer.listen(0, "127.0.0.1", resolveListen));
    const redirectPort = redirectServer.address().port;

    try {
      const catResult = await verifyPostcommitCatalog({
        slug: "river",
        appId: reg.appId,
        expectedVersionId: versionId,
        expectedDigest: targetDigest,
        catalogUrl: `http://127.0.0.1:${redirectPort}/api/matrix/v1/apps`,
        catalogAuthToken: "Bearer-test-token",
        expectedDomain: `127.0.0.1:${redirectPort}`,
        skipOriginCheck: true,
      });
      assert.equal(catResult.verified, false);
      assert.equal(catResult.reason, "catalog_redirect_refused");
      assert.equal(targetServerHits, 0, "must never follow cross-origin redirect");
    } finally {
      await new Promise((r) => redirectServer.close(r));
      await new Promise((r) => targetServer.close(r));
    }

    // 3. Loopback pin DB + loopback --look-supabase-url without injected applyLook MUST refuse
    //    before ever invoking scripts/ops/with-shell-prod-env.sh!
    const lookRes = applyLookPackIdempotent({
      slug: "river",
      appId: reg.appId,
      packPath: join(dir, "unused-pack.json"),
      dbUrl: "postgresql://postgres:postgres@127.0.0.1:55322/postgres",
      supabaseUrl: "http://127.0.0.1:54321",
      dryRunLook: () => {
        throw new Error("should refuse loopback look target before dryRunLook or prod wrapper");
      },
    });
    assert.equal(lookRes.status, "not_applied");
    assert.match(String(lookRes.error || ""), /look_target_requires_supabase_project_ref/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

const STARTER_SUBMISSION_FIXTURE_DIR = resolve(REPO_ROOT, "scripts/fixtures/app-submission/starter");

function makeStarterReviewedRegistration() {
  return AppRegistrationSchema.parse({
    appId: "55555555-5555-4555-8555-555555555555",
    presentation: {
      roster_default: true,
    },
    specialist: {
      id: "starter",
      name: "Starter",
      subtitle: { vi: "Trợ lý Starter", en: "Starter assistant" },
      status: "live",
      accent: "#1D625D",
      verified: true,
      rosterOrder: 12,
      avatar: null,
      protocolCapabilities: ["response.streaming"],
      sharedMemoryCategories: [],
    },
    artifactAccess: "linked_subject",
    ordinaryProfile: "atum.turn-memory/2",
    memoryContext: "not_supplied",
    connection: { authorizeUrl: "https://starter.atum-app.example/atum/connect" },
    surface: {
      web_origin: "https://starter.atum-app.example",
      panel_menu: [
        { id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" },
      ],
      composer_actions: [],
      ios_non_commerce_route_ids: ["chat"],
    },
  });
}

function makeStarterReadback(registration) {
  const rb = makeSyntheticReadback(registration);
  rb.observed.outgoing.version.runtime_base_url = "https://starter.atum-app.example";
  rb.observed.outgoing.return_uris = ["https://starter.atum-app.example/atum/return"];
  rb.observed.outgoing.lifecycle.audience = "https://starter.atum-app.example";
  rb.observed.outgoing.lifecycle.delivery_url = "https://starter.atum-app.example/api/atum/lifecycle";
  rb.observed.outgoing.launch = {
    profile: "atum.app-launch/2",
    path: "/atum/launch",
    session_route_ids: ["chat"],
    approved_audience: "https://starter.atum-app.example",
    embed_host: true,
    enabled: true,
    declaration_digest: "c".repeat(64),
  };
  rb.observed.outgoing.network_origins = [];
  rb.observed.outgoing.panel = null;
  rb.observed.bot.open_route = "chat";
  rb.observed.bot.purchase_route = "chat";
  rb.panel_status = {
    status: "none",
    active_has_panel: false,
    prior_activated_panel_count: 0,
    staged_unactivated_panel_count: 0,
    later_activated_panel_count: 0,
  };
  return rb;
}

function makeStarterApprovalsFile(registration, readback) {
  const outVer = readback.observed.outgoing.version;
  return {
    profile: "atum.app-registration-approvals/1",
    apps: [
      {
        slug: registration.specialist.id,
        appId: registration.appId,
        versions: [
          {
            appVersionId: outVer.id,
            digest: outVer.manifest_digest,
            label: outVer.version,
            state: "active",
            record: "docs/operations/app-registration.md",
          },
        ],
      },
    ],
  };
}

function copyStarterFixture(parentDir, name = "bundle") {
  const dest = join(parentDir, name);
  cpSync(STARTER_SUBMISSION_FIXTURE_DIR, dest, { recursive: true });
  return dest;
}

function createS2HandoffStyleBundle(parentDir, name = "s2-handoff") {
  const dest = join(parentDir, name);
  mkdirSync(join(dest, "assets"), { recursive: true });
  mkdirSync(join(dest, "atum", "look"), { recursive: true });

  const subRaw = readFileSync(join(STARTER_SUBMISSION_FIXTURE_DIR, "submission.json"));
  const subParsed = JSON.parse(subRaw.toString("utf8"));
  const svgRaw = readFileSync(join(STARTER_SUBMISSION_FIXTURE_DIR, "ground.svg"));
  const baseReport = JSON.parse(readFileSync(join(STARTER_SUBMISSION_FIXTURE_DIR, "conformance-report.json"), "utf8"));

  // S2 handoff bundle carries real `atum/*` source bytes (never placeholder hashes, P1-2)
  const atumSurfaceRaw = Buffer.from(`${JSON.stringify(subParsed.surface, null, 2)}\n`, "utf8");
  const atumLookSubRaw = Buffer.from(`${JSON.stringify(subParsed.look.submission, null, 2)}\n`, "utf8");

  writeFileSync(join(dest, "submission.json"), subRaw);
  writeFileSync(join(dest, "assets", "ground.svg"), svgRaw);
  writeFileSync(join(dest, "atum", "surface.json"), atumSurfaceRaw);
  writeFileSync(join(dest, "atum", "look", "submission.json"), atumLookSubRaw);
  writeFileSync(join(dest, "atum", "look", "ground.svg"), svgRaw);
  writeFileSync(join(dest, ".atum-handoff-bundle"), "atum.app-submission-bundle/1\n", "utf8");

  const report = {
    ...baseReport,
    files: [
      { path: "atum/look/ground.svg", sha256: sha256Hex(svgRaw), bytes: svgRaw.byteLength },
      { path: "atum/look/submission.json", sha256: sha256Hex(atumLookSubRaw), bytes: atumLookSubRaw.byteLength },
      { path: "atum/surface.json", sha256: sha256Hex(atumSurfaceRaw), bytes: atumSurfaceRaw.byteLength },
    ],
    checks: [
      ...baseReport.checks.map((c) => (c.id === "S6" ? { id: "S6", status: "pass" } : c)),
      { id: "S11", status: "platform_side", detail: "rendered worst-pixel contrast runs platform-side" },
    ],
  };
  const reportBytes = Buffer.from(`${JSON.stringify(report, null, 2)}\n`, "utf8");
  writeFileSync(join(dest, "conformance-report.json"), reportBytes);

  const manifest = {
    profile: "atum.app-submission-bundle/1",
    generated_at: "2026-12-13T12:00:00.000Z",
    submission_digest: report.submission_digest,
    submission_sha256: sha256Hex(subRaw),
    report_sha256: sha256Hex(reportBytes),
    app_revision: report.app_revision,
    devkit: report.devkit,
    protocol: report.protocol,
    files: report.files,
    assets: [
      {
        file: "ground.svg",
        path: "assets/ground.svg",
        sha256: sha256Hex(svgRaw),
        bytes: svgRaw.byteLength,
      },
    ],
  };
  writeFileSync(join(dest, "MANIFEST.json"), `${JSON.stringify(manifest, null, 2)}\n`, "utf8");
  writeFileSync(join(dest, "SUMMARY.md"), `# Summary\n\nSubmission digest: \`${report.submission_digest}\`\n`, "utf8");
  return { dest, report, manifest, reportBytes, subRaw, svgRaw, atumSurfaceRaw };
}

function makeCompleteAttestedEvidence(verifiedBundle, overrides = {}) {
  const devkitIntegrity = `sha512-${createHash("sha512").update("@anka-ventures/expert-atum-devkit@0.2.0").digest("base64")}`;
  const protocolIntegrity = `sha512-${createHash("sha512").update("@atum-platform/app-protocol@0.3.0").digest("base64")}`;
  const base = {
    profile: "atum.app-conformance-evidence/1",
    generated_at: "2026-12-13T12:30:00.000Z",
    deployed_revision: "git:0000000000000000000000000000000000000000",
    submission_digest: verifiedBundle.submissionDigest,
    live_target: {
      url: "https://starter.atum-app.example",
      verified_revision: "git:0000000000000000000000000000000000000000",
      mock_interactions: {
        launch_redeems: 2,
        launch_authorizes: 2,
        webhook_replies: 1,
      },
    },
    runner: {
      identity: "atum-ci/release-operator",
      devkit: {
        name: "@anka-ventures/expert-atum-devkit",
        version: "0.2.0",
        integrity: devkitIntegrity,
      },
      node_version: "v24.21.0",
    },
    protocol: {
      name: "@atum-platform/app-protocol",
      version: "0.3.0",
      mode: "local-pack",
      integrity: protocolIntegrity,
      trusted_external: true,
      installed_tree_sha256: "a".repeat(64),
    },
    files: verifiedBundle.report.files,
    vectors: verifiedBundle.report.vectors,
    checks: [
      ...REQUIRED_SUBMISSION_PASS_CHECK_IDS.map((id) => ({ id, status: "pass" })),
      { id: "S11", status: "platform_side", detail: "rendered worst-pixel contrast runs platform-side" },
    ],
  };
  return { ...base, ...overrides };
}

function pngCrc32(buf) {
  let crc = 0xffffffff;
  for (let i = 0; i < buf.length; i += 1) {
    crc ^= buf[i];
    for (let bit = 0; bit < 8; bit += 1) {
      crc = (crc & 1) !== 0 ? (crc >>> 1) ^ 0xedb88320 : crc >>> 1;
    }
  }
  return (crc ^ 0xffffffff) >>> 0;
}

function makeMinimalValidPng(width = 2, height = 2, { animated = false } = {}) {
  const sig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  const makeChunk = (type, data) => {
    const len = Buffer.alloc(4);
    len.writeUInt32BE(data.length, 0);
    const typeBuf = Buffer.from(type, "ascii");
    const crc = Buffer.alloc(4);
    crc.writeUInt32BE(pngCrc32(Buffer.concat([typeBuf, data])), 0);
    return Buffer.concat([len, typeBuf, data, crc]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 2; // RGB
  const rowSize = 1 + width * 3;
  const rawScanlines = Buffer.alloc(rowSize * height);
  for (let y = 0; y < height; y += 1) {
    rawScanlines[y * rowSize] = 0; // filter type 0
    for (let x = 0; x < width; x += 1) {
      const off = y * rowSize + 1 + x * 3;
      rawScanlines[off] = 0x22;
      rawScanlines[off + 1] = 0x44;
      rawScanlines[off + 2] = 0x88;
    }
  }
  const chunks = [sig, makeChunk("IHDR", ihdr)];
  if (animated) {
    const actl = Buffer.alloc(8);
    actl.writeUInt32BE(2, 0); // num_frames = 2
    actl.writeUInt32BE(0, 4); // num_plays = infinite
    chunks.push(makeChunk("acTL", actl));
  }
  chunks.push(makeChunk("IDAT", deflateSync(rawScanlines)));
  chunks.push(makeChunk("IEND", Buffer.alloc(0)));
  return Buffer.concat(chunks);
}

test("P1c (§5.3 row 14): plan --submission accepts committed starter fixture & S2 handoff bundle with deterministic stable digest", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p1c-accept-"));
  try {
    const reg = makeStarterReviewedRegistration();
    const rb = makeStarterReadback(reg);

    // 1. Direct verification + merge on committed scripts/fixtures/app-submission/starter
    const verified1 = loadAndVerifySubmissionBundle(STARTER_SUBMISSION_FIXTURE_DIR);
    const merged1 = mergeSubmissionIntoRegistration(reg, verified1);
    const verified2 = loadAndVerifySubmissionBundle(STARTER_SUBMISSION_FIXTURE_DIR);
    const merged2 = mergeSubmissionIntoRegistration(reg, verified2);

    assert.equal(verified1.submissionDigest, "b82c3d5a50b30ae31473edc5ccb7a15ae753f78db27fea6ec7fd707b3c9200c7");
    assert.equal(merged1.digest, merged2.digest);
    assert.match(merged1.digest, /^[0-9a-f]{64}$/u);
    assert.equal(merged1.registration.surface.web_origin, "https://starter.atum-app.example");
    assert.equal(merged1.registration.presentation.roster_default, true, "operator-owned presentation fields preserved");
    assert.equal(merged1.registration.presentation.about.developer_name, "Starter Studio");
    assert.deepEqual(merged1.registration.surface.manage, {
      account_route_id: "account",
      settings_route_id: "settings",
    });
    assert.equal(merged1.launch.profile, "atum.app-launch/2");
    assert.equal(merged1.panel.default_page, "account");

    // 2. S2 handoff-style bundle (MANIFEST.json + assets/ + bundled atum/* + .atum-handoff-bundle + SUMMARY.md + S11=platform_side) produces identical digest!
    const s2 = createS2HandoffStyleBundle(dir);
    const verifiedS2 = loadAndVerifySubmissionBundle(s2.dest);
    const mergedS2 = mergeSubmissionIntoRegistration(reg, verifiedS2);
    assert.equal(mergedS2.digest, merged1.digest);
    assert.equal(verifiedS2.submissionDigest, verified1.submissionDigest);

    // 3. Full end-to-end CLI invocation: `plan starter --submission scripts/fixtures/app-submission/starter`
    //    with legacy operator-retained `.md` evidence record bound by exact SHA-256 (P1-1).
    const regsPath = join(dir, "app-registrations.json");
    const approvalsPath = join(dir, "app-registration-approvals.json");
    const readbackPath = join(dir, "readback.json");
    const planOutPath = join(dir, "starter-submit.plan.json");
    writeFileSync(regsPath, `${JSON.stringify([reg], null, 2)}\n`, "utf8");
    writeFileSync(approvalsPath, `${JSON.stringify(makeStarterApprovalsFile(reg, rb), null, 2)}\n`, "utf8");
    writeFileSync(readbackPath, `${JSON.stringify(rb, null, 2)}\n`, "utf8");

    const legacyEvidenceRecordRel = "docs/operations/app-registration.md";
    const legacyEvidenceSha = fileSha256Hex(resolve(REPO_ROOT, legacyEvidenceRecordRel));

    const cliOut = execFileSync(
      process.execPath,
      [
        "--conditions=react-server",
        "--experimental-strip-types",
        resolve(REPO_ROOT, "scripts/app-promote.mjs"),
        "plan",
        "starter",
        "--submission",
        STARTER_SUBMISSION_FIXTURE_DIR,
        "--registrations-file",
        regsPath,
        "--approvals-file",
        approvalsPath,
        "--readback-json",
        readbackPath,
        "--provider-changed",
        "--config-sha",
        "d".repeat(64),
        "--evidence-sha",
        legacyEvidenceSha,
        "--evidence-record",
        legacyEvidenceRecordRel,
        "--tag",
        "submit",
        "--date",
        "20261213",
        "--successor-id",
        "66666666-6666-4666-8666-666666666666",
        "--out",
        planOutPath,
      ],
      { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
    );

    const parsedOut = JSON.parse(cliOut);
    assert.equal(parsedOut.ok, true);
    assert.equal(parsedOut.submission.submission_digest, verified1.submissionDigest);
    assert.equal(parsedOut.diff.successor_digest, merged1.digest);

    const writtenPlan = JSON.parse(readFileSync(planOutPath, "utf8"));
    assertPlanDigestEquality(writtenPlan, merged1.digest);
    assert.equal(writtenPlan.expected.version.conformance_evidence_digest, legacyEvidenceSha);
    assert.equal(writtenPlan.expected.launch.profile, "atum.app-launch/2");
    assert.equal(writtenPlan.expected.launch.audience, "https://starter.atum-app.example");
    assert.equal(writtenPlan.expected.launch.embed, true);
    assert.deepEqual(writtenPlan.expected.launch.session_route_ids, [
      "chat",
      "library",
      "library-reader",
      "account",
      "settings",
    ]);
    assert.deepEqual(writtenPlan.expected.panel, merged1.panel);

    // Written registrations + approvals pass CI approval parity
    const nextRegs = JSON.parse(readFileSync(regsPath, "utf8")).map((e) => AppRegistrationSchema.parse(e));
    const nextApprovals = JSON.parse(readFileSync(approvalsPath, "utf8"));
    const problems = checkBundledRegistrations(
      nextRegs.map((e) => ({ slug: e.specialist.id, appId: e.appId, digest: appRegistrationDigest(e) })),
      nextApprovals,
    );
    assert.deepEqual(problems, []);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1c (§5.3 row 14): refuses edited files (even 1-byte whitespace), missing/extra files, tampered vectors, missing atum/* inputs, and deleted MANIFEST", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p1c-edit-"));
  try {
    // 1. 1-byte whitespace edit to submission.json -> hash recomputation mismatch
    const wsSub = copyStarterFixture(dir, "ws-sub");
    writeFileSync(join(wsSub, "submission.json"), `${readFileSync(join(wsSub, "submission.json"), "utf8")} `, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(wsSub), /submission_file_hash_mismatch/);

    // 2. Semantic edit to submission.json -> digest / hash mismatch
    const semSub = copyStarterFixture(dir, "sem-sub");
    const origSubText = readFileSync(join(semSub, "submission.json"), "utf8");
    writeFileSync(join(semSub, "submission.json"), origSubText.replace("Starter Studio", "Tampered Studio"), "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(semSub), /submission_digest_mismatch/);

    // 3. 1-byte whitespace edit to ground.svg -> asset hash mismatch
    const wsSvg = copyStarterFixture(dir, "ws-svg");
    writeFileSync(join(wsSvg, "ground.svg"), Buffer.concat([readFileSync(join(wsSvg, "ground.svg")), Buffer.from(" ")]));
    assert.throws(() => loadAndVerifySubmissionBundle(wsSvg), /submission_asset_hash_mismatch/);

    // 4. Extra unreferenced file inside <dir> -> refused
    const extraFile = copyStarterFixture(dir, "extra-file");
    writeFileSync(join(extraFile, "extra.txt"), "unreferenced\n", "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(extraFile), /submission_unexpected_file/);

    // 5. Missing declared asset -> refused
    const missingAsset = copyStarterFixture(dir, "missing-asset");
    unlinkSync(join(missingAsset, "ground.svg"));
    assert.throws(() => loadAndVerifySubmissionBundle(missingAsset), /submission_asset_missing/);

    // 6. Tampered vector hash in conformance-report.json -> refused
    const badVec = copyStarterFixture(dir, "bad-vec");
    const badVecReport = JSON.parse(readFileSync(join(badVec, "conformance-report.json"), "utf8"));
    badVecReport.vectors[0].sha256 = "0".repeat(64);
    writeFileSync(join(badVec, "conformance-report.json"), `${JSON.stringify(badVecReport, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(badVec), /submission_vector_hash_mismatch/);

    // 7. S2 handoff bundle: 1-byte whitespace edit to submission.json, conformance-report.json, or atum/surface.json -> refused
    const s2WsSub = createS2HandoffStyleBundle(dir, "s2-ws-sub");
    writeFileSync(join(s2WsSub.dest, "submission.json"), Buffer.concat([s2WsSub.subRaw, Buffer.from(" ")]));
    assert.throws(() => loadAndVerifySubmissionBundle(s2WsSub.dest), /submission_file_hash_mismatch/);

    const s2WsRep = createS2HandoffStyleBundle(dir, "s2-ws-rep");
    writeFileSync(join(s2WsRep.dest, "conformance-report.json"), Buffer.concat([s2WsRep.reportBytes, Buffer.from(" ")]));
    assert.throws(() => loadAndVerifySubmissionBundle(s2WsRep.dest), /submission_file_hash_mismatch/);

    const s2WsAtum = createS2HandoffStyleBundle(dir, "s2-ws-atum");
    writeFileSync(join(s2WsAtum.dest, "atum", "surface.json"), Buffer.concat([s2WsAtum.atumSurfaceRaw, Buffer.from(" ")]));
    assert.throws(() => loadAndVerifySubmissionBundle(s2WsAtum.dest), /submission_file_hash_mismatch/);

    // 8. P1-2: S2 handoff bundle omitting ANY `atum/*` source file listed in conformance-report.json MUST be refused (even with valid MANIFEST.json)!
    const s2MissingAtum = createS2HandoffStyleBundle(dir, "s2-missing-atum");
    rmSync(join(s2MissingAtum.dest, "atum"), { recursive: true, force: true });
    assert.throws(() => loadAndVerifySubmissionBundle(s2MissingAtum.dest), /submission_file_missing/);

    // 9. S2 handoff bundle: deleting MANIFEST.json cannot bypass raw byte binding or flat-layout rules -> refused
    const s2NoManifest = createS2HandoffStyleBundle(dir, "s2-no-manifest");
    unlinkSync(join(s2NoManifest.dest, "MANIFEST.json"));
    assert.throws(() => loadAndVerifySubmissionBundle(s2NoManifest.dest), /submission_asset_missing|submission_unexpected_file|submission_file_missing/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1c (P1-3): fail-closed platform vector verification requires valid manifest, pinned protocol version, exact vector set, and matching on-disk vector bytes", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p1c-vectors-"));
  try {
    // 1. Missing manifest.json -> refused (never fails open!)
    assert.throws(
      () => loadAndVerifySubmissionBundle(STARTER_SUBMISSION_FIXTURE_DIR, {
        vectorManifestPath: join(dir, "missing-manifest.json"),
      }),
      /submission_vector_manifest_invalid/,
    );

    // 2. Malformed manifest.json -> refused
    const badManifestPath = join(dir, "bad-manifest.json");
    writeFileSync(badManifestPath, "{not valid json", "utf8");
    assert.throws(
      () => loadAndVerifySubmissionBundle(STARTER_SUBMISSION_FIXTURE_DIR, {
        vectorManifestPath: badManifestPath,
      }),
      /submission_vector_manifest_invalid/,
    );

    // 3. Unsupported / older protocol version in conformance-report.json -> refused (NO intersection fallback!)
    const oldProto = copyStarterFixture(dir, "old-proto");
    const oldProtoReport = JSON.parse(readFileSync(join(oldProto, "conformance-report.json"), "utf8"));
    oldProtoReport.protocol.version = "0.1.0";
    writeFileSync(join(oldProto, "conformance-report.json"), `${JSON.stringify(oldProtoReport, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(oldProto), /submission_protocol_version_unsupported/);

    // 4. Missing pinned vector in conformance-report.json -> refused
    const missingVec = copyStarterFixture(dir, "missing-vec");
    const missingVecReport = JSON.parse(readFileSync(join(missingVec, "conformance-report.json"), "utf8"));
    missingVecReport.vectors = missingVecReport.vectors.slice(1);
    writeFileSync(join(missingVec, "conformance-report.json"), `${JSON.stringify(missingVecReport, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(missingVec), /submission_vector_hash_mismatch/);

    // 5. Extra unpinned vector in conformance-report.json -> refused
    const extraVec = copyStarterFixture(dir, "extra-vec");
    const extraVecReport = JSON.parse(readFileSync(join(extraVec, "conformance-report.json"), "utf8"));
    extraVecReport.vectors.push({ path: "vectors/unpinned-extra.json", sha256: "f".repeat(64), bytes: 12 });
    writeFileSync(join(extraVec, "conformance-report.json"), `${JSON.stringify(extraVecReport, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(extraVec), /submission_vector_hash_mismatch/);

    // 6. Tampered local platform vector file on disk (manifest pin disagrees with disk bytes) -> refused!
    const vectorsCopyDir = join(dir, "vectors-copy");
    cpSync(resolve(REPO_ROOT, "packages/app-protocol/vectors"), vectorsCopyDir, { recursive: true });
    writeFileSync(
      join(vectorsCopyDir, "public-urls.json"),
      Buffer.concat([readFileSync(join(vectorsCopyDir, "public-urls.json")), Buffer.from(" ")]),
    );
    assert.throws(
      () => loadAndVerifySubmissionBundle(STARTER_SUBMISSION_FIXTURE_DIR, {
        vectorManifestPath: join(vectorsCopyDir, "manifest.json"),
      }),
      /submission_vector_integrity_mismatch/,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1c (P2-1, P2-2, P2-3): enforces layout-specific inventory, exact layer assets, ancestor symlinks, portable collisions, content-sniffed SVG, and raster metadata", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p1c-p2-"));
  try {
    // P2-1a: Flat layout (no MANIFEST.json) MUST NOT accept nested assets/
    const flatNested = copyStarterFixture(dir, "flat-nested");
    mkdirSync(join(flatNested, "assets"), { recursive: true });
    writeFileSync(join(flatNested, "assets", "ground.svg"), readFileSync(join(flatNested, "ground.svg")));
    unlinkSync(join(flatNested, "ground.svg"));
    assert.throws(() => loadAndVerifySubmissionBundle(flatNested), /submission_asset_missing/);

    // P2-1b: Flat layout MUST NOT accept SUMMARY.md
    const flatSummary = copyStarterFixture(dir, "flat-summary");
    writeFileSync(join(flatSummary, "SUMMARY.md"), "# Summary\n", "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(flatSummary), /submission_unexpected_file/);

    // P2-1c: Flat layout MUST NOT admit self-selected arbitrary file via conformance-report.json files[]
    const flatArbitrary = copyStarterFixture(dir, "flat-arbitrary");
    const extraBytes = Buffer.from("self-selected\n", "utf8");
    writeFileSync(join(flatArbitrary, "extra.txt"), extraBytes);
    const flatArbRep = JSON.parse(readFileSync(join(flatArbitrary, "conformance-report.json"), "utf8"));
    flatArbRep.files.push({ path: "extra.txt", sha256: sha256Hex(extraBytes), bytes: extraBytes.byteLength });
    writeFileSync(join(flatArbitrary, "conformance-report.json"), `${JSON.stringify(flatArbRep, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(flatArbitrary), /submission_unexpected_file/);

    // P2-1d: Surplus unreferenced look asset declared in look.assets -> refused!
    const surplusBundle = copyStarterFixture(dir, "surplus-asset");
    const surplusSub = JSON.parse(readFileSync(join(surplusBundle, "submission.json"), "utf8"));
    const surplusSvg = readFileSync(join(surplusBundle, "ground.svg"));
    writeFileSync(join(surplusBundle, "unreferenced.svg"), surplusSvg);
    surplusSub.look.assets.push({ file: "unreferenced.svg", sha256: sha256Hex(surplusSvg), bytes: surplusSvg.byteLength });
    const surplusSubBytes = Buffer.from(`${JSON.stringify(surplusSub, null, 2)}\n`, "utf8");
    writeFileSync(join(surplusBundle, "submission.json"), surplusSubBytes);
    const surplusRep = JSON.parse(readFileSync(join(surplusBundle, "conformance-report.json"), "utf8"));
    surplusRep.submission_digest = appSubmissionDigest(surplusSub);
    surplusRep.files = [
      { path: "submission.json", sha256: sha256Hex(surplusSubBytes), bytes: surplusSubBytes.byteLength },
      { path: "ground.svg", sha256: sha256Hex(surplusSvg), bytes: surplusSvg.byteLength },
      { path: "unreferenced.svg", sha256: sha256Hex(surplusSvg), bytes: surplusSvg.byteLength },
    ];
    writeFileSync(join(surplusBundle, "conformance-report.json"), `${JSON.stringify(surplusRep, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(surplusBundle), /submission_surplus_look_asset/);

    // P2-1e: Reserved metadata filename used as look asset -> refused!
    const reservedBundle = copyStarterFixture(dir, "reserved-asset");
    const reservedSub = JSON.parse(readFileSync(join(reservedBundle, "submission.json"), "utf8"));
    reservedSub.look.submission.chat.background.light.layers[0].asset.file = "SUMMARY.md";
    reservedSub.look.assets[0].file = "SUMMARY.md";
    const reservedSubBytes = Buffer.from(`${JSON.stringify(reservedSub, null, 2)}\n`, "utf8");
    writeFileSync(join(reservedBundle, "submission.json"), reservedSubBytes);
    writeFileSync(join(reservedBundle, "SUMMARY.md"), readFileSync(join(reservedBundle, "ground.svg")));
    unlinkSync(join(reservedBundle, "ground.svg"));
    const reservedRep = JSON.parse(readFileSync(join(reservedBundle, "conformance-report.json"), "utf8"));
    reservedRep.submission_digest = appSubmissionDigest(reservedSub);
    reservedRep.files = [
      { path: "submission.json", sha256: sha256Hex(reservedSubBytes), bytes: reservedSubBytes.byteLength },
      { path: "SUMMARY.md", sha256: reservedSub.look.assets[0].sha256, bytes: reservedSub.look.assets[0].bytes },
    ];
    writeFileSync(join(reservedBundle, "conformance-report.json"), `${JSON.stringify(reservedRep, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(reservedBundle), /submission_reserved_filename/);

    // P2-2a: Ancestor symlink above <dir> -> refused!
    const realParent = join(dir, "real-parent");
    mkdirSync(realParent);
    copyStarterFixture(realParent, "nested-bundle");
    const symParent = join(dir, "sym-parent");
    symlinkSync(realParent, symParent);
    assert.throws(() => loadAndVerifySubmissionBundle(join(symParent, "nested-bundle")), /submission_symlink_refused/);

    // P2-2b: Portable case collision in report.files[] -> refused!
    const caseCollision = createS2HandoffStyleBundle(dir, "case-collision");
    const caseRep = JSON.parse(readFileSync(join(caseCollision.dest, "conformance-report.json"), "utf8"));
    caseRep.files.push({
      path: "atum/Surface.json",
      sha256: sha256Hex(caseCollision.atumSurfaceRaw),
      bytes: caseCollision.atumSurfaceRaw.byteLength,
    });
    const caseRepBytes = Buffer.from(`${JSON.stringify(caseRep, null, 2)}\n`, "utf8");
    writeFileSync(join(caseCollision.dest, "conformance-report.json"), caseRepBytes);
    const caseManifest = JSON.parse(readFileSync(join(caseCollision.dest, "MANIFEST.json"), "utf8"));
    caseManifest.report_sha256 = sha256Hex(caseRepBytes);
    caseManifest.files = caseRep.files;
    writeFileSync(join(caseCollision.dest, "MANIFEST.json"), `${JSON.stringify(caseManifest, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(caseCollision.dest), /submission_path_collision/);

    // P2-3a: Non-canonical SVG disguised with `.png` filename extension -> refused by content-sniffed SVG canonical check!
    const disguisedSvgBundle = copyStarterFixture(dir, "disguised-svg");
    const rawGroundSvg = readFileSync(join(disguisedSvgBundle, "ground.svg"), "utf8");
    const nonCanonicalSvgBytes = Buffer.from(rawGroundSvg.replace("<svg ", "<svg   "), "utf8");
    writeFileSync(join(disguisedSvgBundle, "ground.png"), nonCanonicalSvgBytes);
    unlinkSync(join(disguisedSvgBundle, "ground.svg"));
    const disguisedSub = JSON.parse(readFileSync(join(disguisedSvgBundle, "submission.json"), "utf8"));
    disguisedSub.look.submission.chat.background.light.layers[0].asset.file = "ground.png";
    disguisedSub.look.assets = [{
      file: "ground.png",
      sha256: sha256Hex(nonCanonicalSvgBytes),
      bytes: nonCanonicalSvgBytes.byteLength,
    }];
    const disguisedSubBytes = Buffer.from(`${JSON.stringify(disguisedSub, null, 2)}\n`, "utf8");
    writeFileSync(join(disguisedSvgBundle, "submission.json"), disguisedSubBytes);
    const disguisedRep = JSON.parse(readFileSync(join(disguisedSvgBundle, "conformance-report.json"), "utf8"));
    disguisedRep.submission_digest = appSubmissionDigest(disguisedSub);
    disguisedRep.files = [
      { path: "submission.json", sha256: sha256Hex(disguisedSubBytes), bytes: disguisedSubBytes.byteLength },
      { path: "ground.png", sha256: sha256Hex(nonCanonicalSvgBytes), bytes: nonCanonicalSvgBytes.byteLength },
    ];
    writeFileSync(join(disguisedSvgBundle, "conformance-report.json"), `${JSON.stringify(disguisedRep, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(disguisedSvgBundle), /submission_look_invalid.*canonically sanitized/);

    // P2-3b: Valid raster PNG asset passes with parsed dimensions metadata!
    const pngBundle = copyStarterFixture(dir, "valid-png");
    const validPngBytes = makeMinimalValidPng(16, 16);
    writeFileSync(join(pngBundle, "ground.png"), validPngBytes);
    unlinkSync(join(pngBundle, "ground.svg"));
    const pngSub = JSON.parse(readFileSync(join(pngBundle, "submission.json"), "utf8"));
    pngSub.look.submission.chat.background.light.layers[0].asset.file = "ground.png";
    pngSub.look.assets = [{
      file: "ground.png",
      sha256: sha256Hex(validPngBytes),
      bytes: validPngBytes.byteLength,
    }];
    const pngSubBytes = Buffer.from(`${JSON.stringify(pngSub, null, 2)}\n`, "utf8");
    writeFileSync(join(pngBundle, "submission.json"), pngSubBytes);
    const pngRep = JSON.parse(readFileSync(join(pngBundle, "conformance-report.json"), "utf8"));
    pngRep.submission_digest = appSubmissionDigest(pngSub);
    pngRep.files = [
      { path: "submission.json", sha256: sha256Hex(pngSubBytes), bytes: pngSubBytes.byteLength },
      { path: "ground.png", sha256: sha256Hex(validPngBytes), bytes: validPngBytes.byteLength },
    ];
    writeFileSync(join(pngBundle, "conformance-report.json"), `${JSON.stringify(pngRep, null, 2)}\n`, "utf8");
    const verifiedPng = loadAndVerifySubmissionBundle(pngBundle);
    assert.equal(verifiedPng.lookAssets.length, 1);
    assert.equal(verifiedPng.lookAssets[0].file, "ground.png");

    // P2-3c: Animated PNG (APNG with acTL chunk) is refused!
    const apngBundle = copyStarterFixture(dir, "animated-png");
    const apngBytes = makeMinimalValidPng(16, 16, { animated: true });
    writeFileSync(join(apngBundle, "ground.png"), apngBytes);
    unlinkSync(join(apngBundle, "ground.svg"));
    const apngSub = JSON.parse(readFileSync(join(apngBundle, "submission.json"), "utf8"));
    apngSub.look.submission.chat.background.light.layers[0].asset.file = "ground.png";
    apngSub.look.assets = [{
      file: "ground.png",
      sha256: sha256Hex(apngBytes),
      bytes: apngBytes.byteLength,
    }];
    const apngSubBytes = Buffer.from(`${JSON.stringify(apngSub, null, 2)}\n`, "utf8");
    writeFileSync(join(apngBundle, "submission.json"), apngSubBytes);
    const apngRep = JSON.parse(readFileSync(join(apngBundle, "conformance-report.json"), "utf8"));
    apngRep.submission_digest = appSubmissionDigest(apngSub);
    apngRep.files = [
      { path: "submission.json", sha256: sha256Hex(apngSubBytes), bytes: apngSubBytes.byteLength },
      { path: "ground.png", sha256: sha256Hex(apngBytes), bytes: apngBytes.byteLength },
    ];
    writeFileSync(join(apngBundle, "conformance-report.json"), `${JSON.stringify(apngRep, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(apngBundle), /submission_look_invalid.*raster_invalid/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1c (§5.3 row 14): refuses operator-only keys, declared_origin mismatch, symlinks, path traversal, and non-passing/dirty reports", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p1c-reject-"));
  try {
    const reg = makeStarterReviewedRegistration();
    const baseSub = JSON.parse(readFileSync(join(STARTER_SUBMISSION_FIXTURE_DIR, "submission.json"), "utf8"));

    // 1. Operator-only keys added to submission.json (top-level & nested) MUST be refused by frozen AppSubmissionSchema
    const operatorInjections = [
      ["top_appId", (s) => ({ ...s, appId: "55555555-5555-4555-8555-555555555555" })],
      ["top_web_origin", (s) => ({ ...s, web_origin: "https://starter.atum-app.example" })],
      ["surface_web_origin", (s) => ({ ...s, surface: { ...s.surface, web_origin: "https://starter.atum-app.example" } })],
      ["launch_audience", (s) => ({ ...s, launch: { ...s.launch, audience: "https://starter.atum-app.example" } })],
      ["launch_embed", (s) => ({ ...s, launch: { ...s.launch, embed: true } })],
      ["top_connection", (s) => ({ ...s, connection: { authorizeUrl: "https://starter.atum-app.example/connect" } })],
      ["top_verification", (s) => ({ ...s, verification: "official" })],
      ["top_specialist", (s) => ({ ...s, specialist: { id: "starter" } })],
      ["top_agentSources", (s) => ({ ...s, agentSources: [] })],
      ["top_intake_profile", (s) => ({ ...s, intake_profile: "atum.app-intake-direct/1" })],
      ["top_conformance_evidence_digest", (s) => ({ ...s, conformance_evidence_digest: "a".repeat(64) })],
    ];
    for (const [label, mutate] of operatorInjections) {
      const b = copyStarterFixture(dir, `op-${label}`);
      const mutated = mutate(structuredClone(baseSub));
      writeFileSync(join(b, "submission.json"), `${JSON.stringify(mutated, null, 2)}\n`, "utf8");
      assert.throws(() => loadAndVerifySubmissionBundle(b), /submission_schema_invalid/, `expected refusal for ${label}`);
    }

    // 2. Different declared_origin (even with ALL hashes validly recomputed!) -> refused on merge, never adopted
    const diffOrigin = copyStarterFixture(dir, "diff-origin");
    const diffSub = structuredClone(baseSub);
    diffSub.declared_origin = "https://other.atum-app.example";
    const diffSubBytes = Buffer.from(`${JSON.stringify(diffSub, null, 2)}\n`, "utf8");
    writeFileSync(join(diffOrigin, "submission.json"), diffSubBytes);
    const diffReport = JSON.parse(readFileSync(join(diffOrigin, "conformance-report.json"), "utf8"));
    diffReport.submission_digest = appSubmissionDigest(diffSub);
    diffReport.files = diffReport.files.map((f) =>
      f.path === "submission.json" ? { path: "submission.json", sha256: sha256Hex(diffSubBytes), bytes: diffSubBytes.byteLength } : f,
    );
    writeFileSync(join(diffOrigin, "conformance-report.json"), `${JSON.stringify(diffReport, null, 2)}\n`, "utf8");
    const verifiedDiff = loadAndVerifySubmissionBundle(diffOrigin);
    assert.throws(
      () => mergeSubmissionIntoRegistration(reg, verifiedDiff),
      /submission_declared_origin_mismatch/,
    );

    // 3. Symlinks (symlinked file, symlinked subdir, symlinked bundle root) -> refused
    const symFile = copyStarterFixture(dir, "sym-file");
    const outsideTarget = join(dir, "outside.svg");
    writeFileSync(outsideTarget, readFileSync(join(symFile, "ground.svg")));
    unlinkSync(join(symFile, "ground.svg"));
    symlinkSync(outsideTarget, join(symFile, "ground.svg"));
    assert.throws(() => loadAndVerifySubmissionBundle(symFile), /submission_symlink_refused/);

    const symSubdir = copyStarterFixture(dir, "sym-subdir");
    const outsideDir = join(dir, "outside-dir");
    mkdirSync(outsideDir);
    symlinkSync(outsideDir, join(symSubdir, "assets"));
    assert.throws(() => loadAndVerifySubmissionBundle(symSubdir), /submission_symlink_refused/);

    const realBundle = copyStarterFixture(dir, "real-bundle-for-root-sym");
    const symRoot = join(dir, "sym-root");
    symlinkSync(realBundle, symRoot);
    assert.throws(() => loadAndVerifySubmissionBundle(symRoot), /submission_symlink_refused/);

    // 4. Path traversal (`..` in report.files or MANIFEST.json.assets, NUL byte in path) -> refused
    const travRep = copyStarterFixture(dir, "trav-rep");
    const travReport = JSON.parse(readFileSync(join(travRep, "conformance-report.json"), "utf8"));
    travReport.files.push({ path: "../escape.json", sha256: "a".repeat(64), bytes: 10 });
    writeFileSync(join(travRep, "conformance-report.json"), `${JSON.stringify(travReport, null, 2)}\n`, "utf8");
    assert.throws(() => loadAndVerifySubmissionBundle(travRep), /submission_report_schema_invalid|submission_path_traversal/);

    assert.throws(() => loadAndVerifySubmissionBundle(`${realBundle}\0evil`), /submission_path_traversal/);

    // 5. Non-passing checks (`fail`, `unavailable`), missing required check, `partial: true`, `level: "L1"`, `clean: false`, `conformance_evidence_digest` on report -> refused
    const reportMutations = [
      ["fail_check", (r) => ({ ...r, checks: r.checks.map((c) => (c.id === "H2" ? { id: "H2", status: "fail" } : c)) }), /submission_check_failed/],
      ["unavailable_check", (r) => ({ ...r, checks: r.checks.map((c) => (c.id === "H8" ? { id: "H8", status: "unavailable" } : c)) }), /submission_check_failed/],
      ["missing_required_check", (r) => ({ ...r, checks: r.checks.filter((c) => c.id !== "H1") }), /submission_required_check_missing/],
      ["partial_true", (r) => ({ ...r, partial: true }), /submission_report_partial/],
      ["level_L1", (r) => ({ ...r, level: "L1" }), /submission_report_partial/],
      ["dirty_tree", (r) => ({ ...r, app_revision: { ...r.app_revision, clean: false } }), /submission_dirty_tree/],
      ["report_evidence_digest_key", (r) => ({ ...r, conformance_evidence_digest: "e".repeat(64) }), /submission_report_schema_invalid/],
    ];
    for (const [label, mutate, expectedErr] of reportMutations) {
      const b = copyStarterFixture(dir, `rep-${label}`);
      const rep = mutate(JSON.parse(readFileSync(join(b, "conformance-report.json"), "utf8")));
      writeFileSync(join(b, "conformance-report.json"), `${JSON.stringify(rep, null, 2)}\n`, "utf8");
      assert.throws(() => loadAndVerifySubmissionBundle(b), expectedErr, `expected refusal for ${label}`);
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1c (§4.2 / §4.6): refuses --surface + --submission together and enforces conformance-report evidence boundary", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p1c-boundary-"));
  try {
    const reg = makeStarterReviewedRegistration();
    const rb = makeStarterReadback(reg);
    const verified = loadAndVerifySubmissionBundle(STARTER_SUBMISSION_FIXTURE_DIR);

    // 1. CLI refuses --surface and --submission passed together
    assert.throws(
      () =>
        execFileSync(
          process.execPath,
          [
            "--conditions=react-server",
            "--experimental-strip-types",
            resolve(REPO_ROOT, "scripts/app-promote.mjs"),
            "plan",
            "starter",
            "--surface",
            join(STARTER_SUBMISSION_FIXTURE_DIR, "submission.json"),
            "--submission",
            STARTER_SUBMISSION_FIXTURE_DIR,
          ],
          { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
        ),
      /submission_surface_conflict/,
    );

    // 2. Evidence boundary: refuses --evidence-sha equal to report raw SHA, canonical report SHA, submission digest, or submission file SHA
    for (const badSha of [
      verified.reportFileSha256,
      verified.reportCanonicalSha256,
      verified.submissionDigest,
      verified.submissionFileSha256,
    ]) {
      assert.throws(
        () =>
          assertSubmissionEvidenceBoundary({
            verifiedBundle: verified,
            evidenceRecord: "docs/operations/app-registration.md",
            evidenceSha: badSha,
            repoRoot: REPO_ROOT,
          }),
        /evidence_boundary_violation/,
      );
    }

    // 3. Evidence boundary: refuses --evidence-record pointing inside <dir>
    assert.throws(
      () =>
        assertSubmissionEvidenceBoundary({
          verifiedBundle: verified,
          evidenceRecord: "scripts/fixtures/app-submission/starter/conformance-report.json",
          evidenceSha: "e".repeat(64),
          repoRoot: REPO_ROOT,
        }),
      /evidence_boundary_violation/,
    );

    // 4. Evidence boundary: refuses --evidence-record pointing to a copy of conformance-report.json outside <dir>
    const copiedReport = join(dir, "copied-report.json");
    writeFileSync(copiedReport, readFileSync(join(STARTER_SUBMISSION_FIXTURE_DIR, "conformance-report.json")));
    assert.throws(
      () =>
        assertSubmissionEvidenceBoundary({
          verifiedBundle: verified,
          evidenceRecord: copiedReport,
          evidenceSha: "e".repeat(64),
          repoRoot: dir,
        }),
      /evidence_boundary_violation/,
    );

    // 5. Evidence boundary: refuses reformatted JSON copy of conformance-report.json (even with matching --evidence-sha!)
    const reformattedReport = join(dir, "reformatted-report.json");
    writeFileSync(reformattedReport, JSON.stringify(verified.report));
    assert.throws(
      () =>
        assertSubmissionEvidenceBoundary({
          verifiedBundle: verified,
          evidenceRecord: reformattedReport,
          evidenceSha: sha256Hex(readFileSync(reformattedReport)),
          repoRoot: dir,
        }),
      /evidence_boundary_violation/,
    );

    // 6. P1-1: Evidence boundary enforces byte-hash binding, fails closed on missing/non-regular/malformed JSON,
    //    and validates the COMPLETE S2 `atum.app-conformance-evidence/1` attestation contract!
    const missingRecordPath = join(dir, "does-not-exist.json");
    assert.throws(
      () =>
        assertSubmissionEvidenceBoundary({
          verifiedBundle: verified,
          evidenceRecord: missingRecordPath,
          evidenceSha: "e".repeat(64),
          providerChanged: true,
          repoRoot: dir,
        }),
      /evidence_record_missing/,
    );

    const dirAsRecord = join(dir, "not-a-file-dir");
    mkdirSync(dirAsRecord);
    assert.throws(
      () =>
        assertSubmissionEvidenceBoundary({
          verifiedBundle: verified,
          evidenceRecord: dirAsRecord,
          evidenceSha: "e".repeat(64),
          providerChanged: true,
          repoRoot: dir,
        }),
      /evidence_record_non_regular/,
    );

    const legacyEvidence = join(dir, "operator-evidence.md");
    writeFileSync(legacyEvidence, "# Independent operator conformance run\n\nAll L2 checks passed.\n", "utf8");
    const legacyEvidenceSha = sha256Hex(readFileSync(legacyEvidence));
    assert.equal(
      assertSubmissionEvidenceBoundary({
        verifiedBundle: verified,
        evidenceRecord: legacyEvidence,
        evidenceSha: legacyEvidenceSha,
        providerChanged: true,
        repoRoot: dir,
      }),
      true,
    );

    // Mismatched --evidence-sha vs actual record bytes MUST be refused!
    assert.throws(
      () =>
        assertSubmissionEvidenceBoundary({
          verifiedBundle: verified,
          evidenceRecord: legacyEvidence,
          evidenceSha: "e".repeat(64),
          providerChanged: true,
          repoRoot: dir,
        }),
      /evidence_digest_mismatch/,
    );

    // Symlinked --evidence-record MUST be refused!
    const symEvidence = join(dir, "sym-evidence.md");
    symlinkSync(legacyEvidence, symEvidence);
    assert.throws(
      () =>
        assertSubmissionEvidenceBoundary({
          verifiedBundle: verified,
          evidenceRecord: symEvidence,
          evidenceSha: legacyEvidenceSha,
          providerChanged: true,
          repoRoot: dir,
        }),
      /evidence_boundary_violation/,
    );

    // Malformed JSON (.json or starting with '{') MUST fail closed (never fall through as untyped legacy)!
    const malformedJson = join(dir, "malformed.json");
    writeFileSync(malformedJson, "{ \"profile\": \"atum.app-conformance-evidence/1\", broken", "utf8");
    assert.throws(
      () =>
        assertSubmissionEvidenceBoundary({
          verifiedBundle: verified,
          evidenceRecord: malformedJson,
          evidenceSha: sha256Hex(readFileSync(malformedJson)),
          providerChanged: true,
          repoRoot: dir,
        }),
      /evidence_record_invalid_json/,
    );

    const malformedBraceTxt = join(dir, "malformed.txt");
    writeFileSync(malformedBraceTxt, "{ not json", "utf8");
    assert.throws(
      () =>
        assertSubmissionEvidenceBoundary({
          verifiedBundle: verified,
          evidenceRecord: malformedBraceTxt,
          evidenceSha: sha256Hex(readFileSync(malformedBraceTxt)),
          providerChanged: true,
          repoRoot: dir,
        }),
      /evidence_record_invalid_json/,
    );

    // Complete valid S2 `atum.app-conformance-evidence/1` record whose exact SHA-256 equals --evidence-sha -> ACCEPTED!
    const goodEvidence = join(dir, "good-evidence.json");
    writeFileSync(goodEvidence, `${JSON.stringify(makeCompleteAttestedEvidence(verified), null, 2)}\n`, "utf8");
    const goodEvidenceSha = sha256Hex(readFileSync(goodEvidence));
    assert.equal(
      assertSubmissionEvidenceBoundary({
        verifiedBundle: verified,
        evidenceRecord: goodEvidence,
        evidenceSha: goodEvidenceSha,
        providerChanged: true,
        repoRoot: dir,
      }),
      true,
    );

    // Incomplete / tampered `atum.app-conformance-evidence/1` attestations MUST ALL be refused!
    const badAttestations = [
      ["wrong_submission_digest", { submission_digest: "0".repeat(64) }, /evidence_submission_digest_mismatch/],
      ["only_one_check", { checks: [{ id: "S1", status: "pass" }] }, /evidence_check_failed/],
      [
        "duplicate_check_id",
        {
          checks: [
            ...REQUIRED_SUBMISSION_PASS_CHECK_IDS.map((id) => ({ id, status: "pass" })),
            { id: "S1", status: "pass" },
          ],
        },
        /evidence_check_failed/,
      ],
      [
        "required_check_platform_side",
        {
          checks: REQUIRED_SUBMISSION_PASS_CHECK_IDS.map((id) => ({
            id,
            status: id === "S6" ? "platform_side" : "pass",
          })),
        },
        /evidence_check_failed/,
      ],
      [
        "failed_check",
        {
          checks: REQUIRED_SUBMISSION_PASS_CHECK_IDS.map((id) => ({
            id,
            status: id === "H2" ? "fail" : "pass",
          })),
        },
        /evidence_check_failed/,
      ],
      [
        "unknown_check_status",
        {
          checks: REQUIRED_SUBMISSION_PASS_CHECK_IDS.map((id) => ({
            id,
            status: id === "H3" ? "skipped" : "pass",
          })),
        },
        /evidence_check_failed/,
      ],
      ["missing_runner", { runner: { identity: "", devkit: { name: "x", version: "0.2.0", integrity: "sha512-x" }, node_version: "v24.0.0" } }, /evidence_attestation_invalid/],
      ["missing_devkit_integrity", { runner: { identity: "ci", devkit: { name: "x", version: "0.2.0", integrity: "" }, node_version: "v24.0.0" } }, /evidence_attestation_invalid/],
      ["missing_deployed_revision", { deployed_revision: "   " }, /evidence_attestation_invalid/],
      ["zero_mock_interactions", { live_target: { url: "https://starter.atum-app.example", verified_revision: "git:0000000000000000000000000000000000000000", mock_interactions: { launch_redeems: 0, launch_authorizes: 1, webhook_replies: 1 } } }, /evidence_attestation_invalid/],
      ["untrusted_protocol", { protocol: { name: "@atum-platform/app-protocol", version: "0.3.0", mode: "local-pack", integrity: "sha512-x", trusted_external: false, installed_tree_sha256: "a".repeat(64) } }, /evidence_attestation_invalid/],
      [
        "tampered_vector_hash",
        {
          vectors: verified.report.vectors.map((v, idx) => (idx === 0 ? { ...v, sha256: "0".repeat(64) } : v)),
        },
        /submission_vector_hash_mismatch/,
      ],
    ];
    for (const [label, patch, expectedRe] of badAttestations) {
      const p = join(dir, `bad-att-${label}.json`);
      const doc = makeCompleteAttestedEvidence(verified, patch);
      writeFileSync(p, `${JSON.stringify(doc, null, 2)}\n`, "utf8");
      assert.throws(
        () =>
          assertSubmissionEvidenceBoundary({
            verifiedBundle: verified,
            evidenceRecord: p,
            evidenceSha: sha256Hex(readFileSync(p)),
            providerChanged: true,
            repoRoot: dir,
          }),
        expectedRe,
        `expected refusal for attested evidence case "${label}"`,
      );
    }

    // --provider-unchanged: accepts existing non-report record with non-matching outgoing digest,
    //   refuses outgoing digest matching report raw/canonical SHA or submission file digest!
    assert.equal(
      assertSubmissionEvidenceBoundary({
        verifiedBundle: verified,
        evidenceRecord: legacyEvidence,
        providerUnchanged: true,
        outgoingEvidenceDigest: "b".repeat(64),
        repoRoot: dir,
      }),
      true,
    );
    for (const badOutgoing of [
      verified.reportFileSha256,
      verified.reportCanonicalSha256,
      verified.submissionFileSha256,
      verified.submissionDigest,
      verified.lookAssets[0].sha256,
    ]) {
      assert.throws(
        () =>
          assertSubmissionEvidenceBoundary({
            verifiedBundle: verified,
            evidenceRecord: legacyEvidence,
            providerUnchanged: true,
            outgoingEvidenceDigest: badOutgoing,
            repoRoot: dir,
          }),
        /evidence_boundary_violation/,
      );
    }

    // 7. End-to-end CLI rejects --evidence-sha mismatching --evidence-record, --evidence-sha matching conformance-report.json,
    //    AND rejects --evidence-record pointing inside <dir>
    const regsPath = join(dir, "app-registrations.json");
    const approvalsPath = join(dir, "app-registration-approvals.json");
    const readbackPath = join(dir, "readback.json");
    writeFileSync(regsPath, `${JSON.stringify([reg], null, 2)}\n`, "utf8");
    writeFileSync(approvalsPath, `${JSON.stringify(makeStarterApprovalsFile(reg, rb), null, 2)}\n`, "utf8");
    writeFileSync(readbackPath, `${JSON.stringify(rb, null, 2)}\n`, "utf8");

    assert.throws(
      () =>
        execFileSync(
          process.execPath,
          [
            "--conditions=react-server",
            "--experimental-strip-types",
            resolve(REPO_ROOT, "scripts/app-promote.mjs"),
            "plan",
            "starter",
            "--submission",
            STARTER_SUBMISSION_FIXTURE_DIR,
            "--registrations-file",
            regsPath,
            "--approvals-file",
            approvalsPath,
            "--readback-json",
            readbackPath,
            "--provider-changed",
            "--config-sha",
            "d".repeat(64),
            "--evidence-sha",
            "e".repeat(64),
            "--evidence-record",
            "docs/operations/app-registration.md",
            "--dry-run",
          ],
          { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
        ),
      /evidence_digest_mismatch/,
    );

    assert.throws(
      () =>
        execFileSync(
          process.execPath,
          [
            "--conditions=react-server",
            "--experimental-strip-types",
            resolve(REPO_ROOT, "scripts/app-promote.mjs"),
            "plan",
            "starter",
            "--submission",
            STARTER_SUBMISSION_FIXTURE_DIR,
            "--registrations-file",
            regsPath,
            "--approvals-file",
            approvalsPath,
            "--readback-json",
            readbackPath,
            "--provider-changed",
            "--config-sha",
            "d".repeat(64),
            "--evidence-sha",
            verified.reportFileSha256,
            "--evidence-record",
            "docs/operations/app-registration.md",
            "--dry-run",
          ],
          { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
        ),
      /evidence_boundary_violation/,
    );

    assert.throws(
      () =>
        execFileSync(
          process.execPath,
          [
            "--conditions=react-server",
            "--experimental-strip-types",
            resolve(REPO_ROOT, "scripts/app-promote.mjs"),
            "plan",
            "starter",
            "--submission",
            STARTER_SUBMISSION_FIXTURE_DIR,
            "--registrations-file",
            regsPath,
            "--approvals-file",
            approvalsPath,
            "--readback-json",
            readbackPath,
            "--provider-changed",
            "--config-sha",
            "d".repeat(64),
            "--evidence-sha",
            "e".repeat(64),
            "--evidence-record",
            "scripts/fixtures/app-submission/starter/conformance-report.json",
            "--dry-run",
          ],
          { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
        ),
      /evidence_boundary_violation/,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1c (P1-4, P2-4): never implicitly enables new launch endpoint or grants embed:true; preserves explicit empty session_route_ids / --launch-routes", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p1c-launch-"));
  try {
    const reg = makeStarterReviewedRegistration();
    const regsPath = join(dir, "app-registrations.json");
    const approvalsPath = join(dir, "app-registration-approvals.json");
    const evidenceRecordRel = "docs/operations/app-registration.md";
    const evidenceSha = fileSha256Hex(resolve(REPO_ROOT, evidenceRecordRel));

    const runCliPlan = (readbackObj, extraArgs = [], bundleDir = STARTER_SUBMISSION_FIXTURE_DIR) => {
      const rbPath = join(dir, `rb-${Math.random().toString(16).slice(2)}.json`);
      writeFileSync(regsPath, `${JSON.stringify([reg], null, 2)}\n`, "utf8");
      writeFileSync(approvalsPath, `${JSON.stringify(makeStarterApprovalsFile(reg, readbackObj), null, 2)}\n`, "utf8");
      writeFileSync(rbPath, `${JSON.stringify(readbackObj, null, 2)}\n`, "utf8");
      const stdout = execFileSync(
        process.execPath,
        [
          "--conditions=react-server",
          "--experimental-strip-types",
          resolve(REPO_ROOT, "scripts/app-promote.mjs"),
          "plan",
          "starter",
          "--submission",
          bundleDir,
          "--registrations-file",
          regsPath,
          "--approvals-file",
          approvalsPath,
          "--readback-json",
          rbPath,
          "--provider-changed",
          "--config-sha",
          "d".repeat(64),
          "--evidence-sha",
          evidenceSha,
          "--evidence-record",
          evidenceRecordRel,
          "--dry-run",
          ...extraArgs,
        ],
        { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
      );
      return JSON.parse(stdout);
    };

    // Helper bundle without `manage` so `--launch-state disabled` can be exercised cleanly without Rule 5 manage drop
    const noManageBundle = copyStarterFixture(dir, "no-manage-launch");
    const noManageSub = JSON.parse(readFileSync(join(noManageBundle, "submission.json"), "utf8"));
    delete noManageSub.manage;
    delete noManageSub.surface.manage;
    const noManageSubBytes = Buffer.from(`${JSON.stringify(noManageSub, null, 2)}\n`, "utf8");
    writeFileSync(join(noManageBundle, "submission.json"), noManageSubBytes);
    const noManageRep = JSON.parse(readFileSync(join(noManageBundle, "conformance-report.json"), "utf8"));
    noManageRep.submission_digest = appSubmissionDigest(noManageSub);
    noManageRep.files = noManageRep.files.map((f) =>
      f.path === "submission.json"
        ? { path: "submission.json", sha256: sha256Hex(noManageSubBytes), bytes: noManageSubBytes.byteLength }
        : f,
    );
    writeFileSync(join(noManageBundle, "conformance-report.json"), `${JSON.stringify(noManageRep, null, 2)}\n`, "utf8");

    // 1. P1-4: App with NO outgoing launch endpoint + imported v2 submission WITHOUT --launch-state -> REFUSED!
    const rbNoLaunch = makeStarterReadback(reg);
    rbNoLaunch.observed.outgoing.launch = null;
    assert.throws(() => runCliPlan(rbNoLaunch), /launch_state_required/);

    // 2. P1-4: App with NO outgoing launch endpoint + explicit --launch-state disabled/enabled (NO --embed) -> embed MUST be false!
    const resNoLaunchDisabled = runCliPlan(rbNoLaunch, ["--launch-state", "disabled"], noManageBundle);
    assert.equal(resNoLaunchDisabled.diff.launch.state, "disabled");
    assert.equal(resNoLaunchDisabled.diff.launch.profile, "atum.app-launch/2");
    assert.equal(resNoLaunchDisabled.diff.launch.embed, false);

    const resNoLaunchEnabled = runCliPlan(rbNoLaunch, ["--launch-state", "enabled"]);
    assert.equal(resNoLaunchEnabled.diff.launch.state, "enabled");
    assert.equal(resNoLaunchEnabled.diff.launch.profile, "atum.app-launch/2");
    assert.equal(resNoLaunchEnabled.diff.launch.embed, false);

    // 3. P1-4: App with NO outgoing launch endpoint + explicit --launch-state enabled --embed -> embed is true!
    const resNoLaunchEmbed = runCliPlan(rbNoLaunch, ["--launch-state", "enabled", "--embed"]);
    assert.equal(resNoLaunchEmbed.diff.launch.state, "enabled");
    assert.equal(resNoLaunchEmbed.diff.launch.embed, true);

    // 4. P1-4: Transitioning from outgoing v1 to imported v2 WITHOUT --launch-state -> REFUSED!
    const rbV1 = makeStarterReadback(reg);
    rbV1.observed.outgoing.launch = {
      profile: "atum.app-launch/1",
      path: "/atum/launch",
      session_route_ids: ["chat"],
      approved_audience: null,
      embed_host: false,
      enabled: true,
      declaration_digest: "c".repeat(64),
    };
    assert.throws(() => runCliPlan(rbV1), /launch_state_required/);

    // 5. P1-4: Transitioning from outgoing v1 to imported v2 WITH --launch-state enabled (NO --embed) -> embed MUST be false!
    const resV1ToV2 = runCliPlan(rbV1, ["--launch-state", "enabled"]);
    assert.equal(resV1ToV2.diff.launch.state, "enabled");
    assert.equal(resV1ToV2.diff.launch.profile, "atum.app-launch/2");
    assert.equal(resV1ToV2.diff.launch.embed, false);

    // 6. P1-4: Outgoing v2 with enabled=false, embed_host=false carries reviewed disabled + embed=false!
    const rbV2Disabled = makeStarterReadback(reg);
    rbV2Disabled.observed.outgoing.launch.enabled = false;
    rbV2Disabled.observed.outgoing.launch.embed_host = false;
    const resV2Carry = runCliPlan(rbV2Disabled, [], noManageBundle);
    assert.equal(resV2Carry.diff.launch.state, "disabled");
    assert.equal(resV2Carry.diff.launch.embed, false);

    // 7. P2-4: Explicit empty session_route_ids: [] in submission.launch -> REFUSED (never silently falls back to P1 defaults!)
    const emptyRoutesBundle = copyStarterFixture(dir, "empty-launch-routes");
    const emptyRoutesSub = JSON.parse(readFileSync(join(emptyRoutesBundle, "submission.json"), "utf8"));
    delete emptyRoutesSub.manage;
    delete emptyRoutesSub.surface.manage;
    emptyRoutesSub.launch = {
      profile: "atum.app-launch/2",
      path: "/atum/launch",
      session_route_ids: [],
    };
    const emptyRoutesSubBytes = Buffer.from(`${JSON.stringify(emptyRoutesSub, null, 2)}\n`, "utf8");
    writeFileSync(join(emptyRoutesBundle, "submission.json"), emptyRoutesSubBytes);
    const emptyRoutesRep = JSON.parse(readFileSync(join(emptyRoutesBundle, "conformance-report.json"), "utf8"));
    emptyRoutesRep.submission_digest = appSubmissionDigest(emptyRoutesSub);
    emptyRoutesRep.files = emptyRoutesRep.files.map((f) =>
      f.path === "submission.json"
        ? { path: "submission.json", sha256: sha256Hex(emptyRoutesSubBytes), bytes: emptyRoutesSubBytes.byteLength }
        : f,
    );
    writeFileSync(join(emptyRoutesBundle, "conformance-report.json"), `${JSON.stringify(emptyRoutesRep, null, 2)}\n`, "utf8");

    const rbV2 = makeStarterReadback(reg);
    assert.throws(() => runCliPlan(rbV2, [], emptyRoutesBundle), /launch_invalid: launch session_route_ids must be a non-empty array/);

    // 8. P2-4: Explicit empty `--launch-routes=""` -> REFUSED (never silently falls back to submission routes or P1 defaults!)
    assert.throws(
      () => runCliPlan(rbV2, ["--launch-routes="]),
      /launch_invalid: launch session_route_ids must be a non-empty array/,
    );

    // 9. P2-4: Omitting `submission.launch` entirely preserves P1 default session_route_ids!
    const noLaunchBundle = copyStarterFixture(dir, "omitted-launch");
    const noLaunchSub = JSON.parse(readFileSync(join(noLaunchBundle, "submission.json"), "utf8"));
    delete noLaunchSub.launch;
    const noLaunchSubBytes = Buffer.from(`${JSON.stringify(noLaunchSub, null, 2)}\n`, "utf8");
    writeFileSync(join(noLaunchBundle, "submission.json"), noLaunchSubBytes);
    const noLaunchRep = JSON.parse(readFileSync(join(noLaunchBundle, "conformance-report.json"), "utf8"));
    noLaunchRep.submission_digest = appSubmissionDigest(noLaunchSub);
    noLaunchRep.files = noLaunchRep.files.map((f) =>
      f.path === "submission.json"
        ? { path: "submission.json", sha256: sha256Hex(noLaunchSubBytes), bytes: noLaunchSubBytes.byteLength }
        : f,
    );
    writeFileSync(join(noLaunchBundle, "conformance-report.json"), `${JSON.stringify(noLaunchRep, null, 2)}\n`, "utf8");
    const resNoSubmissionLaunch = runCliPlan(rbV2, [], noLaunchBundle);
    assert.deepEqual(resNoSubmissionLaunch.diff.launch.session_route_ids, [
      "chat",
      "library",
      "account",
      "settings",
      "library-reader",
    ]);

    // 10. R2 P1-2: Mixed CLI `--submission` + `--launch v2` MUST keep submission launch policy!
    assert.throws(() => runCliPlan(rbNoLaunch, ["--launch", "v2"]), /launch_state_required/);
    const resMixedNoLaunch = runCliPlan(rbNoLaunch, ["--launch", "v2", "--launch-state", "enabled"]);
    assert.equal(resMixedNoLaunch.diff.launch.state, "enabled");
    assert.equal(resMixedNoLaunch.diff.launch.embed, false);

    assert.throws(() => runCliPlan(rbV1, ["--launch", "v2"]), /launch_state_required/);
    const resMixedV1ToV2 = runCliPlan(rbV1, ["--launch", "v2", "--launch-state", "enabled"]);
    assert.equal(resMixedV1ToV2.diff.launch.state, "enabled");
    assert.equal(resMixedV1ToV2.diff.launch.embed, false);

    // 11. R2 P2-1: Valueless or empty `--evidence-sha` rejected under both provider modes
    assert.throws(
      () =>
        execFileSync(
          process.execPath,
          [
            "--conditions=react-server",
            "--experimental-strip-types",
            resolve(REPO_ROOT, "scripts/app-promote.mjs"),
            "plan",
            "starter",
            "--submission",
            STARTER_SUBMISSION_FIXTURE_DIR,
            "--registrations-file",
            regsPath,
            "--approvals-file",
            approvalsPath,
            "--readback-json",
            join(dir, "rb-unchanged-bad-sha.json"),
            "--provider-unchanged",
            "--evidence-sha",
            "--evidence-record",
            evidenceRecordRel,
            "--dry-run",
          ],
          { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
        ),
      /provider_build_conflict|evidence_sha_invalid/,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1c (R2 P1-1): strict S2 attestation rejects placeholder SRI integrity, non-string digests, and invalid or mismatched git revisions", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p1c-r2-attest-"));
  try {
    const verified = loadAndVerifySubmissionBundle(STARTER_SUBMISSION_FIXTURE_DIR);
    const writeAndCheck = (name, doc) => {
      const p = join(dir, `${name}.json`);
      const bytes = Buffer.from(`${JSON.stringify(doc, null, 2)}\n`, "utf8");
      writeFileSync(p, bytes);
      return assertSubmissionEvidenceBoundary({
        verifiedBundle: verified,
        evidenceRecord: p,
        evidenceSha: sha256Hex(bytes),
        providerChanged: true,
        repoRoot: dir,
      });
    };

    // Valid attestation passes
    const good = makeCompleteAttestedEvidence(verified);
    assert.equal(writeAndCheck("good", good), true);

    // Placeholder runner.devkit.integrity rejected
    const badDevkitSri = makeCompleteAttestedEvidence(verified);
    badDevkitSri.runner.devkit.integrity = "sha512-attested-devkit-integrity-pin";
    assert.throws(() => writeAndCheck("bad-devkit-sri", badDevkitSri), /runner\.devkit\.integrity must be a valid sha512 SRI digest/);

    // Placeholder protocol.integrity rejected
    const badProtoSri = makeCompleteAttestedEvidence(verified);
    badProtoSri.protocol.integrity = "sha512-attested-protocol-integrity-pin";
    assert.throws(() => writeAndCheck("bad-proto-sri", badProtoSri), /protocol\.integrity must be a valid sha512 SRI digest/);

    // Non-string installed_tree_sha256 rejected (no String() coercion)
    const nonStrTree = makeCompleteAttestedEvidence(verified);
    nonStrTree.protocol.installed_tree_sha256 = ["a".repeat(64)];
    assert.throws(() => writeAndCheck("nonstr-tree", nonStrTree), /protocol\.installed_tree_sha256 must be a valid 64-hex SHA-256 string/);

    // Non-string tar_sha256 rejected
    const nonStrTar = makeCompleteAttestedEvidence(verified);
    nonStrTar.protocol.tar_sha256 = ["b".repeat(64)];
    assert.throws(() => writeAndCheck("nonstr-tar", nonStrTar), /protocol\.tar_sha256 must be a valid 64-hex SHA-256 string/);

    // Non-string files[].sha256 rejected
    const nonStrFile = makeCompleteAttestedEvidence(verified);
    nonStrFile.files = nonStrFile.files.map((f, idx) => (idx === 0 ? { ...f, sha256: [f.sha256] } : f));
    assert.throws(() => writeAndCheck("nonstr-file", nonStrFile), /invalid sha256\/bytes/);

    // Malformed git: revision rejected
    const badGitFormat = makeCompleteAttestedEvidence(verified, {
      deployed_revision: "git:not-a-hex-sha",
      live_target: {
        ...good.live_target,
        verified_revision: "git:not-a-hex-sha",
      },
    });
    assert.throws(() => writeAndCheck("bad-git-format", badGitFormat), /git: deployed_revision must carry a 7\.\.64-hex commit SHA/);

    // Mismatched git: revision vs submission app_revision.commit rejected
    const mismatchedGit = makeCompleteAttestedEvidence(verified, {
      deployed_revision: `git:${"1".repeat(40)}`,
      live_target: {
        ...good.live_target,
        verified_revision: `git:${"1".repeat(40)}`,
      },
    });
    assert.throws(() => writeAndCheck("mismatch-git", mismatchedGit), /does not match submission app_revision\.commit/);

    // Valid sha256: image digest passes
    const imageDigest = makeCompleteAttestedEvidence(verified, {
      deployed_revision: `sha256:${"c".repeat(64)}`,
      live_target: {
        ...good.live_target,
        verified_revision: `sha256:${"c".repeat(64)}`,
      },
    });
    assert.equal(writeAndCheck("image-digest", imageDigest), true);

    // Malformed sha256: image digest rejected
    const badImageDigest = makeCompleteAttestedEvidence(verified, {
      deployed_revision: "sha256:short",
      live_target: {
        ...good.live_target,
        verified_revision: "sha256:short",
      },
    });
    assert.throws(() => writeAndCheck("bad-image-digest", badImageDigest), /sha256: deployed_revision must carry a 64-hex digest/);

    // R3 P1: Malformed bare revisions (6-hex, 65-hex, arbitrary tag) rejected before commit comparison
    for (const badBare of ["abcdef", "a".repeat(65), "release-latest"]) {
      const badBareDoc = makeCompleteAttestedEvidence(verified, {
        deployed_revision: badBare,
        live_target: {
          ...good.live_target,
          verified_revision: badBare,
        },
      });
      assert.throws(
        () => writeAndCheck(`bad-bare-${badBare.length}`, badBareDoc),
        /deployed_revision must be git:<7\.\.64-hex>, sha256:<64-hex>, or a 7\.\.64-hex commit SHA/,
      );
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P3 (G10 + P1-3 + P1-6 + P2 G10): plan --stage, ambient override refusal, DB-pin-verified unstage/finalize, status staged sync, and atomic writes", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p3-stage-"));
  try {
    const regsPath = join(dir, "app-registrations.json");
    const stagedPath = join(dir, "app-registrations.staged.json");
    const approvalsPath = join(dir, "app-registration-approvals.json");
    const surfacePath = join(dir, "moon-surface.json");
    const rbOutgoingPath = join(dir, "moon-readback-outgoing.json");
    const rbStagedPath = join(dir, "moon-readback-staged.json");
    const planPath = join(dir, "moon-staged.plan.json");

    const baseRegs = JSON.parse(readFileSync(DEFAULT_REGISTRATIONS_PATH, "utf8"));
    const baseApprovals = JSON.parse(readFileSync(DEFAULT_APPROVALS_PATH, "utf8"));
    writeFileSync(regsPath, `${JSON.stringify(baseRegs, null, 2)}\n`, "utf8");
    writeFileSync(stagedPath, "[]\n", "utf8");
    writeFileSync(approvalsPath, `${JSON.stringify(baseApprovals, null, 2)}\n`, "utf8");

    const moonActive = baseRegs.find((e) => e.specialist.id === "moon");
    assert.ok(Array.isArray(moonActive.agentSources) && moonActive.agentSources.length > 0, "moon carries private agentSources");
    const moonActiveDigest = appRegistrationDigest(AppRegistrationSchema.parse(moonActive));
    const moonApproval = baseApprovals.apps.find((a) => a.slug === "moon");
    const moonActiveVer = moonApproval.versions.find((v) => v.state === "active");

    // Candidate surface adds a new route (same specialist config -> satisfies G9).
    const nextSurface = structuredClone(moonActive.surface);
    nextSurface.panel_menu.push({
      id: "horoscope-staged",
      label_vi: "Tử vi staged",
      label_en: "Horoscope Staged",
      icon: "sparkle",
      path: "/horoscope-staged",
    });
    writeFileSync(surfacePath, `${JSON.stringify(nextSurface, null, 2)}\n`, "utf8");

    const moonReadback = makeSyntheticReadback(moonActive);
    moonReadback.observed.app.active_version_id = moonActiveVer.appVersionId;
    moonReadback.observed.outgoing.version.id = moonActiveVer.appVersionId;
    moonReadback.observed.outgoing.version.version = moonActiveVer.label;
    moonReadback.observed.outgoing.launch.approved_audience = moonActive.surface.web_origin;
    moonReadback.observed.outgoing.launch.session_route_ids = [
      "chat",
      "library",
      "library-reader",
      "readings",
      "readings-reader",
      "nhan-duyen",
      "tarot",
      "tarot-reader",
      "do-gio-sinh",
      "top-up",
    ];
    moonReadback.observed.outgoing.panel = {
      profile: "atum.app-panel/1",
      default_page: "nhan-duyen",
      pages: [{ route_id: "nhan-duyen", glyph: "heart" }],
    };
    writeFileSync(rbOutgoingPath, `${JSON.stringify(moonReadback, null, 2)}\n`, "utf8");

    const runPromote = (args, extraEnv = {}) => {
      const env = { ...process.env, ...extraEnv };
      if (!Object.hasOwn(extraEnv, "ATUM_APP_REGISTRATIONS_JSON")) {
        delete env.ATUM_APP_REGISTRATIONS_JSON;
      }
      return JSON.parse(
        execFileSync(
          process.execPath,
          ["--conditions=react-server", "--experimental-strip-types", resolve(REPO_ROOT, "scripts/app-promote.mjs"), ...args],
          { cwd: REPO_ROOT, env, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
        ),
      );
    };

    // P1-3 (G5): plan --stage refuses BEFORE touching staged file when ATUM_APP_REGISTRATIONS_JSON is defined (even empty/whitespace!)
    const badStagedPath = join(dir, "corrupt-staged.json");
    writeFileSync(badStagedPath, "{not valid json", "utf8");
    for (const overrideVal of ["", "   ", JSON.stringify([moonActive])]) {
      assert.throws(
        () =>
          runPromote(
            [
              "plan",
              "moon",
              "--stage",
              "--surface",
              surfacePath,
              "--registrations-file",
              regsPath,
              "--staged-registrations-file",
              badStagedPath,
              "--approvals-file",
              approvalsPath,
              "--readback-json",
              rbOutgoingPath,
              "--provider-unchanged",
              "--evidence-record",
              "docs/operations/2026-09-09-registration-rollout.md",
              "--out",
              join(dir, "override-blocked.plan.json"),
            ],
            { ATUM_APP_REGISTRATIONS_JSON: overrideVal },
          ),
        /staged_override_forbidden/,
      );
    }

    // P2 G10 + P2 G3: failed plan validation (reusing active record path) must NOT strand the immutable plan file!
    const failedPlanPath = join(dir, "should-not-exist.plan.json");
    assert.throws(
      () =>
        runPromote([
          "plan",
          "moon",
          "--stage",
          "--surface",
          surfacePath,
          "--tag",
          "samerecord",
          "--date",
          "20261213",
          "--registrations-file",
          regsPath,
          "--staged-registrations-file",
          stagedPath,
          "--approvals-file",
          approvalsPath,
          "--readback-json",
          rbOutgoingPath,
          "--provider-unchanged",
          "--evidence-record",
          moonActiveVer.record,
          "--out",
          failedPlanPath,
        ]),
      /reuses active record path/,
    );
    assert.equal(existsSync(failedPlanPath), false, "failed validation must not leave a stranded plan file on disk");

    // 1. plan --stage with distinct committed record succeeds
    const stagedPlanOut = runPromote([
      "plan",
      "moon",
      "--stage",
      "--surface",
      surfacePath,
      "--tag",
      "stagedtest",
      "--date",
      "20261213",
      "--registrations-file",
      regsPath,
      "--staged-registrations-file",
      stagedPath,
      "--approvals-file",
      approvalsPath,
      "--readback-json",
      rbOutgoingPath,
      "--provider-unchanged",
      "--evidence-record",
      "docs/operations/2026-09-09-registration-rollout.md",
      "--out",
      planPath,
    ]);
    assert.equal(stagedPlanOut.ok, true);
    const writtenPlan = JSON.parse(readFileSync(planPath, "utf8"));
    assert.equal(writtenPlan.staged, true);
    assert.equal(writtenPlan.outgoing.manifest_digest, moonActiveDigest);
    assert.notEqual(writtenPlan.successor.manifest_digest, moonActiveDigest);

    // Build a readback representing post-cutover DB state (DB active_version_id pinned to staged successor)
    const moonStagedReadback = structuredClone(moonReadback);
    moonStagedReadback.observed.app.active_version_id = writtenPlan.successor.version_id;
    moonStagedReadback.observed.outgoing.version.id = writtenPlan.successor.version_id;
    moonStagedReadback.observed.outgoing.version.version = writtenPlan.successor.label;
    moonStagedReadback.observed.outgoing.version.manifest_digest = writtenPlan.successor.manifest_digest;
    writeFileSync(rbStagedPath, `${JSON.stringify(moonStagedReadback, null, 2)}\n`, "utf8");

    // Active file MUST remain byte-identical!
    assert.equal(readFileSync(regsPath, "utf8"), `${JSON.stringify(baseRegs, null, 2)}\n`);

    // Staged file carries candidate WITHOUT agentSources (G8)
    const stagedAfterPlan = JSON.parse(readFileSync(stagedPath, "utf8"));
    assert.equal(stagedAfterPlan.length, 1);
    assert.equal(stagedAfterPlan[0].specialist.id, "moon");
    assert.equal(Object.hasOwn(stagedAfterPlan[0], "agentSources"), false);
    assert.equal(
      appRegistrationDigest(AppRegistrationSchema.parse(stagedAfterPlan[0])),
      writtenPlan.successor.manifest_digest,
    );

    // Approvals keeps active intact AND appends state: "staged"
    const approvalsAfterPlan = JSON.parse(readFileSync(approvalsPath, "utf8"));
    const moonVersionsAfterPlan = approvalsAfterPlan.apps.find((a) => a.slug === "moon").versions;
    const activeAfter = moonVersionsAfterPlan.filter((v) => v.state === "active");
    const stagedAfter = moonVersionsAfterPlan.filter((v) => v.state === "staged");
    assert.equal(activeAfter.length, 1);
    assert.equal(activeAfter[0].appVersionId, moonActiveVer.appVersionId);
    assert.equal(stagedAfter.length, 1);
    assert.equal(stagedAfter[0].appVersionId, writtenPlan.successor.version_id);
    assert.equal(stagedAfter[0].digest, writtenPlan.successor.manifest_digest);

    // Double-staging same slug is refused
    assert.throws(
      () =>
        runPromote([
          "plan",
          "moon",
          "--stage",
          "--surface",
          surfacePath,
          "--tag",
          "stagedtest2",
          "--registrations-file",
          regsPath,
          "--staged-registrations-file",
          stagedPath,
          "--approvals-file",
          approvalsPath,
          "--readback-json",
          rbOutgoingPath,
          "--provider-unchanged",
          "--evidence-record",
          "docs/operations/2026-09-09-registration-rollout.md",
          "--out",
          join(dir, "moon-staged2.plan.json"),
        ]),
      /staged_already_present/,
    );

    // 2. status reports staged digest, approval_ok: true, and three_way_in_sync: true when DB pins staged (P2 G10)
    const statusPostCutover = runPromote([
      "status",
      "moon",
      "--registrations-file",
      regsPath,
      "--staged-registrations-file",
      stagedPath,
      "--approvals-file",
      approvalsPath,
      "--readback-json",
      rbStagedPath,
    ]);
    assert.equal(statusPostCutover[0].approval_ok, true);
    assert.equal(statusPostCutover[0].staged_digest, writtenPlan.successor.manifest_digest);
    assert.equal(statusPostCutover[0].staged_version_id, writtenPlan.successor.version_id);
    assert.equal(statusPostCutover[0].db.selected_entry, "staged");
    assert.equal(statusPostCutover[0].db.db_pin_matches, "staged");
    assert.equal(statusPostCutover[0].db.three_way_in_sync, true);

    // P1-3 (G5): non-staged status under ATUM_APP_REGISTRATIONS_JSON skips staged file completely (even if staged is corrupt!)
    const statusUnderOverride = runPromote(
      [
        "status",
        "moon",
        "--registrations-file",
        regsPath,
        "--staged-registrations-file",
        badStagedPath,
        "--approvals-file",
        approvalsPath,
      ],
      { ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([moonActive]) },
    );
    assert.equal(statusUnderOverride[0].override_active, true);
    assert.equal(statusUnderOverride[0].staged_ignored, true);
    assert.equal(statusUnderOverride[0].approval_ok, true);
    assert.equal(statusUnderOverride[0].staged_digest, undefined);

    // 3. verifyRollbackTree passes on valid staged plan, refuses ambient override (P1-3), and refuses missing/wrong pre-cleanup staged entry (P2 G10)
    assert.throws(
      () =>
        verifyRollbackTree({
          plan: writtenPlan,
          planSha256: stagedPlanOut.plan_sha256,
          registrationsPath: regsPath,
          stagedRegistrationsPath: badStagedPath,
          approvalsPath,
          env: { ATUM_APP_REGISTRATIONS_JSON: "" },
        }),
      /staged_override_forbidden/,
    );
    const emptyStagedPath = join(dir, "empty-staged.json");
    writeFileSync(emptyStagedPath, "[]\n", "utf8");
    assert.throws(
      () =>
        verifyRollbackTree({
          plan: writtenPlan,
          planSha256: stagedPlanOut.plan_sha256,
          registrationsPath: regsPath,
          stagedRegistrationsPath: emptyStagedPath,
          approvalsPath,
        }),
      /rollback_tree_staged_missing/,
    );
    const treeCheck = verifyRollbackTree({
      plan: writtenPlan,
      planSha256: stagedPlanOut.plan_sha256,
      registrationsPath: regsPath,
      stagedRegistrationsPath: stagedPath,
      approvalsPath,
    });
    assert.equal(treeCheck.passed, true);
    assert.equal(treeCheck.restored_digest, moonActiveDigest);
    assert.equal(treeCheck.registration_check_passed, true);
    assert.equal(treeCheck.approvals_test_passed, true);

    // 4. P1-3 & P1-6: unstage & finalize gates
    // Dry-run preview works cleanly without mutating files
    const unstageDry = unstageRegistration({
      slug: "moon",
      registrationsPath: regsPath,
      stagedRegistrationsPath: stagedPath,
      approvalsPath,
      markSuperseded: true,
      dryRun: true,
    });
    assert.equal(unstageDry.approval_action, "superseded");
    assert.equal(unstageDry.evidence_verified, false);
    assert.equal(JSON.parse(readFileSync(stagedPath, "utf8")).length, 1);

    const finalizeDry = finalizeStagedRegistration({
      slug: "moon",
      registrationsPath: regsPath,
      stagedRegistrationsPath: stagedPath,
      approvalsPath,
      dryRun: true,
    });
    assert.equal(finalizeDry.evidence_verified, false);
    assert.equal(JSON.parse(readFileSync(stagedPath, "utf8")).length, 1);

    // Ambient override blocks both unstage and finalize BEFORE touching staged file
    assert.throws(
      () =>
        runPromote(
          ["unstage", "moon", "--staged-registrations-file", badStagedPath, "--dry-run"],
          { ATUM_APP_REGISTRATIONS_JSON: "" },
        ),
      /staged_override_forbidden/,
    );
    assert.throws(
      () =>
        runPromote(
          ["finalize", "moon", "--staged-registrations-file", badStagedPath, "--dry-run"],
          { ATUM_APP_REGISTRATIONS_JSON: "   " },
        ),
      /staged_override_forbidden/,
    );

    // P1-6 negative: unstage refuses when DB pin is currently on the STAGED version!
    assert.throws(
      () =>
        runPromote([
          "unstage",
          "moon",
          "--plan",
          planPath,
          "--readback-json",
          rbStagedPath,
          "--mark-superseded",
          "--registrations-file",
          regsPath,
          "--staged-registrations-file",
          stagedPath,
          "--approvals-file",
          approvalsPath,
        ]),
      /unstage_db_pin_on_staged/,
    );
    // P1-6 negative: unstage refuses without DB evidence
    assert.throws(
      () =>
        runPromote([
          "unstage",
          "moon",
          "--plan",
          planPath,
          "--registrations-file",
          regsPath,
          "--staged-registrations-file",
          stagedPath,
          "--approvals-file",
          approvalsPath,
        ]),
      /unstage_db_evidence_required/,
    );

    // Save snapshot before unstage vs finalize real runs
    const stagedSnapshot = readFileSync(stagedPath, "utf8");
    const approvalsSnapshot = readFileSync(approvalsPath, "utf8");

    // Unstage succeeds when DB pin is verified on outgoing active version
    const unstageReal = runPromote([
      "unstage",
      "moon",
      "--plan",
      planPath,
      "--readback-json",
      rbOutgoingPath,
      "--mark-superseded",
      "--registrations-file",
      regsPath,
      "--staged-registrations-file",
      stagedPath,
      "--approvals-file",
      approvalsPath,
    ]);
    assert.equal(unstageReal.ok, true);
    assert.equal(unstageReal.evidence_verified, true);
    assert.equal(unstageReal.approval_action, "superseded");
    assert.deepEqual(JSON.parse(readFileSync(stagedPath, "utf8")), []);
    const approvalsAfterUnstage = JSON.parse(readFileSync(approvalsPath, "utf8"));
    const moonVersUnstaged = approvalsAfterUnstage.apps.find((a) => a.slug === "moon").versions;
    assert.equal(moonVersUnstaged.filter((v) => v.state === "staged").length, 0);
    assert.equal(
      moonVersUnstaged.find((v) => v.appVersionId === writtenPlan.successor.version_id).state,
      "superseded",
    );

    // 5. Restore snapshot and test finalize P1-6 gates
    writeFileSync(stagedPath, stagedSnapshot, "utf8");
    writeFileSync(approvalsPath, approvalsSnapshot, "utf8");

    const confirmToken = `moon@${writtenPlan.successor.manifest_digest.slice(0, 12)}`;

    // P1-6 negative: finalize refuses while DB pin is STILL on outgoing!
    assert.throws(
      () =>
        runPromote([
          "finalize",
          "moon",
          "--plan",
          planPath,
          "--readback-json",
          rbOutgoingPath,
          "--confirm-finalize",
          confirmToken,
          "--registrations-file",
          regsPath,
          "--staged-registrations-file",
          stagedPath,
          "--approvals-file",
          approvalsPath,
        ]),
      /finalize_db_pin_on_outgoing/,
    );
    // P1-6 negative: finalize refuses without rollback-window closure confirmation
    assert.throws(
      () =>
        runPromote([
          "finalize",
          "moon",
          "--plan",
          planPath,
          "--readback-json",
          rbStagedPath,
          "--registrations-file",
          regsPath,
          "--staged-registrations-file",
          stagedPath,
          "--approvals-file",
          approvalsPath,
        ]),
      /finalize_window_not_closed/,
    );
    // P1-6 negative: finalize refuses without DB readback evidence
    assert.throws(
      () =>
        runPromote([
          "finalize",
          "moon",
          "--plan",
          planPath,
          "--confirm-finalize",
          confirmToken,
          "--registrations-file",
          regsPath,
          "--staged-registrations-file",
          stagedPath,
          "--approvals-file",
          approvalsPath,
        ]),
      /finalize_db_evidence_required/,
    );

    // Finalize succeeds when DB readback confirms staged successor is live + plan + rollback-window closure
    const finalizeOut = runPromote([
      "finalize",
      "moon",
      "--plan",
      planPath,
      "--readback-json",
      rbStagedPath,
      "--rollback-window-closed",
      "24h soak clean, zero rollback signals",
      "--confirm-finalize",
      confirmToken,
      "--registrations-file",
      regsPath,
      "--staged-registrations-file",
      stagedPath,
      "--approvals-file",
      approvalsPath,
    ]);
    assert.equal(finalizeOut.ok, true);
    assert.equal(finalizeOut.evidence_verified, true);
    assert.equal(finalizeOut.promoted_version_id, writtenPlan.successor.version_id);
    assert.equal(finalizeOut.promoted_digest, writtenPlan.successor.manifest_digest);
    assert.equal(finalizeOut.superseded_version_id, moonActiveVer.appVersionId);
    assert.equal(finalizeOut.preserved_agent_sources, true);
    assert.deepEqual(JSON.parse(readFileSync(stagedPath, "utf8")), []);

    const regsAfterFinalize = JSON.parse(readFileSync(regsPath, "utf8"));
    const moonFinal = regsAfterFinalize.find((e) => e.specialist.id === "moon");
    assert.deepEqual(moonFinal.agentSources, moonActive.agentSources);
    assert.equal(
      appRegistrationDigest(AppRegistrationSchema.parse(moonFinal)),
      writtenPlan.successor.manifest_digest,
    );
    const approvalsAfterFinalize = JSON.parse(readFileSync(approvalsPath, "utf8"));
    const moonFinalVers = approvalsAfterFinalize.apps.find((a) => a.slug === "moon").versions;
    assert.equal(moonFinalVers.find((v) => v.appVersionId === moonActiveVer.appVersionId).state, "superseded");
    assert.equal(moonFinalVers.find((v) => v.appVersionId === writtenPlan.successor.version_id).state, "active");
    assert.equal(moonFinalVers.filter((v) => v.state === "staged").length, 0);

    // Validate final state via checkBundledRegistrations
    const finalProblems = checkBundledRegistrations(
      regsAfterFinalize.map((e) => ({ slug: e.specialist.id, appId: e.appId, digest: appRegistrationDigest(e) })),
      approvalsAfterFinalize,
      [],
    );
    assert.deepEqual(finalProblems, []);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P3 (G10 + G5 + P1-5): verifyDeployedShellProof validates committed approvals & glyphs at deployed SHA and refuses overrides before reading staged file", async () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p3-shell-proof-"));
  try {
    const baseRegs = JSON.parse(readFileSync(DEFAULT_REGISTRATIONS_PATH, "utf8"));
    const baseApprovals = JSON.parse(readFileSync(DEFAULT_APPROVALS_PATH, "utf8"));
    const moonActive = baseRegs.find((e) => e.specialist.id === "moon");
    const moonActiveVer = baseApprovals.apps.find((a) => a.slug === "moon").versions.find((v) => v.state === "active");
    const moonStaged = structuredClone(moonActive);
    delete moonStaged.agentSources;
    moonStaged.surface.panel_menu.push({
      id: "staged-proof",
      label_vi: "Proof",
      label_en: "Proof",
      icon: "sparkle",
      path: "/staged-proof",
    });
    const activeDigest = appRegistrationDigest(AppRegistrationSchema.parse(moonActive));
    const stagedDigest = appRegistrationDigest(AppRegistrationSchema.parse(moonStaged));
    const stagedVersionId = "44444444-4444-4444-8444-444444444444";

    const makeApprovalsWithStaged = (entry, verId = stagedVersionId) => {
      const next = structuredClone(baseApprovals);
      const digest = appRegistrationDigest(AppRegistrationSchema.parse(entry));
      next.apps.find((a) => a.slug === "moon").versions.push({
        appVersionId: verId,
        digest,
        label: `moon+registration.${digest.slice(0, 12)}+staged.20261213`,
        state: "staged",
        record: "docs/operations/2026-09-09-registration-rollout.md",
      });
      return next;
    };

    const validApprovals = makeApprovalsWithStaged(moonStaged);

    const commitSha = "a".repeat(40);
    const deployId = "dpl_P3StagedProof123";
    const recordPath = join(dir, "deploy-record.json");
    const makeRecord = (override = { present: false, bound_deployment_id: deployId, source: "deploy_env_pull_id" }) => {
      writeFileSync(
        recordPath,
        `${JSON.stringify({
          profile: SHELL_DEPLOY_RECORD_PROFILE,
          deployment_id: deployId,
          alias_deployment_id: deployId,
          commit: commitSha,
          domain: DEFAULT_SHELL_DOMAIN,
          inspect_status: "Ready",
          vercel_project_id: DEFAULT_VERCEL_PROJECT_ID,
          deployment_url: "https://shell-p3-test.vercel.app",
          override,
        }, null, 2)}\n`,
        "utf8",
      );
    };
    makeRecord();

    const inspectText = [
      `id\t${deployId}`,
      `url\thttps://shell-p3-test.vercel.app`,
      `status\t● Ready`,
      `Aliases\thttps://${DEFAULT_SHELL_DOMAIN}`,
    ].join("\n");

    const baseArgs = {
      slug: "moon",
      stagedMode: true,
      activeDigest,
      stagedDigest,
      activeVersionId: moonActiveVer.appVersionId,
      stagedVersionId,
      shellCommit: commitSha,
      shellDeployment: deployId,
      deploymentRecordPath: recordPath,
      env: {},
      readCommitRegistrations: () => JSON.stringify(baseRegs),
      readCommitStagedRegistrations: () => JSON.stringify([moonStaged]),
      readCommitApprovals: () => JSON.stringify(validApprovals),
      execDeploymentInspect: () => inspectText,
      execInspect: () => inspectText,
      execEnvList: () => "OTHER_ENV  Encrypted  Production\n",
    };

    // 1. Forward cutover (target = stagedDigest): passes when active, staged, approvals & glyphs all match
    const forwardProof = await verifyDeployedShellProof({ ...baseArgs, targetDigest: stagedDigest });
    assert.equal(forwardProof.staged_mode, true);
    assert.equal(forwardProof.active_digest, activeDigest);
    assert.equal(forwardProof.staged_digest, stagedDigest);
    assert.equal(forwardProof.active_version_id, moonActiveVer.appVersionId);
    assert.equal(forwardProof.staged_version_id, stagedVersionId);
    assert.equal(forwardProof.approvals_verified, true);
    assert.equal(forwardProof.glyphs_verified, true);
    assert.equal(forwardProof.override_state, "absent");

    // 2. SQL-only rollback (target = activeDigest): same deployment passes without redeploy!
    const rollbackProof = await verifyDeployedShellProof({ ...baseArgs, targetDigest: activeDigest });
    assert.equal(rollbackProof.staged_mode, true);
    assert.equal(rollbackProof.target_digest, activeDigest);

    // 3. Missing staged entry in commit -> refused
    await assert.rejects(
      () => verifyDeployedShellProof({ ...baseArgs, targetDigest: stagedDigest, readCommitStagedRegistrations: () => "[]" }),
      /shell_proof_staged_missing_app/,
    );

    // 4. Staged entry digest mismatch -> refused
    const otherStaged = structuredClone(moonStaged);
    otherStaged.presentation = { affiliation: "partner" };
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: stagedDigest,
          readCommitStagedRegistrations: () => JSON.stringify([otherStaged]),
          readCommitApprovals: () => JSON.stringify(makeApprovalsWithStaged(otherStaged)),
        }),
      /shell_proof_staged_digest_mismatch/,
    );

    // 5. P1-5 negative: deployed commit missing staged approval record -> refused!
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: stagedDigest,
          readCommitApprovals: () => JSON.stringify(baseApprovals),
        }),
      /shell_proof_staged_approval_invalid.*staged_approval_missing/,
    );

    // 6. P1-5 negative: deployed commit staged approval has mismatched appVersionId -> refused!
    const wrongVerApprovals = makeApprovalsWithStaged(moonStaged, "55555555-5555-4555-8555-555555555555");
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: stagedDigest,
          readCommitApprovals: () => JSON.stringify(wrongVerApprovals),
        }),
      /shell_proof_staged_approval_invalid/,
    );

    // 7. P1-5 negative: deployed commit containing unapproved staged glyph -> refused even with matching approval!
    const badGlyphStaged = structuredClone(moonActive);
    delete badGlyphStaged.agentSources;
    badGlyphStaged.surface.panel_menu.push({
      id: "bad-glyph",
      label_vi: "Bad",
      label_en: "Bad",
      icon: "not-a-glyph",
      path: "/bad-glyph",
    });
    const badGlyphDigest = appRegistrationDigest(AppRegistrationSchema.parse(badGlyphStaged));
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: badGlyphDigest,
          stagedDigest: badGlyphDigest,
          readCommitStagedRegistrations: () => JSON.stringify([badGlyphStaged]),
          readCommitApprovals: () => JSON.stringify(makeApprovalsWithStaged(badGlyphStaged)),
        }),
      /shell_proof_staged_glyph_invalid/,
    );

    // 8. Staged entry violating G8 (agentSources) or G9 (specialist config diff) -> refused
    const g8Bad = structuredClone(moonStaged);
    g8Bad.agentSources = [];
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: stagedDigest,
          readCommitStagedRegistrations: () => JSON.stringify([g8Bad]),
        }),
      /shell_proof_staged_invalid.*staged_agent_sources_forbidden/,
    );

    const g9Bad = structuredClone(moonStaged);
    g9Bad.specialist.name = "Mutated";
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: stagedDigest,
          readCommitStagedRegistrations: () => JSON.stringify([g9Bad]),
        }),
      /shell_proof_staged_invalid.*staged_specialist_config_mismatch/,
    );

    // 9. Active entry mismatch in commit -> refused
    const wrongActiveRegs = structuredClone(baseRegs);
    wrongActiveRegs.find((e) => e.specialist.id === "moon").presentation = { affiliation: "partner" };
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: stagedDigest,
          readCommitRegistrations: () => JSON.stringify(wrongActiveRegs),
        }),
      /shell_proof_digest_mismatch/,
    );

    // 10. P1-3 (G5): ambient override, deploy record override, or env-pull override MUST fail BEFORE reading staged file!
    const failIfStagedRead = () => {
      throw new Error("should_not_read_staged_under_override");
    };
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: stagedDigest,
          env: { ATUM_APP_REGISTRATIONS_JSON: "" },
          readCommitStagedRegistrations: failIfStagedRead,
        }),
      /shell_proof_staged_override_forbidden/,
    );
    makeRecord({
      present: true,
      bound_deployment_id: deployId,
      source: "deploy_env_pull_id",
      slug_digests: { moon: stagedDigest },
    });
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: stagedDigest,
          readCommitStagedRegistrations: failIfStagedRead,
        }),
      /shell_proof_staged_override_forbidden/,
    );
    makeRecord();
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseArgs,
          targetDigest: stagedDigest,
          readCommitStagedRegistrations: failIfStagedRead,
          execEnvList: () => "ATUM_APP_REGISTRATIONS_JSON  Encrypted  Production\n",
          execEnvPullOverrideJson: () => JSON.stringify([moonStaged]),
        }),
      /shell_proof_staged_override_forbidden/,
    );

    // 11. Verify DEFAULT_STAGED_REGISTRATIONS_PATH exists and is empty [] at rest
    assert.deepEqual(JSON.parse(readFileSync(DEFAULT_STAGED_REGISTRATIONS_PATH, "utf8")), []);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P3 (Sol R2 P1, G5/G10): override-backed ordinary plan and verifyRollbackTree ignore unrelated staged approvals while preserving committed files", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p3-override-ordinary-"));
  try {
    const regsPath = join(dir, "app-registrations.json");
    const preRegsPath = join(dir, "app-registrations.pre.json");
    const stagedPath = join(dir, "app-registrations.staged.json");
    const approvalsPath = join(dir, "app-registration-approvals.json");
    const baseRegs = JSON.parse(readFileSync(DEFAULT_REGISTRATIONS_PATH, "utf8"));
    const baseApprovals = JSON.parse(readFileSync(DEFAULT_APPROVALS_PATH, "utf8"));

    // Add a valid staged successor & approval for an UNRELATED app (skinexa)
    const skinexaBase = baseRegs.find((e) => e.specialist.id === "skinexa");
    const skinexaStaged = structuredClone(skinexaBase);
    delete skinexaStaged.agentSources;
    skinexaStaged.presentation = { ...(skinexaStaged.presentation ?? {}), roster_default: false };
    const skinexaStagedDigest = appRegistrationDigest(AppRegistrationSchema.parse(skinexaStaged));
    const skinexaStagedVersionId = "99999999-9999-4999-8999-999999999991";
    const approvalsWithSkinexaStage = structuredClone(baseApprovals);
    approvalsWithSkinexaStage.apps.find((a) => a.slug === "skinexa").versions.push({
      appVersionId: skinexaStagedVersionId,
      digest: skinexaStagedDigest,
      label: `2026-12-13-staged-${skinexaStagedDigest.slice(0, 12)}`,
      state: "staged",
      record: "docs/promotions/skinexa-stage-test.plan.json",
    });

    writeFileSync(regsPath, `${JSON.stringify(baseRegs, null, 2)}\n`, "utf8");
    writeFileSync(preRegsPath, `${JSON.stringify(baseRegs, null, 2)}\n`, "utf8");
    // Deliberately write corrupt JSON to staged file to prove override mode NEVER reads it
    writeFileSync(stagedPath, "{corrupt-staged-json", "utf8");
    writeFileSync(approvalsPath, `${JSON.stringify(approvalsWithSkinexaStage, null, 2)}\n`, "utf8");

    // Prepare ordinary Moon surface edit and outgoing readback
    const moonBase = baseRegs.find((e) => e.specialist.id === "moon");
    const moonOutgoingDigest = appRegistrationDigest(AppRegistrationSchema.parse(moonBase));
    const moonActiveApproval = baseApprovals.apps.find((a) => a.slug === "moon").versions.find((v) => v.state === "active");
    const readbackPath = join(dir, "moon-readback.json");
    const moonReadback = makeSyntheticReadback(moonBase);
    moonReadback.observed.app.active_version_id = moonActiveApproval.appVersionId;
    moonReadback.observed.outgoing.version.id = moonActiveApproval.appVersionId;
    moonReadback.observed.outgoing.version.version = moonActiveApproval.label;
    moonReadback.observed.outgoing.launch.approved_audience = moonBase.surface.web_origin;
    moonReadback.observed.outgoing.launch.session_route_ids = [
      "chat",
      "library",
      "library-reader",
      "readings",
      "readings-reader",
      "nhan-duyen",
      "tarot",
      "tarot-reader",
      "do-gio-sinh",
      "top-up",
    ];
    moonReadback.observed.outgoing.panel = {
      profile: "atum.app-panel/1",
      default_page: "nhan-duyen",
      pages: [{ route_id: "nhan-duyen", glyph: "heart" }],
    };
    writeFileSync(readbackPath, `${JSON.stringify(moonReadback, null, 2)}\n`, "utf8");
    const surfacePath = join(dir, "moon-surface.json");
    const nextSurface = structuredClone(moonBase.surface);
    nextSurface.panel_menu.push({
      id: "horoscope-override-ordinary",
      label_vi: "Tử vi thường",
      label_en: "Ordinary Horoscope",
      icon: "sparkle",
      path: "/horoscope-ordinary",
    });
    writeFileSync(surfacePath, `${JSON.stringify(nextSurface, null, 2)}\n`, "utf8");
    const planPath = join(dir, "moon-ordinary.plan.json");

    // 1. Ordinary CLI `plan moon` under ATUM_APP_REGISTRATIONS_JSON override MUST succeed,
    //    never read the corrupt staged file, and preserve Skinexa's unrelated staged approval!
    const planRun = execFileSync(
      process.execPath,
      [
        "--conditions=react-server",
        "--experimental-strip-types",
        resolve(REPO_ROOT, "scripts/app-promote.mjs"),
        "plan",
        "moon",
        "--surface",
        surfacePath,
        "--readback-json",
        readbackPath,
        "--provider-unchanged",
        "--evidence-record",
        "docs/operations/app-registration.md",
        "--registrations-file",
        regsPath,
        "--staged-registrations-file",
        stagedPath,
        "--approvals-file",
        approvalsPath,
        "--out",
        planPath,
      ],
      {
        cwd: REPO_ROOT,
        env: { ...process.env, ATUM_APP_REGISTRATIONS_JSON: JSON.stringify(baseRegs) },
        encoding: "utf8",
      },
    );
    const planOut = JSON.parse(planRun);
    assert.equal(planOut.ok, true);
    const updatedApprovals = JSON.parse(readFileSync(approvalsPath, "utf8"));
    const preservedSkinexaStage = updatedApprovals.apps
      .find((a) => a.slug === "skinexa")
      .versions.find((v) => v.state === "staged");
    assert.equal(preservedSkinexaStage?.appVersionId, skinexaStagedVersionId);
    assert.equal(readFileSync(stagedPath, "utf8"), "{corrupt-staged-json");

    // 2. Ordinary verifyRollbackTree under the same override MUST succeed including BOTH
    //    real subprocesses (`app-registration.mjs --check` AND `app-registration-approvals.test.ts`),
    //    while preserving the committed approvals & staged file untouched!
    const plan = JSON.parse(readFileSync(planPath, "utf8"));
    const rollbackResult = verifyRollbackTree({
      plan,
      planSha256: planOut.plan_sha256,
      predecessorRegistrationsPath: preRegsPath,
      registrationsPath: regsPath,
      stagedRegistrationsPath: stagedPath,
      approvalsPath,
      env: { ...process.env, ATUM_APP_REGISTRATIONS_JSON: JSON.stringify(baseRegs) },
    });
    assert.equal(rollbackResult.passed, true);
    assert.equal(rollbackResult.registration_check_passed, true);
    assert.equal(rollbackResult.approvals_test_passed, true);
    assert.equal(rollbackResult.restored_digest, moonOutgoingDigest);
    assert.equal(readFileSync(stagedPath, "utf8"), "{corrupt-staged-json");
    const afterApprovals = JSON.parse(readFileSync(approvalsPath, "utf8"));
    assert.equal(
      afterApprovals.apps.find((a) => a.slug === "skinexa").versions.find((v) => v.state === "staged")?.appVersionId,
      skinexaStagedVersionId,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// ============================================================================
// Slice P1b: First-activation mode (`kind: "first"`) unit & CLI tests (§3.8)
// ============================================================================

function makeFirstActivationFixture(overrides = {}) {
  const appId = overrides.appId ?? "88880000-0000-4000-8000-000000000001";
  const draftId = overrides.draftId ?? "88880000-0000-4000-8000-000000000101";
  const successorId = overrides.successorId ?? "88880000-0000-4000-8000-000000000102";
  const invokeCredId = "88880000-0000-4000-8000-000000000201";
  const lcCredId = "88880000-0000-4000-8000-000000000202";
  const launchCredId = "88880000-0000-4000-8000-000000000203";
  const claimCredId = "88880000-0000-4000-8000-000000000204";
  const slug = overrides.slug ?? "pine";
  const origin = overrides.origin ?? "https://pine.example.com";

  const registration = AppRegistrationSchema.parse({
    appId,
    specialist: {
      id: slug,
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
    connection: { authorizeUrl: `${origin}/atum/connect` },
    surface: {
      web_origin: origin,
      panel_menu: [
        { id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" },
        { id: "home", label_vi: "Trang chủ", label_en: "Home", icon: "house", path: "/home" },
      ],
      composer_actions: [],
      ios_non_commerce_route_ids: ["chat", "home"],
    },
  });

  const credentials = [
    { id: invokeCredId, direction: "platform_to_app", scopes: ["invoke"] },
    { id: lcCredId, direction: "platform_to_app", scopes: ["lifecycle.deliver"] },
    { id: launchCredId, direction: "app_to_platform", scopes: ["launch.redeem"] },
    { id: claimCredId, direction: "app_to_platform", scopes: ["identity.claim.create"] },
  ].sort((a, b) => a.id.localeCompare(b.id));

  const bot = {
    slug,
    state: "paused",
    guest_enabled: true,
    direct_profile: "atum.turn-memory/2",
    groups_enabled: false,
    retrieval_enabled: false,
    issuer: "https://auth.example.test/",
    matrix_user: `@app-${slug}:example.test`,
    open_route: "chat",
    purchase_route: "chat",
    disclosure_version: 1,
    device_id: "ATUM_APP_BOT_PINE_1",
    acceptance_principals: [],
  };

  const priorRoster = [
    { audience: "public", roster_default: true, roster_order: 15, roster_state: "coming_soon" },
  ];

  const readback = {
    found: true,
    observed: {
      app: {
        id: appId,
        slug,
        status: "disabled",
        launch_policy: "disabled",
        verification_tier: "unverified",
        active_version_id: null,
      },
      outgoing: null,
      lifecycle_source: null,
      credentials: [],
      bot: {
        exists: true,
        slug,
        state: "paused",
        open_route: "chat",
        purchase_route: "chat",
        disclosure_version: 1,
        matrix_bound: true,
        device_generation_present: true,
        catalog_eligible: true,
        catalog_transport_mode: "legacy_turn",
        transport_mode: "legacy_turn",
        raw_bot_api_transport_mode: "none",
        access_revoked: null,
        launch_eligible: false,
        cohort_gated: null,
        roster: priorRoster,
      },
      other_apps: [],
    },
    panel_status: {
      status: "none",
      active_has_panel: false,
      prior_activated_panel_count: 0,
      staged_unactivated_panel_count: 0,
      later_activated_panel_count: 0,
    },
    successor_state: {
      version_id: successorId,
      row_state: "absent",
      has_activation_history: false,
    },
    census: {
      active_links_by_version: {},
      requeueable_envelopes: [],
      unexpired_pending_claims: 0,
      live_callbacks: 0,
      queued_addressed_turn_jobs: 0,
      queued_specialist_turn_jobs: 0,
      queued_private_advisory_turn_jobs: 0,
      unresolved_bot_turns: 0,
      outstanding_launch_codes: 0,
    },
    first_context: {
      draft: {
        id: draftId,
        version: `${slug}-v0+draft`,
        runtime_kind: "remote",
        runtime_base_url: origin,
        protocol_version: 0,
        manifest_digest: "1".repeat(64),
        config_digest: "2".repeat(64),
        status: "draft",
        conformance_status: "untested",
        conformance_evidence_digest: null,
        conformance_checked_at_null: true,
        approved_at_null: true,
        retired_at_null: true,
        first_activated_at_null: true,
      },
      live_credentials: credentials,
      bot_detail: {
        exists: true,
        ...bot,
        mas_user_present: true,
        device_generation: 1,
        device_published: true,
        device_retired: false,
        catalog_eligible: true,
        catalog_transport_mode: "legacy_turn",
        raw_bot_api_transport_mode: "none",
      },
      eligibility: {
        exists: false,
        cohort_gated: null,
        reason: null,
        cohort_member_count: 0,
      },
      roster: priorRoster,
      successor_endpoints: null,
    },
    fingerprint: {
      active_version_id: null,
      successor_row_state: "absent",
      has_activation_history: false,
      projection_sha256: "f".repeat(64),
    },
  };

  const params = {
    slug,
    currentRegistration: registration,
    candidateRegistration: registration,
    readback,
    sourceDraftId: draftId,
    expected: {
      return_uris: [`${origin}/atum/connect/complete`],
      lifecycle: {
        issuer: "https://api.atumplatform.com",
        audience: origin,
        delivery_url: `${origin}/api/atum/link-events`,
        credential_id: lcCredId,
        accepted_profiles: ["atum.app-lifecycle/2"],
      },
      launch: {
        state: "enabled",
        profile: "atum.app-launch/2",
        path: "/atum/launch/panel",
        session_route_ids: ["chat", "home"],
        audience: origin,
        embed: true,
      },
      network_origins: [{ origin: `https://cdn.${slug}.example.com`, kinds: ["connect"] }],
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
        reason: "Pine first activation",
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
    credentials,
    bot,
    prior: {
      status: "disabled",
      active_version_id: null,
      launch_policy: "disabled",
      verification_tier: "unverified",
      roster: priorRoster,
      eligibility_exists: false,
      cohort_member_count: 0,
    },
    restored: {
      status: "disabled",
      active_version_id: null,
      launch_policy: "disabled",
      verification_tier: "unverified",
      roster: priorRoster,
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
    successorVersionId: successorId,
    sqlBodySha256: fileSha256Hex(DEFAULT_FIRST_SQL_BODY_PATH),
  };

  return { registration, readback, params, appId, draftId, successorId, lcCredId };
}

test("P1b (§3.8): ordinary plan refuses null pin naming --first; buildFirstActivationPlan enforces zero defaults & refuses missing fields", () => {
  const { registration, readback, params } = makeFirstActivationFixture();

  // Ordinary successor plan refuses null pin and names --first + required sections
  assert.throws(
    () =>
      buildPromotionPlan({
        slug: "pine",
        currentRegistration: registration,
        candidateRegistration: registration,
        readback,
        providerUnchanged: true,
        evidenceRecord: "docs/operations/app-registration.md",
        sqlBodySha256: fileSha256Hex(DEFAULT_SQL_BODY_PATH),
      }),
    /no_active_version[\s\S]*--first[\s\S]*verification_tier[\s\S]*cohort_gated/,
  );

  // Complete first-activation plan succeeds and binds to app-promote-first-body.sql
  const { plan, diff } = buildFirstActivationPlan(params);
  assert.equal(plan.kind, "first");
  assert.equal(plan.outgoing, undefined);
  assert.equal(defaultSqlBodyPathForPlan(plan), DEFAULT_FIRST_SQL_BODY_PATH);
  assert.equal(assertPlanDigestEquality(plan, appRegistrationDigest(registration)), true);
  assert.equal(diff.kind, "first");
  assert.equal(diff.credentials_count, 4);

  // Missing verification_tier -> refused
  assert.throws(
    () =>
      buildFirstActivationPlan({
        ...params,
        grants: { ...params.grants, verification_tier: undefined },
      }),
    /first_grants_missing: grants\.verification_tier/,
  );

  // Missing cohort_gated -> refused
  assert.throws(
    () =>
      buildFirstActivationPlan({
        ...params,
        grants: {
          ...params.grants,
          eligibility: { ...params.grants.eligibility, cohort_gated: undefined },
        },
      }),
    /first_grants_missing: grants\.eligibility\.cohort_gated/,
  );

  // Missing eligibility.enabled, launch_policy, roster, bot_state, operator -> each refused
  assert.throws(
    () =>
      buildFirstActivationPlan({
        ...params,
        grants: { ...params.grants, launch_policy: undefined },
      }),
    /first_grants_missing: grants\.launch_policy/,
  );
  assert.throws(
    () =>
      buildFirstActivationPlan({
        ...params,
        grants: { ...params.grants, roster: undefined },
      }),
    /first_grants_missing: grants\.roster/,
  );
  assert.throws(
    () =>
      buildFirstActivationPlan({
        ...params,
        grants: { ...params.grants, bot_state: undefined },
      }),
    /first_grants_missing: grants\.bot_state/,
  );
  assert.throws(
    () =>
      buildFirstActivationPlan({
        ...params,
        grants: { ...params.grants, operator: undefined },
      }),
    /first_grants_missing: grants\.operator/,
  );

  // Missing evidence, credentials, bot, prior, restored, sourceDraftId, expected declarations -> each refused
  assert.throws(() => buildFirstActivationPlan({ ...params, evidence: undefined }), /first_evidence_missing/);
  assert.throws(() => buildFirstActivationPlan({ ...params, credentials: [] }), /first_credentials_missing/);
  assert.throws(() => buildFirstActivationPlan({ ...params, bot: undefined }), /first_bot_missing/);
  assert.throws(() => buildFirstActivationPlan({ ...params, prior: undefined }), /first_prior_missing/);
  assert.throws(() => buildFirstActivationPlan({ ...params, restored: undefined }), /first_restored_missing/);
  assert.throws(() => buildFirstActivationPlan({ ...params, sourceDraftId: undefined }), /first_source_draft_missing/);
  assert.throws(
    () => buildFirstActivationPlan({ ...params, expected: { ...params.expected, panel: undefined } }),
    /first_expected_missing: expected\.panel/,
  );
  assert.throws(
    () => buildFirstActivationPlan({ ...params, expected: { ...params.expected, lifecycle: undefined } }),
    /first_expected_missing: expected\.lifecycle/,
  );

  // --provider-unchanged and --stage are forbidden on --first
  assert.throws(
    () => buildFirstActivationPlan({ ...params, providerUnchanged: true }),
    /first_provider_unchanged_forbidden/,
  );
  assert.throws(
    () => buildFirstActivationPlan({ ...params, staged: true }),
    /first_stage_conflict/,
  );

  for (const field of ["eligibility", "roster"]) {
    const partial = structuredClone(readback);
    delete partial.first_context[field];
    assert.throws(() => buildFirstActivationPlan({ ...params, readback: partial }), /first_readback_missing_context/);
  }
  const unknownPin = structuredClone(readback);
  delete unknownPin.observed.app.active_version_id;
  assert.throws(() => buildFirstActivationPlan({ ...params, readback: unknownPin }), /first_requires_null_pin/);

  // Non-null pin refused on --first
  const pinnedReadback = structuredClone(readback);
  pinnedReadback.observed.app.active_version_id = "99990000-0000-4000-8000-000000000001";
  assert.throws(
    () => buildFirstActivationPlan({ ...params, readback: pinnedReadback }),
    /first_requires_null_pin/,
  );
});

test("P1b (§3.8): plan --first updates empty approvals[], supports --surface & --submission, and verifyRollbackTree restores versions[] cleanly", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-p1b-cli-"));
  try {
    const { registration, readback, params, appId, successorId } = makeFirstActivationFixture();
    const baseRegs = JSON.parse(readFileSync(DEFAULT_REGISTRATIONS_PATH, "utf8"));
    const baseApprovals = JSON.parse(readFileSync(DEFAULT_APPROVALS_PATH, "utf8"));
    const baseStaged = JSON.parse(readFileSync(DEFAULT_STAGED_REGISTRATIONS_PATH, "utf8"));

    const regsWithPine = [...baseRegs, registration];
    const approvalsWithPine = {
      ...baseApprovals,
      apps: [...baseApprovals.apps, { slug: "pine", appId, versions: [] }],
    };

    const regsPath = join(dir, "app-registrations.json");
    const preRegsPath = join(dir, "app-registrations.pre.json");
    const stagedPath = join(dir, "app-registrations.staged.json");
    const approvalsPath = join(dir, "app-registration-approvals.json");
    const readbackPath = join(dir, "readback.json");
    const firstConfigPath = join(dir, "first-config.json");
    const surfacePath = join(dir, "surface.json");
    const planPath = join(dir, "pine-first.plan.json");

    writeFileSync(regsPath, `${JSON.stringify(regsWithPine, null, 2)}\n`);
    writeFileSync(preRegsPath, `${JSON.stringify(regsWithPine, null, 2)}\n`);
    writeFileSync(stagedPath, `${JSON.stringify(baseStaged, null, 2)}\n`);
    writeFileSync(approvalsPath, `${JSON.stringify(approvalsWithPine, null, 2)}\n`);
    writeFileSync(readbackPath, `${JSON.stringify(readback, null, 2)}\n`);
    writeFileSync(
      firstConfigPath,
      `${JSON.stringify(
        {
          source_draft_id: params.sourceDraftId,
          expected: params.expected,
          grants: params.grants,
          evidence: params.evidence,
          credentials: params.credentials,
          bot: params.bot,
          prior: params.prior,
          restored: params.restored,
        },
        null,
        2,
      )}\n`,
    );
    writeFileSync(
      surfacePath,
      `${JSON.stringify(
        {
          web_origin: "https://pine.example.com",
          panel_menu: [
            { id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" },
            { id: "home", label_vi: "Trang chủ", label_en: "Home", icon: "house", path: "/home" },
          ],
          composer_actions: [],
          ios_non_commerce_route_ids: ["chat", "home"],
        },
        null,
        2,
      )}\n`,
    );

    // A value-taking option with no argument must not silently replace an explicit false grant.
    for (const flag of ["--cohort-gated", "--eligibility-enabled", "--roster-default"]) {
      assert.throws(() => execFileSync(process.execPath, [
        "--conditions=react-server", "--experimental-strip-types", resolve(REPO_ROOT, "scripts/app-promote.mjs"),
        "plan", "pine", "--first", "--first-config", firstConfigPath, "--readback-json", readbackPath,
        "--registrations-file", regsPath, "--staged-registrations-file", stagedPath,
        "--approvals-file", approvalsPath, "--out", planPath, "--dry-run", flag,
      ], { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }), /invalid_boolean_option/);
    }

    const out = execFileSync(
      process.execPath,
      [
        "--conditions=react-server",
        "--experimental-strip-types",
        resolve(REPO_ROOT, "scripts/app-promote.mjs"),
        "plan",
        "pine",
        "--first",
        "--first-config",
        firstConfigPath,
        "--surface",
        surfacePath,
        "--readback-json",
        readbackPath,
        "--successor-id",
        successorId,
        "--registrations-file",
        regsPath,
        "--staged-registrations-file",
        stagedPath,
        "--approvals-file",
        approvalsPath,
        "--out",
        planPath,
      ],
      { cwd: REPO_ROOT, encoding: "utf8" },
    );
    const parsedOut = JSON.parse(out);
    assert.equal(parsedOut.ok, true);
    const plan = JSON.parse(readFileSync(planPath, "utf8"));
    assert.equal(plan.kind, "first");
    assert.equal(plan.successor.version_id, successorId);

    // Approvals file now has 1 active version for pine (from empty versions: [])
    const updatedApprovals = JSON.parse(readFileSync(approvalsPath, "utf8"));
    const pineApprovals = updatedApprovals.apps.find((a) => a.slug === "pine");
    assert.equal(pineApprovals.versions.length, 1);
    assert.equal(pineApprovals.versions[0].state, "active");
    assert.equal(pineApprovals.versions[0].appVersionId, successorId);

    // Re-calling updateApprovalsForPlan with firstActivation=true refuses when active version already exists
    assert.throws(
      () =>
        updateApprovalsForPlan({
          slug: "pine",
          appId,
          successorVersionId: "88880000-0000-4000-8000-000000000199",
          successorDigest: plan.successor.manifest_digest,
          successorLabel: plan.successor.label,
          planRecordPath: "docs/operations/app-registration.md",
          registrations: JSON.parse(readFileSync(regsPath, "utf8")).map((e) => AppRegistrationSchema.parse(e)),
          firstActivation: true,
          approvalsPath,
        }),
      /first_approval_already_active/,
    );

    // verifyRollbackTree reverts pine approvals back to versions: [] and passes BOTH real checks!
    const treeCheck = verifyRollbackTree({
      plan,
      planSha256: parsedOut.plan_sha256,
      predecessorRegistrationsPath: preRegsPath,
      registrationsPath: regsPath,
      stagedRegistrationsPath: stagedPath,
      approvalsPath,
    });
    assert.equal(treeCheck.passed, true);
    assert.equal(treeCheck.restored_versions_empty, true);
    assert.equal(treeCheck.registration_check_passed, true);
    assert.equal(treeCheck.approvals_test_passed, true);

    // Also verify --submission on plan --first enforces strict P1c submission verification & evidence boundary
    const starterDir = resolve(REPO_ROOT, "scripts/fixtures/app-submission/starter");
    const subReg = AppRegistrationSchema.parse({
      appId: "88880000-0000-4000-8000-000000000099",
      specialist: {
        id: "starter-first",
        name: "Starter First",
        subtitle: { vi: "Trợ lý mẫu", en: "Starter assistant" },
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
      connection: { authorizeUrl: "https://starter.atum-app.example/atum/connect" },
      surface: {
        web_origin: "https://starter.atum-app.example",
        panel_menu: [{ id: "chat", label_vi: "Chat", label_en: "Chat", icon: "chat-circle", path: "/chat" }],
        composer_actions: [],
      },
    });
    const subFixture = makeFirstActivationFixture({
      appId: subReg.appId,
      slug: "starter-first",
      origin: "https://starter.atum-app.example",
    });
    const subRegsPath = join(dir, "sub-regs.json");
    const subApprovalsPath = join(dir, "sub-approvals.json");
    const subReadbackPath = join(dir, "sub-readback.json");
    const subConfigPath = join(dir, "sub-config.json");
    const subPlanPath = join(dir, "sub-first.plan.json");
    const evidenceDocBytes = readFileSync(resolve(REPO_ROOT, "docs/operations/app-registration.md"));
    const evidenceDocSha = sha256Hex(evidenceDocBytes);

    writeFileSync(subRegsPath, `${JSON.stringify([...baseRegs, subReg], null, 2)}\n`);
    writeFileSync(
      subApprovalsPath,
      `${JSON.stringify({ ...baseApprovals, apps: [...baseApprovals.apps, { slug: "starter-first", appId: subReg.appId, versions: [] }] }, null, 2)}\n`,
    );
    writeFileSync(subReadbackPath, `${JSON.stringify(subFixture.readback, null, 2)}\n`);
    writeFileSync(
      subConfigPath,
      `${JSON.stringify(
        {
          source_draft_id: subFixture.params.sourceDraftId,
          expected: {
            ...subFixture.params.expected,
            launch: {
              state: "enabled",
              audience: "https://starter.atum-app.example",
              embed: true,
            },
          },
          grants: subFixture.params.grants,
          evidence: {
            config_digest: "5".repeat(64),
            evidence_digest: evidenceDocSha,
            evidence_record: "docs/operations/app-registration.md",
          },
          credentials: subFixture.params.credentials,
          bot: subFixture.params.bot,
          prior: subFixture.params.prior,
          restored: subFixture.params.restored,
        },
        null,
        2,
      )}\n`,
    );

    const subOut = execFileSync(
      process.execPath,
      [
        "--conditions=react-server",
        "--experimental-strip-types",
        resolve(REPO_ROOT, "scripts/app-promote.mjs"),
        "plan",
        "starter-first",
        "--first",
        "--first-config",
        subConfigPath,
        "--submission",
        starterDir,
        "--readback-json",
        subReadbackPath,
        "--registrations-file",
        subRegsPath,
        "--staged-registrations-file",
        stagedPath,
        "--approvals-file",
        subApprovalsPath,
        "--out",
        subPlanPath,
      ],
      { cwd: REPO_ROOT, encoding: "utf8" },
    );
    const parsedSubOut = JSON.parse(subOut);
    assert.equal(parsedSubOut.ok, true);
    assert.equal(parsedSubOut.submission.profile, "atum.app-submission/1");
    const subPlan = JSON.parse(readFileSync(subPlanPath, "utf8"));
    assert.equal(subPlan.kind, "first");
    assert.equal(subPlan.expected.launch.profile, "atum.app-launch/2");
    assert.equal(subPlan.expected.launch.state, "enabled");

    // Refuses --submission when evidence-record points inside submission dir
    assert.throws(
      () =>
        execFileSync(
          process.execPath,
          [
            "--conditions=react-server",
            "--experimental-strip-types",
            resolve(REPO_ROOT, "scripts/app-promote.mjs"),
            "plan",
            "starter-first",
            "--first",
            "--first-config",
            subConfigPath,
            "--submission",
            starterDir,
            "--evidence-record",
            join(starterDir, "conformance-report.json"),
            "--readback-json",
            subReadbackPath,
            "--registrations-file",
            subRegsPath,
            "--staged-registrations-file",
            stagedPath,
            "--approvals-file",
            subApprovalsPath,
            "--out",
            join(dir, "sub-bad.plan.json"),
          ],
          { cwd: REPO_ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
        ),
      /evidence_boundary_violation/,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("P1b (§3.8): validateRehearsalReceipt, computeCycleAndRecovery (null pin cycles), and verifyPostcommitCatalogOmitted", async () => {
  const { params } = makeFirstActivationFixture();
  const { plan } = buildFirstActivationPlan(params);
  const planSha = sha256Hex(JSON.stringify(plan));
  const bodySha = plan.sql_body_sha256;
  const fp = params.readback.fingerprint;

  const validFirstRehearsal = {
    profile: REHEARSAL_PROFILE,
    plan_kind: "first",
    plan_sha256: planSha,
    sql_body_sha256: bodySha,
    op: "activate",
    transition: "first_activate",
    rehearsed_at: new Date().toISOString(),
    pre_state_fingerprint: fp,
    rollback_proof: {
      rendered_ends_in_rollback_no_commit: true,
      final_command_tag: "ROLLBACK",
      fresh_connection_fingerprint_equal: true,
      successor_absent_on_insert: true,
    },
    local_sequence: {
      passed: true,
      plan_sha256: planSha,
      sql_body_sha256: bodySha,
      seeded_from_observed: true,
      transitions: [...EXPECTED_FIRST_LOCAL_SEQUENCE_TRANSITIONS],
      restored_snapshot_verified: true,
      retained_history_verified: true,
      reactivate_byte_identical: true,
    },
    rollback_tree_check: {
      passed: true,
      plan_sha256: planSha,
      restored_versions_empty: true,
      registration_check_passed: true,
      approvals_test_passed: true,
      tree_digest: "c".repeat(64),
    },
  };

  assert.equal(
    validateRehearsalReceipt({
      rehearsal: validFirstRehearsal,
      planSha256: planSha,
      bodySha256: bodySha,
      op: "activate",
      transition: "first_activate",
      preStateFingerprint: fp,
      planKind: "first",
    }),
    true,
  );
  // Missing restored_snapshot_verified -> refused
  assert.throws(
    () =>
      validateRehearsalReceipt({
        rehearsal: {
          ...validFirstRehearsal,
          local_sequence: { ...validFirstRehearsal.local_sequence, restored_snapshot_verified: false },
        },
        planSha256: planSha,
        bodySha256: bodySha,
        op: "activate",
        transition: "first_activate",
        preStateFingerprint: fp,
        planKind: "first",
      }),
    /rehearsal_local_sequence_invalid/,
  );
  // Missing proof (d) successor_absent_on_insert on first_activate -> refused
  assert.throws(
    () =>
      validateRehearsalReceipt({
        rehearsal: {
          ...validFirstRehearsal,
          rollback_proof: { ...validFirstRehearsal.rollback_proof, successor_absent_on_insert: false },
        },
        planSha256: planSha,
        bodySha256: bodySha,
        op: "activate",
        transition: "first_activate",
        preStateFingerprint: fp,
        planKind: "first",
      }),
    /rehearsal_proof_failed/,
  );

  // Cycle & lost-ack recovery with outgoingVersionId = null across F-1 -> F-2(lost-ack) -> F-4 -> F-5(lost-ack) -> F-3
  const S = plan.successor.version_id;
  const dbT1 = buildDbTransitionId({ planSha256: planSha, appId: plan.app.id, activeVersionId: S, activationEventId: "11110000-0000-4000-8000-000000000001", activationSeq: 1 });
  const dbT2 = buildDbTransitionId({ planSha256: planSha, appId: plan.app.id, activeVersionId: null, activationEventId: "11110000-0000-4000-8000-000000000002", activationSeq: 2 });
  const dbT3 = buildDbTransitionId({ planSha256: planSha, appId: plan.app.id, activeVersionId: S, activationEventId: "11110000-0000-4000-8000-000000000003", activationSeq: 3 });

  const entries = [];
  // Lost ack after F-1: F-2 recovers cycle 1
  const c1 = computeCycleAndRecovery({
    existingEntries: entries,
    planSha256: planSha,
    op: "activate",
    transition: "already_first_activated",
    written: false,
    outgoingVersionId: null,
    successorVersionId: S,
    dbTransitionId: dbT1,
  });
  assert.equal(c1.recovered, true);
  assert.equal(c1.cycle_index, 1);
  assert.equal(c1.from_version_id, null);
  assert.equal(c1.target_version_id, S);
  entries.push({ op: "activate", written: false, ...c1 });

  // Second F-2 retry -> not recovered
  const c1Retry = computeCycleAndRecovery({
    existingEntries: entries,
    planSha256: planSha,
    op: "activate",
    transition: "already_first_activated",
    written: false,
    outgoingVersionId: null,
    successorVersionId: S,
    dbTransitionId: dbT1,
  });
  assert.equal(c1Retry.recovered, false);
  assert.equal(c1Retry.cycle_index, 1);

  // Lost ack after F-4 rollback: F-5 recovers cycle 2 with target_version_id === null
  const c2 = computeCycleAndRecovery({
    existingEntries: entries,
    planSha256: planSha,
    op: "rollback",
    transition: "already_first_rolled_back",
    written: false,
    outgoingVersionId: null,
    successorVersionId: S,
    dbTransitionId: dbT2,
  });
  assert.equal(c2.recovered, true);
  assert.equal(c2.cycle_index, 2);
  assert.equal(c2.from_version_id, S);
  assert.equal(c2.target_version_id, null);
  entries.push({ op: "rollback", written: false, ...c2 });

  // With no local receipts F-5 still proves a lost disable acknowledgement, not an untouched app.
  const rollbackRetry = {
    planSha256: planSha, op: "rollback", transition: "already_first_rolled_back", written: false,
    outgoingVersionId: null, successorVersionId: S, dbTransitionId: dbT2,
  };
  const recoveredDisable = computeCycleAndRecovery({ ...rollbackRetry, existingEntries: [] });
  assert.equal(recoveredDisable.recovered, true);
  assert.equal(recoveredDisable.from_version_id, S);
  assert.equal(recoveredDisable.target_version_id, null);
  assert.equal(recoveredDisable.cycle_index, 1);
  const repeatedDisable = computeCycleAndRecovery({ ...rollbackRetry, existingEntries: [recoveredDisable] });
  assert.equal(repeatedDisable.recovered, false);
  assert.equal(repeatedDisable.cycle_index, 1);

  // F-3 reactivate -> cycle 3 from null -> S
  const c3 = computeCycleAndRecovery({
    existingEntries: entries,
    planSha256: planSha,
    op: "activate",
    transition: "first_reactivate",
    written: true,
    outgoingVersionId: null,
    successorVersionId: S,
    dbTransitionId: dbT3,
  });
  assert.equal(c3.recovered, false);
  assert.equal(c3.cycle_index, 3);
  assert.equal(c3.from_version_id, null);
  assert.equal(c3.target_version_id, S);

  // verifyPostcommitCatalogOmitted verifies omitted vs still-served
  const okOmitted = await verifyPostcommitCatalogOmitted({
    slug: "pine",
    appId: plan.app.id,
    probeCatalog: async () => ({ apps: [{ app: "moon", availability: "available" }] }),
  });
  assert.equal(okOmitted.verified, true);
  const malformedCatalog = await verifyPostcommitCatalogOmitted({
    slug: "pine", appId: plan.app.id, probeCatalog: async () => ({ apps: [{}] }),
  });
  assert.equal(malformedCatalog.verified, false);
  assert.equal(malformedCatalog.reason, "catalog_payload_invalid");
  const badStillServed = await verifyPostcommitCatalogOmitted({
    slug: "pine",
    appId: plan.app.id,
    probeCatalog: async () => ({ apps: [{ app: "pine", app_version_id: S, availability: "available" }] }),
  });
  assert.equal(badStillServed.verified, false);
  assert.equal(badStillServed.reason, "catalog_app_still_served");
  for (const entry of [{ app: "pine", availability: "unavailable" }, { app: "former-name", app_id: plan.app.id }]) {
    const listed = await verifyPostcommitCatalogOmitted({
      slug: "pine", appId: plan.app.id, probeCatalog: async () => ({ apps: [entry] }),
    });
    assert.equal(listed.verified, false);
    assert.equal(listed.reason, "catalog_app_still_served");
  }
});

test("B9 closed plans enforce exact chat-only and linking inventories at creation and reload", () => {
  const { params } = makeFirstActivationFixture();
  params.transport = "bot_api";
  params.readback.first_context.bot_detail.raw_bot_api_transport_mode = "bot_api";
  params.open = { bot_state: "active", launch_policy: params.grants.launch_policy,
    eligibility: { ...params.grants.eligibility }, roster: { state: "available", default: true } };
  Object.assign(params.grants, { bot_state: "paused", launch_policy: "disabled" });
  params.grants.eligibility.enabled = false;
  Object.assign(params.grants.roster, { state: "coming_soon", default: false });
  params.credentials = params.readback.first_context.live_credentials = params.credentials.filter(
    c => c.scopes[0] === "lifecycle.deliver" || c.scopes[0] === "identity.claim.create");
  const linking = buildFirstActivationPlan(params).plan;
  assert.equal(assertPlanDigestEquality(JSON.parse(JSON.stringify(linking))), true);
  for (const credentials of [[], linking.credentials.slice(0, 1),
    linking.credentials.map(c => c.direction === "app_to_platform" ? { ...c, scopes: [...c.scopes, "messages.write"] } : c)]) {
    assert.throws(() => buildFirstActivationPlan({ ...params, credentials }), /credential_inventory/u);
    assert.throws(() => assertPlanDigestEquality({ ...linking, credentials }), /credential_inventory/u);
  }
  for (const change of [{ bot_state: "active" }, { roster: { ...params.grants.roster, default: true } },
    { eligibility: { ...params.grants.eligibility, enabled: true } }, { launch_policy: "linked_only" }]) {
    assert.throws(() => buildFirstActivationPlan({ ...params, grants: { ...params.grants, ...change } }), /first_activation_must_be_closed/u);
  }
  assert.throws(() => assertPlanDigestEquality({ ...linking, open: null }), /open_grants_required/u);
  params.expected.lifecycle = null;
  params.credentials = params.readback.first_context.live_credentials = [];
  const chat = buildFirstActivationPlan(params).plan;
  assert.equal(assertPlanDigestEquality(JSON.parse(JSON.stringify(chat))), true);
  assert.throws(() => assertPlanDigestEquality({ ...chat, transport: "legacy_turn" }), /credentials/u);
  params.readback.first_context.bot_detail.raw_bot_api_transport_mode = "none";
  assert.throws(() => buildFirstActivationPlan(params), /transport_mode/u);
});

test("#1279 follow-up: resolveVercelAuthToken prefers VERCEL_TOKEN and falls back to macOS/Linux Vercel CLI auth.json fail-closed", () => {
  const dir = mkdtempSync(join(tmpdir(), "atum-vercel-auth-token-"));
  try {
    const macHome = join(dir, "mac-home");
    const macAuthPath = join(macHome, "Library", "Application Support", "com.vercel.cli", "auth.json");
    mkdirSync(join(macHome, "Library", "Application Support", "com.vercel.cli"), { recursive: true });
    writeFileSync(macAuthPath, `\uFEFF${JSON.stringify({ token: "mac-cli-token-123" })}\n`, { mode: 0o600 });

    const linuxHome = join(dir, "linux-home");
    const linuxDefaultAuthPath = join(linuxHome, ".local", "share", "com.vercel.cli", "auth.json");
    mkdirSync(join(linuxHome, ".local", "share", "com.vercel.cli"), { recursive: true });
    writeFileSync(linuxDefaultAuthPath, JSON.stringify({ token: "linux-default-token-456" }), { mode: 0o600 });

    const xdgDir = join(dir, "xdg-data");
    const linuxXdgAuthPath = join(xdgDir, "com.vercel.cli", "auth.json");
    mkdirSync(join(xdgDir, "com.vercel.cli"), { recursive: true });
    writeFileSync(linuxXdgAuthPath, JSON.stringify({ token: "linux-xdg-token-789" }), { mode: 0o600 });

    // 1. VERCEL_TOKEN env var always wins over local auth.json
    assert.equal(
      resolveVercelAuthToken({
        env: { VERCEL_TOKEN: "env-token-wins", HOME: macHome },
        platform: "darwin",
      }),
      "env-token-wins",
    );

    // 2. Empty or unset VERCEL_TOKEN falls back to macOS auth.json (with UTF-8 BOM support)
    assert.equal(
      resolveVercelAuthToken({ env: { VERCEL_TOKEN: "", HOME: macHome }, platform: "darwin" }),
      "mac-cli-token-123",
    );
    assert.equal(
      resolveVercelAuthToken({ env: { HOME: macHome }, platform: "darwin" }),
      "mac-cli-token-123",
    );

    // 3. Linux fallback: XDG_DATA_HOME takes precedence over ~/.local/share
    assert.equal(
      resolveVercelAuthToken({
        env: { HOME: linuxHome, XDG_DATA_HOME: xdgDir },
        platform: "linux",
      }),
      "linux-xdg-token-789",
    );
    assert.equal(
      resolveVercelAuthToken({ env: { HOME: linuxHome }, platform: "linux" }),
      "linux-default-token-456",
    );

    const env = { HOME: macHome, XDG_DATA_HOME: xdgDir };
    const readProfile = () => resolveVercelAuthToken({ env, platform: "darwin" });
    assert.equal(readProfile(), "linux-xdg-token-789");
    assert.equal(resolveVercelAuthToken({ env: { ...env, VERCEL_TOKEN: "tok\r\nX-Injected: 1" } }), null);
    assert.equal(resolveVercelAuthToken({ env: {} }), null);

    // An unavailable selected profile must never silently select the default Mac login.
    chmodSync(linuxXdgAuthPath, 0o644);
    assert.equal(readProfile(), null);
    chmodSync(linuxXdgAuthPath, 0o600);
    for (const raw of ["{not-valid-json", '{"token":"   "}', '{"token":23}', JSON.stringify({ token: "x".repeat(65536) })]) {
      writeFileSync(linuxXdgAuthPath, raw);
      assert.equal(readProfile(), null);
    }
    unlinkSync(linuxXdgAuthPath);
    assert.equal(readProfile(), null);
    symlinkSync(macAuthPath, linuxXdgAuthPath);
    assert.equal(readProfile(), null);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("#1279/#1281 follow-up: verifyDeployedShellProof uses 2-endpoint READY contract (/v13/deployments + conditional /v3/env/pull/<prj>/production) and fails closed without leaking secrets", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "atum-runtime-env-http-"));
  const TOKEN = "vercel-secret-bearer-token-9f2c";
  const PRIVATE_KEY = "UNRELATED_PRIVATE_ENV_KEY";
  const PRIVATE_VAL = "private-response-sentinel-7d6f";

  let redirectTargetHits = 0;
  const redirectTargetServer = createHttpServer((_req, res) => {
    redirectTargetHits += 1;
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ env: {} }));
  });
  await new Promise((resolveListen) => redirectTargetServer.listen(0, "127.0.0.1", resolveListen));
  const redirectTargetPort = redirectTargetServer.address().port;

  let handler = (_req, res) => {
    res.writeHead(500, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: { message: "unconfigured_mock" } }));
  };
  let seenRequests = [];
  const openResHandles = new Set();
  const mockApiServer = createHttpServer((req, res) => {
    seenRequests.push({
      method: req.method,
      url: req.url,
      authorization: req.headers.authorization,
    });
    openResHandles.add(res);
    res.on("close", () => openResHandles.delete(res));
    handler(req, res);
  });
  await new Promise((resolveListen) => mockApiServer.listen(0, "127.0.0.1", resolveListen));
  interceptRuntimeEnvPull(t, mockApiServer);

  try {
    const reg = makeSyntheticRegistration();
    const targetDigest = appRegistrationDigest(reg);
    const sha = "a".repeat(40);
    const dpl = "dpl_PrebuiltProd9876";
    const expectedDeploymentPath = `/v13/deployments/${dpl}?teamId=${DEFAULT_VERCEL_ORG_ID}`;
    const expectedEnvPullPath = `/v3/env/pull/${DEFAULT_VERCEL_PROJECT_ID}/production?source=vercel-cli%3Aenv%3Apull&teamId=${DEFAULT_VERCEL_ORG_ID}`;

    const readyDeploymentBody = (overrides = {}) => ({
      id: dpl,
      readyState: "READY",
      target: "production",
      projectId: DEFAULT_VERCEL_PROJECT_ID,
      env: ["OTHER_KEY"],
      ...overrides,
    });

    const routeTwoStep = (step1Handler, step2Handler) => (req, res) => {
      if (req.url === expectedDeploymentPath) {
        return step1Handler(req, res);
      }
      if (req.url === expectedEnvPullPath) {
        return step2Handler(req, res);
      }
      res.writeHead(404, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: `unexpected_path:${req.url}` } }));
    };

    const recordPath = join(dir, "deploy-absent.json");
    writeFileSync(recordPath, JSON.stringify(makeBuilderDeployRecord({ deploymentId: dpl, commit: sha })));

    const inspectText = [
      `  id        ${dpl}`,
      `  name      atum-shell`,
      `  status    ● Ready`,
      `  Aliases`,
      `    ╶ https://${DEFAULT_SHELL_DOMAIN}`,
    ].join("\n");

    const baseProofArgs = {
      slug: "river",
      targetDigest,
      shellCommit: sha,
      shellDeployment: dpl,
      deploymentRecordPath: recordPath,
      expectedProjectId: DEFAULT_VERCEL_PROJECT_ID,
      expectedOrgId: DEFAULT_VERCEL_ORG_ID,
      env: {
        VERCEL_TOKEN: TOKEN,
        ATUM_VERCEL_API_URL: "https://untrusted-env.invalid",
        VERCEL_API_BASE: "https://untrusted-env.invalid",
      },
      // Neither caller options nor environment variables may select the bearer destination.
      vercelApiOrigin: "http://127.0.0.1:" + redirectTargetPort,
      readCommitRegistrations: () => JSON.stringify([reg]),
      execDeploymentInspect: () => inspectText,
      execInspect: () => inspectText,
    };

    const assertNoLeak = (err) => {
      const msg = String(err?.message ?? err);
      assert.ok(!msg.includes(TOKEN), `error message must never leak token: ${msg}`);
      assert.ok(!msg.includes(PRIVATE_KEY), `error message must never leak response key: ${msg}`);
      assert.ok(!msg.includes(PRIVATE_VAL), `error message must never leak response value: ${msg}`);
      return true;
    };

    // Pin check: default API origin is https://api.vercel.com
    assert.equal(DEFAULT_VERCEL_API_ORIGIN, "https://api.vercel.com");

    // Injected CLI hooks still fail closed with zero secret leakage and zero HTTP calls.
    const failHook = () => { throw new Error(`${TOKEN} ${PRIVATE_KEY} ${PRIVATE_VAL}`); };
    for (const hook of ["execDeploymentInspect", "execInspect", "execEnvList", "execEnvPullOverrideJson"]) {
      await assert.rejects(
        () => verifyDeployedShellProof({ ...baseProofArgs, [hook]: failHook }),
        (err) => /^shell_proof_/.test(err.message) && assertNoLeak(err),
      );
    }
    assert.equal(seenRequests.length, 0);

    // 1. READY deployment with `env: ["OTHER_KEY"]` (no `ATUM_APP_REGISTRATIONS_JSON`):
    //    hits ONLY `/v13/deployments/<dpl>?teamId=<orgId>`, NEVER calls `/v3/env/pull/...`,
    //    passes with `project_override_present: false`.
    seenRequests = [];
    handler = routeTwoStep(
      (_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(readyDeploymentBody({ env: ["OTHER_KEY", PRIVATE_KEY] })));
      },
      () => {
        throw new Error("must_not_call_step2_when_override_absent");
      },
    );
    const prebuiltProof = await verifyDeployedShellProof(baseProofArgs);
    assert.equal(prebuiltProof.project_override_present, false);
    assert.equal(prebuiltProof.override_state, "absent");
    assert.deepEqual(seenRequests, [
      { method: "GET", url: expectedDeploymentPath, authorization: `Bearer ${TOKEN}` },
    ]);

    // A matching nested project.id is sufficient when projectId is omitted.
    seenRequests = [];
    handler = routeTwoStep(
      (_req, res) => {
        const body = readyDeploymentBody({ project: { id: DEFAULT_VERCEL_PROJECT_ID } });
        delete body.projectId;
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(body));
      },
      () => {
        throw new Error("must_not_call_step2_when_override_absent");
      },
    );
    const omittedProjectIdProof = await verifyDeployedShellProof(baseProofArgs);
    assert.equal(omittedProjectIdProof.project_override_present, false);
    assert.equal(seenRequests.length, 1);

    // 2. READY deployment with `env: ["ATUM_APP_REGISTRATIONS_JSON"]` in `stagedMode: true`:
    //    hits ONLY `/v13/deployments/<dpl>`, refuses immediately with `shell_proof_staged_override_forbidden`
    //    BEFORE touching staged files or calling `/v3/env/pull/...`!
    const baseRegs = JSON.parse(readFileSync(DEFAULT_REGISTRATIONS_PATH, "utf8"));
    const baseApprovals = JSON.parse(readFileSync(DEFAULT_APPROVALS_PATH, "utf8"));
    const moonActive = baseRegs.find((e) => e.specialist.id === "moon");
    const moonActiveVer = baseApprovals.apps.find((a) => a.slug === "moon").versions.find((v) => v.state === "active");
    const moonStaged = structuredClone(moonActive);
    delete moonStaged.agentSources;
    moonStaged.surface.panel_menu.push({
      id: "staged-http-proof",
      label_vi: "Proof",
      label_en: "Proof",
      icon: "sparkle",
      path: "/staged-http-proof",
    });
    const activeDigest = appRegistrationDigest(AppRegistrationSchema.parse(moonActive));
    const stagedDigest = appRegistrationDigest(AppRegistrationSchema.parse(moonStaged));
    const stagedVersionId = "44444444-4444-4444-8444-444444444444";

    seenRequests = [];
    handler = routeTwoStep(
      (_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(readyDeploymentBody({ env: ["OTHER_KEY", "ATUM_APP_REGISTRATIONS_JSON"] })));
      },
      () => {
        throw new Error("must_not_call_step2_in_staged_mode");
      },
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...baseProofArgs,
          slug: "moon",
          targetDigest: stagedDigest,
          stagedMode: true,
          activeDigest,
          stagedDigest,
          activeVersionId: moonActiveVer.appVersionId,
          stagedVersionId,
          readCommitRegistrations: () => JSON.stringify(baseRegs),
          readCommitStagedRegistrations: () => {
            throw new Error("must_not_read_staged_when_runtime_override_present");
          },
          readCommitApprovals: () => JSON.stringify(baseApprovals),
        }),
      (err) => /shell_proof_staged_override_forbidden/.test(err.message) && assertNoLeak(err),
    );
    assert.deepEqual(seenRequests, [
      { method: "GET", url: expectedDeploymentPath, authorization: `Bearer ${TOKEN}` },
    ]);

    // 3. READY deployment with `env: ["ATUM_APP_REGISTRATIONS_JSON"]` in ordinary mode:
    //    hits `/v13/deployments/<dpl>` THEN `/v3/env/pull/<projectId>/production?source=vercel-cli%3Aenv%3Apull&teamId=<orgId>`,
    //    validates whole-list override matching `targetDigest` -> passes with `project_override_present: true`!
    const overrideJson = JSON.stringify([reg]);
    const matchedOverrideRecordPath = join(dir, "deploy-override.json");
    writeFileSync(
      matchedOverrideRecordPath,
      JSON.stringify(
        makeBuilderDeployRecord({
          deploymentId: dpl,
          commit: sha,
          override: {
            present: true,
            defined: true,
            source: "deploy_env_pull_id",
            bound_deployment_id: dpl,
            sha256: sha256Hex(overrideJson),
            slug_digests: { river: targetDigest },
          },
        }),
      ),
    );
    seenRequests = [];
    handler = routeTwoStep(
      (_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(readyDeploymentBody({ env: ["ATUM_APP_REGISTRATIONS_JSON"] })));
      },
      (_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ env: { ATUM_APP_REGISTRATIONS_JSON: overrideJson, [PRIVATE_KEY]: PRIVATE_VAL } }));
      },
    );
    const matchedProof = await verifyDeployedShellProof({
      ...baseProofArgs,
      deploymentRecordPath: matchedOverrideRecordPath,
    });
    assert.equal(matchedProof.project_override_present, true);
    assert.equal(matchedProof.override_state, "matched");
    assert.deepEqual(seenRequests, [
      { method: "GET", url: expectedDeploymentPath, authorization: `Bearer ${TOKEN}` },
      { method: "GET", url: expectedEnvPullPath, authorization: `Bearer ${TOKEN}` },
    ]);

    // 4. Ephemeral override fail-closed: Step 1 reports `ATUM_APP_REGISTRATIONS_JSON` present,
    //    Step 2 project production env does NOT have `ATUM_APP_REGISTRATIONS_JSON` ->
    //    MUST fail closed (`shell_proof_override_unreadable`), never falling back to bundled!
    seenRequests = [];
    handler = routeTwoStep(
      (_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(readyDeploymentBody({ env: ["OTHER_KEY", "ATUM_APP_REGISTRATIONS_JSON"] })));
      },
      (_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ env: { OTHER_KEY: "1", [PRIVATE_KEY]: PRIVATE_VAL } }));
      },
    );
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) =>
        /shell_proof_override_unreadable:.*override_missing_in_project_env/.test(err.message)
        && assertNoLeak(err),
    );
    assert.deepEqual(seenRequests, [
      { method: "GET", url: expectedDeploymentPath, authorization: `Bearer ${TOKEN}` },
      { method: "GET", url: expectedEnvPullPath, authorization: `Bearer ${TOKEN}` },
    ]);

    // 5. Step 1 negative cases (all fail closed BEFORE Step 2, zero secret/body leakage)
    const step1Only = (step1Fn) =>
      routeTwoStep(step1Fn, () => {
        throw new Error("must_not_call_step2_after_step1_failure");
      });

    // The deployment record and deployment metadata describe the same immutable deployment.
    handler = step1Only((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify(readyDeploymentBody()));
    });
    await assert.rejects(
      () => verifyDeployedShellProof({ ...baseProofArgs, deploymentRecordPath: matchedOverrideRecordPath }),
      (err) => /deployment_override_presence_mismatch/.test(err.message) && assertNoLeak(err),
    );

    // 5a. Non-READY `readyState`
    for (const badState of ["BUILDING", "INITIALIZING", "ERROR", "CANCELED", "Ready", null, undefined]) {
      const body = readyDeploymentBody();
      if (badState === undefined) delete body.readyState;
      else body.readyState = badState;
      handler = step1Only((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(body));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) => /shell_proof_override_unreadable:.*deployment_not_ready/.test(err.message) && assertNoLeak(err),
      );
    }

    // 5b. Non-production `target`
    for (const badTarget of ["preview", "staging", "PRODUCTION", null, undefined]) {
      const body = readyDeploymentBody();
      if (badTarget === undefined) delete body.target;
      else body.target = badTarget;
      handler = step1Only((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(body));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) =>
          /shell_proof_override_unreadable:.*deployment_target_not_production/.test(err.message)
          && assertNoLeak(err),
      );
    }

    // 5c. Require both identities. Every supplied project identifier must agree.
    for (const badProjBody of [
      readyDeploymentBody({ projectId: undefined }),
      readyDeploymentBody({ projectId: undefined, project: {} }),
      readyDeploymentBody({ projectId: "prj_WrongProject999", project: { id: DEFAULT_VERCEL_PROJECT_ID } }),
      readyDeploymentBody({ projectId: "prj_WrongProject999" }),
      readyDeploymentBody({ projectId: null }),
      readyDeploymentBody({ projectId: "" }),
      readyDeploymentBody({ project: { id: "prj_WrongNested999" } }),
    ]) {
      handler = step1Only((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(badProjBody));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) =>
          /shell_proof_override_unreadable:.*deployment_project_mismatch/.test(err.message)
          && assertNoLeak(err),
      );
    }
    for (const id of [undefined, "dpl_DifferentDeployment123"]) {
      handler = step1Only((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(readyDeploymentBody({ id })));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) => /shell_proof_override_unreadable:.*deployment_id_mismatch/.test(err.message) && assertNoLeak(err),
      );
    }

    // 5d. Missing / non-array / non-string `env` and `body.error`
    for (const badEnv of [undefined, null, {}, { OTHER_KEY: "1" }, "ATUM_APP_REGISTRATIONS_JSON", ["OTHER", 123], ["ATUM_APP_REGISTRATIONS_JSON", null]]) {
      const body = readyDeploymentBody();
      if (badEnv === undefined) delete body.env;
      else body.env = badEnv;
      handler = step1Only((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(body));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) => /shell_proof_override_unreadable:.*deployment_env_invalid/.test(err.message) && assertNoLeak(err),
      );
    }
    for (const badMeta of [null, [], { ...readyDeploymentBody(), error: { message: `${PRIVATE_VAL} ${TOKEN}` } }]) {
      handler = step1Only((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(badMeta));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) => /shell_proof_override_unreadable:.*deployment_metadata_invalid/.test(err.message) && assertNoLeak(err),
      );
    }

    // 5e. Pre-flight failures (invalid expectedProjectId / orgId / deploymentId / missing token)
    //     MUST fail BEFORE any HTTP request.
    seenRequests = [];
    const unexpectedInspect = () => { throw new Error("inspect must follow preflight"); };
    const preflightArgs = { ...baseProofArgs, execDeploymentInspect: unexpectedInspect, execInspect: unexpectedInspect };
    const badProjId = "prj_bad/path";
    const badProjRecordPath = join(dir, "deploy-bad-proj.json");
    writeFileSync(
      badProjRecordPath,
      JSON.stringify(makeBuilderDeployRecord({ deploymentId: dpl, commit: sha, projectId: badProjId })),
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...preflightArgs,
          expectedProjectId: badProjId,
          deploymentRecordPath: badProjRecordPath,
        }),
      (err) => /shell_proof_override_unreadable:.*invalid_project_id/.test(err.message) && assertNoLeak(err),
    );
    await assert.rejects(
      () =>
        fetchDeploymentRuntimeEnv({
          deploymentId: dpl,
          projectId: "not_a_prj_id",
          orgId: DEFAULT_VERCEL_ORG_ID,
          env: { VERCEL_TOKEN: TOKEN },
        }),
      (err) => /shell_proof_override_unreadable:.*invalid_project_id/.test(err.message) && assertNoLeak(err),
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...preflightArgs,
          env: {},
        }),
      /shell_proof_override_unreadable:.*missing_token/,
    );
    await assert.rejects(
      () =>
        verifyDeployedShellProof({
          ...preflightArgs,
          expectedOrgId: "team_bad&extra=1",
        }),
      /shell_proof_override_unreadable:.*invalid_org_id/,
    );
    await assert.rejects(
      () =>
        fetchDeploymentRuntimeEnv({
          deploymentId: "dpl_bad/path",
          projectId: DEFAULT_VERCEL_PROJECT_ID,
          orgId: DEFAULT_VERCEL_ORG_ID,
          env: { VERCEL_TOKEN: TOKEN },
        }),
      (err) => /shell_proof_override_unreadable:.*invalid_deployment_id/.test(err.message) && assertNoLeak(err),
    );
    assert.equal(seenRequests.length, 0, "pre-flight failures must never send HTTP requests");

    // 5f. Step 1 non-2xx HTTP statuses (400, 401, 403, 500) fail closed with fixed numeric status & zero leakage
    for (const status of [400, 401, 403, 500]) {
      handler = step1Only((_req, res) => {
        res.writeHead(status, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: { code: PRIVATE_KEY, message: `${PRIVATE_VAL} ${TOKEN}` } }));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) =>
          new RegExp(`shell_proof_override_unreadable:.*deployment_http_${status}`).test(err.message)
          && assertNoLeak(err),
      );
    }

    // 5g. Step 1 HTTP 302 redirect rejected by `redirect: "error"` and NEVER contacts redirect target
    redirectTargetHits = 0;
    handler = step1Only((_req, res) => {
      res.writeHead(302, { location: `http://127.0.0.1:${redirectTargetPort}/v13/deployments/${dpl}` });
      res.end(JSON.stringify({ message: `${PRIVATE_VAL} ${TOKEN}` }));
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) =>
        /shell_proof_override_unreadable:.*deployment_request_or_json_failed/.test(err.message)
        && assertNoLeak(err),
    );
    assert.equal(redirectTargetHits, 0, "Step 1 redirect target must never be contacted");

    // 5h. Step 1 oversized response body (declared Content-Length AND chunked > 1 MiB)
    handler = step1Only((_req, res) => {
      const payload = JSON.stringify(readyDeploymentBody({ extra: "x".repeat(VERCEL_ENV_PULL_MAX_BYTES + 64) }));
      res.writeHead(200, {
        "content-type": "application/json",
        "content-length": String(Buffer.byteLength(payload)),
      });
      res.end(payload);
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) =>
        /shell_proof_override_unreadable:.*deployment_response_too_large/.test(err.message)
        && assertNoLeak(err),
    );

    handler = step1Only((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.write('{"readyState":"READY","target":"production","env":["');
      const chunk = "a".repeat(64 * 1024);
      for (let i = 0; i < 18; i += 1) {
        if (!res.writable || res.destroyed) break;
        res.write(chunk);
      }
      res.end('"]}');
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) =>
        /shell_proof_override_unreadable:.*deployment_response_too_large/.test(err.message)
        && assertNoLeak(err),
    );

    // 5i. Step 1 malformed JSON
    handler = step1Only((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(`{"readyState": ${PRIVATE_VAL} ${TOKEN}`);
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) =>
        /shell_proof_override_unreadable:.*deployment_request_or_json_failed/.test(err.message)
        && assertNoLeak(err),
    );

    // 6. Step 2 negative cases (Step 1 reports `ATUM_APP_REGISTRATIONS_JSON` present)
    const step2WithPresentStep1 = (step2Fn) =>
      routeTwoStep(
        (_req, res) => {
          res.writeHead(200, { "content-type": "application/json" });
          res.end(JSON.stringify(readyDeploymentBody({ env: ["ATUM_APP_REGISTRATIONS_JSON"] })));
        },
        step2Fn,
      );

    // Matching today's project value alone cannot attest to an override missing from the record.
    handler = step2WithPresentStep1((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ env: { ATUM_APP_REGISTRATIONS_JSON: overrideJson } }));
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) => /deployment_override_presence_mismatch/.test(err.message) && assertNoLeak(err),
    );

    // 6a. Shell validates the entire list, even when the first entry matches the target.
    for (const entries of [[reg, reg], [reg, { [PRIVATE_KEY]: PRIVATE_VAL }]]) {
      const raw = JSON.stringify(entries);
      assert.equal(attestRegistrationsOverrideValue(raw).unreadable, true);
      handler = step2WithPresentStep1((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ env: { ATUM_APP_REGISTRATIONS_JSON: raw } }));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) => /shell_proof_override_unreadable/.test(err.message) && assertNoLeak(err),
      );
    }

    // 6b. Mismatched digest
    const changed = makeSyntheticRegistration({ specialist: { ...reg.specialist, name: "Changed" } });
    handler = step2WithPresentStep1((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ env: { ATUM_APP_REGISTRATIONS_JSON: JSON.stringify([changed]) } }));
    });
    await assert.rejects(() => verifyDeployedShellProof(baseProofArgs), /shell_proof_override_mismatch/);

    // 6c. Empty string `""` -> fails closed as invalid JSON (never absent!)
    handler = step2WithPresentStep1((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ buildEnv: {}, env: { ATUM_APP_REGISTRATIONS_JSON: "" } }));
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) => /shell_proof_override_invalid_json/.test(err.message) && assertNoLeak(err),
    );

    // 6d. Non-string `null` or number -> fails closed as unreadable (never absent!)
    for (const badOverrideVal of [null, 123, { bad: PRIVATE_VAL }]) {
      handler = step2WithPresentStep1((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ env: { ATUM_APP_REGISTRATIONS_JSON: badOverrideVal } }));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) => /shell_proof_override_unreadable/.test(err.message) && assertNoLeak(err),
      );
    }

    // 6e. Step 2 non-2xx HTTP statuses (400, 401, 403, 500) fail closed with fixed numeric status & zero leakage
    for (const status of [400, 401, 403, 500]) {
      handler = step2WithPresentStep1((_req, res) => {
        res.writeHead(status, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: { code: PRIVATE_KEY, message: `${PRIVATE_VAL} ${TOKEN}` } }));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) =>
          new RegExp(`shell_proof_override_unreadable:.*env_pull_http_${status}`).test(err.message)
          && assertNoLeak(err),
      );
    }

    // 6f. Step 2 HTTP 302 redirect rejected by `redirect: "error"` and NEVER contacts redirect target
    redirectTargetHits = 0;
    handler = step2WithPresentStep1((_req, res) => {
      res.writeHead(302, {
        location: `http://127.0.0.1:${redirectTargetPort}/v3/env/pull/${DEFAULT_VERCEL_PROJECT_ID}/production`,
      });
      res.end(JSON.stringify({ message: `${PRIVATE_VAL} ${TOKEN}` }));
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) =>
        /shell_proof_override_unreadable:.*env_pull_request_or_json_failed/.test(err.message)
        && assertNoLeak(err),
    );
    assert.equal(redirectTargetHits, 0, "Step 2 redirect target must never be contacted");

    // 6g. Step 2 oversized response body (declared Content-Length AND chunked > 1 MiB)
    handler = step2WithPresentStep1((_req, res) => {
      const payload = JSON.stringify({ env: { BIG: "x".repeat(VERCEL_ENV_PULL_MAX_BYTES + 64) } });
      res.writeHead(200, {
        "content-type": "application/json",
        "content-length": String(Buffer.byteLength(payload)),
      });
      res.end(payload);
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) =>
        /shell_proof_override_unreadable:.*env_pull_response_too_large/.test(err.message)
        && assertNoLeak(err),
    );

    handler = step2WithPresentStep1((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.write('{"env":{"BIG":"');
      const chunk = "a".repeat(64 * 1024);
      for (let i = 0; i < 18; i += 1) {
        if (!res.writable || res.destroyed) break;
        res.write(chunk);
      }
      res.end('"}}');
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) =>
        /shell_proof_override_unreadable:.*env_pull_response_too_large/.test(err.message)
        && assertNoLeak(err),
    );

    // 6h. Step 2 malformed JSON
    handler = step2WithPresentStep1((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(`{"env": ${PRIVATE_VAL} ${TOKEN}`);
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) =>
        /shell_proof_override_unreadable:.*env_pull_request_or_json_failed/.test(err.message)
        && assertNoLeak(err),
    );

    // 6i. Step 2 missing / non-object / array `env`, `buildEnv`-only, or `body.error`
    for (const badBody of [
      { buildEnv: { ATUM_APP_REGISTRATIONS_JSON: "[]" } },
      { [PRIVATE_KEY]: PRIVATE_VAL },
      { env: null },
      { env: [] },
      { env: { ATUM_APP_REGISTRATIONS_JSON: overrideJson }, error: { message: `${PRIVATE_VAL} ${TOKEN}` } },
    ]) {
      handler = step2WithPresentStep1((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(badBody));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) => /shell_proof_override_unreadable:.*runtime_env_missing/.test(err.message) && assertNoLeak(err),
      );
    }

    // 6j. Step 2 non-string unrelated runtime env values fail closed without leaking keys/values
    for (const badEnv of [
      { ATUM_APP_REGISTRATIONS_JSON: overrideJson, [PRIVATE_KEY]: 123 },
      { ATUM_APP_REGISTRATIONS_JSON: overrideJson, [PRIVATE_KEY]: { nested: PRIVATE_VAL } },
    ]) {
      handler = step2WithPresentStep1((_req, res) => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ env: badEnv }));
      });
      await assert.rejects(
        () => verifyDeployedShellProof(baseProofArgs),
        (err) => /shell_proof_override_unreadable:.*invalid_runtime_env/.test(err.message) && assertNoLeak(err),
      );
    }

    // 7. Hard timeout aborts hung requests on BOTH Step 1 (`deployment_timeout`) and Step 2 (`env_pull_timeout`)
    const realTimeout = AbortSignal.timeout;
    t.mock.method(AbortSignal, "timeout", (ms) => {
      assert.equal(ms, 30_000);
      return realTimeout(120);
    });

    handler = step1Only((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.write('{"readyState":');
      // Intentionally never finish response so AbortSignal.timeout fires on Step 1.
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) => /shell_proof_override_unreadable:.*deployment_timeout/.test(err.message) && assertNoLeak(err),
    );

    handler = step2WithPresentStep1((_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.write('{"env":');
      // Intentionally never finish response so AbortSignal.timeout fires on Step 2.
    });
    await assert.rejects(
      () => verifyDeployedShellProof(baseProofArgs),
      (err) => /shell_proof_override_unreadable:.*env_pull_timeout/.test(err.message) && assertNoLeak(err),
    );
  } finally {
    for (const res of openResHandles) {
      res.destroy();
    }
    await new Promise((resolveClose) => mockApiServer.close(resolveClose));
    await new Promise((resolveClose) => redirectTargetServer.close(resolveClose));
    rmSync(dir, { recursive: true, force: true });
  }
});
