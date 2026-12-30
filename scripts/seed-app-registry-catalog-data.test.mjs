import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  CANONICAL_CATALOG_PLACEHOLDERS,
  applySeedPlan,
  buildSeedPlan,
  formatDryRunPlan,
  parseArgs,
  validateAgentSourcesPayload,
  validateOperatorLabel,
  validatePlaceholderPayload,
} from "./seed-app-registry-catalog-data.mjs";

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const execFileAsync = promisify(execFile);

test("canonical placeholder seed list has the 5 expected slugs and valid payloads", () => {
  assert.deepEqual(
    CANONICAL_CATALOG_PLACEHOLDERS.map(row => row.slug),
    ["vneid", "vssid", "etax-mobile", "that-space", "skinexa"],
  );
  for (const row of CANONICAL_CATALOG_PLACEHOLDERS) {
    validatePlaceholderPayload(row);
  }
});

test("buildSeedPlan loads the 5 placeholders and Moon's private agentSources with active version", () => {
  const plan = buildSeedPlan({ repoRoot: REPO_ROOT });
  assert.deepEqual(plan.placeholders.map(row => row.slug), [
    "vneid", "vssid", "etax-mobile", "that-space", "skinexa",
  ]);
  assert.equal(plan.agentSources.length, 1);
  assert.equal(plan.agentSources[0].slug, "moon");
  assert.equal(plan.agentSources[0].app_id, "00000000-0000-4000-8000-000000000002");
  assert.equal(plan.agentSources[0].app_version_id, "3e3e1a5d-49e3-4dda-9a6b-2bcfd1575818");
  assert.equal(plan.agentSources[0].sources[0].id, "chat");

  const override = "11111111-2222-4333-8444-555555555555";
  const custom = buildSeedPlan({ repoRoot: REPO_ROOT, moonVersionId: override });
  assert.equal(custom.agentSources[0].app_version_id, override);
});

test("parseArgs defaults to dry-run and enforces --operator and DB URL on --apply", () => {
  const def = parseArgs([], {});
  assert.equal(def.apply, false);
  assert.equal(def.help, false);

  assert.throws(() => parseArgs(["--apply", "--dry-run", "--operator", "ops"], {}), /cannot pass both/);
  assert.throws(() => parseArgs(["--apply"], { DATABASE_URL: "postgresql://localhost/db" }), /--operator/);
  assert.throws(() => parseArgs(["--apply", "--operator", "ab"], { DATABASE_URL: "postgresql://localhost/db" }), /3\.\.200/);
  assert.throws(() => parseArgs(["--apply", "--operator", "ops-user"], {}), /DATABASE_URL/);

  const applyOpts = parseArgs(["--apply", "--operator", "ops-user"], {
    DATABASE_URL: "postgresql://127.0.0.1:55322/postgres",
    READBACK_DATABASE_URL: "postgresql://127.0.0.1:55322/readback",
  });
  assert.equal(applyOpts.apply, true);
  assert.equal(applyOpts.operatorLabel, "ops-user");
  assert.equal(applyOpts.dbUrl, "postgresql://127.0.0.1:55322/postgres");
  assert.equal(applyOpts.readbackDbUrl, "postgresql://127.0.0.1:55322/readback");
});

test("validators reject malformed operator labels, placeholders, and agentSources", () => {
  assert.throws(() => validateOperatorLabel("  "), /3\.\.200/);
  assert.throws(() => validatePlaceholderPayload({
    app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001",
    slug: "vneid",
    placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001",
    name: { vi: "V", en: "V" },
    avatar_src: null,
  }), /must differ/);
  assert.throws(() => validatePlaceholderPayload({
    app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001",
    slug: "vneid",
    placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1101",
    name: { vi: "V", en: "V" },
    avatar_src: "https://evil.example/icon.png",
  }), /avatar_src/);
  assert.throws(() => validateAgentSourcesPayload({
    app_id: "00000000-0000-4000-8000-000000000002",
    app_version_id: "3e3e1a5d-49e3-4dda-9a6b-2bcfd1575818",
    sources: [],
  }), /non-empty array/);
});

test("CLI defaults to --dry-run and prints canonical payloads without DB credentials", async () => {
  const { stdout } = await execFileAsync(process.execPath, [
    "scripts/seed-app-registry-catalog-data.mjs",
    "--operator", "dry-run-operator",
  ], { cwd: REPO_ROOT, env: { PATH: process.env.PATH } });
  const parsed = JSON.parse(stdout);
  assert.equal(parsed.mode, "dry_run");
  assert.equal(parsed.mutated, false);
  assert.equal(parsed.operator_label, "dry-run-operator");
  assert.equal(parsed.placeholders.length, 5);
  assert.equal(parsed.agent_sources.length, 1);
  assert.deepEqual(parsed.readback_checks, [
    "atum.app_catalog_placeholders_read()",
    "atum.app_agent_sources_read()",
  ]);

  const plan = buildSeedPlan({ repoRoot: REPO_ROOT });
  assert.deepEqual(parsed, formatDryRunPlan({ operatorLabel: "dry-run-operator", plan }));
});

test("applySeedPlan skips active-pinned placeholder after readback verification and refuses unexpected PT409", async () => {
  const plan = buildSeedPlan({ repoRoot: REPO_ROOT });
  const storedPlaceholders = new Map();
  const storedSources = new Map();
  let committed = false;
  let rolledBack = false;

  const makeWriter = ({ activeSlugs = new Set(), failWith = null } = {}) => ({
    begin: async () => { committed = false; rolledBack = false; },
    assumeAuthority: async () => {},
    savepoint: async () => {},
    releaseSavepoint: async () => {},
    rollbackToSavepoint: async () => {},
    readVersion: async id => {
      const moon = plan.agentSources[0];
      if (id !== moon.app_version_id) return null;
      return {
        app: { id: moon.app_id, slug: moon.slug, status: "active", active_version_id: id },
        version: { id, app_id: moon.app_id, status: "approved" },
      };
    },
    putPlaceholder: async (label, payload) => {
      if (failWith && failWith.slug === payload.slug) throw failWith.error;
      if (activeSlugs.has(payload.slug)) {
        const err = new Error("refused:placeholder_identity_issuable");
        err.code = "PT409";
        throw err;
      }
      storedPlaceholders.set(payload.app_id, { ...payload, authenticated_actor: "ops_login", operator_label: label });
      return storedPlaceholders.get(payload.app_id);
    },
    putAgentSources: async (label, appId, appVersionId, sources) => {
      storedSources.set(appId, { app_id: appId, app_version_id: appVersionId, sources, authenticated_actor: "ops_login", operator_label: label });
      return storedSources.get(appId);
    },
    commit: async () => { committed = true; },
    rollback: async () => { rolledBack = true; },
  });

  const skinexaActiveVersion = "89b1ef38-2af6-44d3-be60-6b6847ad1d25";
  const makeReader = ({ activeApps = new Map() } = {}) => ({
    resolveApp: async slug => activeApps.get(slug) ?? null,
    hasApp: async () => false,
    readPlaceholders: async () => [...storedPlaceholders.values()],
    readAgentSources: async () => [...storedSources.values()],
  });

  // 1. Skinexa active & pinned: skipped explicitly with active_version_id; other 4 + Moon commit and verify.
  const result = await applySeedPlan({
    operatorLabel: "ops-2026-12-15",
    plan,
    writer: makeWriter({ activeSlugs: new Set(["skinexa"]) }),
    reader: makeReader({
      activeApps: new Map([["skinexa", {
        app: { id: "337ead93-5add-4977-b4c9-88a6cdc531bc", slug: "skinexa", status: "active", active_version_id: skinexaActiveVersion },
      }]]),
    }),
  });
  assert.equal(committed, true);
  assert.equal(rolledBack, false);
  assert.equal(result.readback.verified, true);
  assert.equal(result.readback.placeholder_count, 4);
  assert.equal(result.readback.agent_source_count, 1);
  assert.deepEqual(
    result.placeholders.find(row => row.slug === "skinexa"),
    {
      slug: "skinexa",
      app_id: "337ead93-5add-4977-b4c9-88a6cdc531bc",
      placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1105",
      status: "skipped_active_pinned",
      active_version_id: skinexaActiveVersion,
    },
  );

  // 2. --strict-placeholders refuses even an active-pinned placeholder and rolls back.
  storedPlaceholders.clear();
  storedSources.clear();
  await assert.rejects(
    () => applySeedPlan({
      operatorLabel: "ops-2026-12-15",
      plan,
      strictPlaceholders: true,
      writer: makeWriter({ activeSlugs: new Set(["skinexa"]) }),
      reader: makeReader({
        activeApps: new Map([["skinexa", {
          app: { id: "337ead93-5add-4977-b4c9-88a6cdc531bc", status: "active", active_version_id: skinexaActiveVersion },
        }]]),
      }),
    }),
    /refused:placeholder_identity_issuable/,
  );
  assert.equal(rolledBack, true);

  // 3. Unexpected PT409 (app is NOT active & pinned, e.g., version-ID collision) fails and rolls back.
  storedPlaceholders.clear();
  storedSources.clear();
  await assert.rejects(
    () => applySeedPlan({
      operatorLabel: "ops-2026-12-15",
      plan,
      writer: makeWriter({ activeSlugs: new Set(["vneid"]) }),
      reader: makeReader({ activeApps: new Map() }),
    }),
    /unexpected refused:placeholder_identity_issuable/,
  );
  assert.equal(rolledBack, true);

  // A simultaneous version collision must not be reported as an ordinary skip.
  const skinexa = plan.placeholders.at(-1);
  const writer = makeWriter({ activeSlugs: new Set(["skinexa"]) });
  writer.readVersion = async id => id === skinexa.placeholder_version_id ? { version: { id } } : null;
  await assert.rejects(() => applySeedPlan({
    operatorLabel: "ops-2026-12-15", plan, writer,
    reader: makeReader({ activeApps: new Map([["skinexa", {
      app: { id: skinexa.app_id, slug: "skinexa", status: "active", active_version_id: skinexaActiveVersion },
    }]]) }),
  }), /refused:placeholder_conflict/);
  assert.equal(rolledBack, true);
  assert.equal(committed, false);

  // 4. Non-issuable conflict error is never swallowed.
  const conflict = Object.assign(new Error("refused:placeholder_conflict"), { code: "PT409" });
  await assert.rejects(
    () => applySeedPlan({
      operatorLabel: "ops-2026-12-15",
      plan,
      writer: makeWriter({ failWith: { slug: "vssid", error: conflict } }),
      reader: makeReader(),
    }),
    /refused:placeholder_conflict/,
  );
  assert.equal(rolledBack, true);
});
