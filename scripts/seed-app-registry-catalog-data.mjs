#!/usr/bin/env node
/**
 * Operator script to seed `atum_private.app_catalog_placeholders` (the 5
 * presentation-only roster placeholders) and `atum_private.app_agent_sources`
 * (Moon's private agent-source templates) through the 0651 authority functions
 * (Plug-and-Play Wave B · Slice B6).
 *
 * Defaults to `--dry-run`: validates payloads locally and prints the exact
 * canonical payloads and SQL plan without connecting to or mutating any DB.
 *
 * `--apply` requires `--operator <label>` and a database URL (`--db-url` or
 * `DATABASE_URL`) whose login may assume `atum_app_registry_authority`, executes
 * the writes inside a transaction under `SET LOCAL ROLE atum_app_registry_authority`,
 * and verifies readback via `atum.app_catalog_placeholders_read()` and
 * `atum.app_agent_sources_read()` as `service_role` (using `--readback-db-url` /
 * `READBACK_DATABASE_URL`, the same connection if permitted, or Supabase
 * `NEXT_PUBLIC_SUPABASE_URL` + `SUPABASE_SERVICE_ROLE_KEY`).
 *
 * When a placeholder app (such as Skinexa in production) is already active and
 * pinned in `atum.apps`, 0651 raises `refused:placeholder_identity_issuable`
 * (SQLSTATE `PT409`). By default, that refusal is skipped ONLY after readback
 * confirms via `atum.app_registry_resolve(slug)` that the exact `app_id` is
 * active and pinned in `atum.apps`; any unexpected refusal fails and rolls back.
 * Pass `--strict-placeholders` to refuse even active-pinned placeholders.
 */
import { createRequire } from "node:module";
import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import pg from "pg";

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const PLACEHOLDER_SLUG_RE = /^[a-z0-9][a-z0-9-]{1,62}$/u;
const PLACEHOLDER_AVATAR_RE = /^\/(specialists\/[A-Za-z0-9._-]{1,120}|api\/matrix\/v1\/look-assets\/[a-f0-9]{64})$/u;
const OPERATOR_LABEL_MIN = 3;
const OPERATOR_LABEL_MAX = 200;

/**
 * The five canonical presentation-only roster placeholders.
 * Parity with `ROSTER_PLACEHOLDER_APPS` in `apps/shell/src/lib/roster-placeholders.ts`
 * is asserted by unit tests.
 */
export const CANONICAL_CATALOG_PLACEHOLDERS = Object.freeze([
  Object.freeze({
    app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1001",
    slug: "vneid",
    placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1101",
    name: Object.freeze({ vi: "VNeID", en: "VNeID" }),
    avatar_src: "/specialists/vneid.png",
  }),
  Object.freeze({
    app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1002",
    slug: "vssid",
    placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1102",
    name: Object.freeze({ vi: "VssID", en: "VssID" }),
    avatar_src: "/specialists/vssid.png",
  }),
  Object.freeze({
    app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1003",
    slug: "etax-mobile",
    placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1103",
    name: Object.freeze({ vi: "eTax Mobile", en: "eTax Mobile" }),
    avatar_src: "/specialists/etax-mobile.png",
  }),
  Object.freeze({
    app_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1004",
    slug: "that-space",
    placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1104",
    name: Object.freeze({ vi: "Thật Space", en: "Thật Space" }),
    avatar_src: "/specialists/that-space.png",
  }),
  Object.freeze({
    app_id: "337ead93-5add-4977-b4c9-88a6cdc531bc",
    slug: "skinexa",
    placeholder_version_id: "6f1e2a10-9c3d-4a51-8b7e-0d5c2f9a1105",
    name: Object.freeze({ vi: "Skinexa", en: "Skinexa" }),
    avatar_src: "/specialists/skinexa-logo-full-canvas.png",
  }),
]);

export const USAGE = [
  "usage: node scripts/seed-app-registry-catalog-data.mjs [--dry-run | --apply] --operator <label>",
  "         [--db-url <postgres-url>] [--readback-db-url <postgres-url>]",
  "         [--moon-version-id <uuid>] [--strict-placeholders]",
  "",
  "Defaults to --dry-run (prints canonical payloads and SQL plan; mutates nothing).",
  "Environment variables: DATABASE_URL, READBACK_DATABASE_URL,",
  "  NEXT_PUBLIC_SUPABASE_URL + SUPABASE_SERVICE_ROLE_KEY (optional readback fallback).",
].join("\n");

/**
 * Validate an operator label against 0651's `atum_private.app_registry_label` rule.
 */
export function validateOperatorLabel(label) {
  if (typeof label !== "string") throw new Error("--operator <label> is required");
  const trimmed = label.trim();
  if (trimmed.length < OPERATOR_LABEL_MIN || trimmed.length > OPERATOR_LABEL_MAX) {
    throw new Error(`--operator label must be ${OPERATOR_LABEL_MIN}..${OPERATOR_LABEL_MAX} non-blank characters`);
  }
  return label;
}

/**
 * Validate a placeholder payload against 0651's `atum.app_catalog_placeholders_put` contract.
 */
export function validatePlaceholderPayload(placeholder) {
  if (!placeholder || typeof placeholder !== "object" || Array.isArray(placeholder)) {
    throw new Error("placeholder payload must be an object");
  }
  const keys = Object.keys(placeholder).sort();
  if (keys.join(",") !== "app_id,avatar_src,name,placeholder_version_id,slug") {
    throw new Error(`placeholder payload has unexpected keys: ${keys.join(",")}`);
  }
  if (typeof placeholder.app_id !== "string" || !UUID_RE.test(placeholder.app_id)) {
    throw new Error(`invalid placeholder app_id: ${String(placeholder.app_id)}`);
  }
  if (typeof placeholder.placeholder_version_id !== "string" || !UUID_RE.test(placeholder.placeholder_version_id)) {
    throw new Error(`invalid placeholder_version_id: ${String(placeholder.placeholder_version_id)}`);
  }
  if (placeholder.app_id === placeholder.placeholder_version_id) {
    throw new Error(`placeholder app_id must differ from placeholder_version_id (${placeholder.slug})`);
  }
  if (typeof placeholder.slug !== "string" || !PLACEHOLDER_SLUG_RE.test(placeholder.slug)) {
    throw new Error(`invalid placeholder slug: ${String(placeholder.slug)}`);
  }
  if (!placeholder.name || typeof placeholder.name !== "object" || Array.isArray(placeholder.name)) {
    throw new Error(`invalid placeholder name for ${placeholder.slug}`);
  }
  const nameKeys = Object.keys(placeholder.name).sort();
  if (nameKeys.join(",") !== "en,vi") {
    throw new Error(`placeholder name for ${placeholder.slug} must have exact keys {vi, en}`);
  }
  for (const locale of ["vi", "en"]) {
    const value = placeholder.name[locale];
    if (typeof value !== "string" || value.trim().length === 0 || value.length > 1000) {
      throw new Error(`invalid placeholder name.${locale} for ${placeholder.slug}`);
    }
  }
  if (placeholder.avatar_src !== null) {
    if (typeof placeholder.avatar_src !== "string"
      || !PLACEHOLDER_AVATAR_RE.test(placeholder.avatar_src)
      || placeholder.avatar_src.includes("..")) {
      throw new Error(`invalid placeholder avatar_src for ${placeholder.slug}: ${String(placeholder.avatar_src)}`);
    }
  }
}

/**
 * Validate private agent-source templates against 0651's `atum.app_agent_sources_put` contract.
 */
export function validateAgentSourcesPayload(entry) {
  if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
    throw new Error("agent sources entry must be an object");
  }
  if (typeof entry.app_id !== "string" || !UUID_RE.test(entry.app_id)) {
    throw new Error(`invalid agent_sources app_id: ${String(entry.app_id)}`);
  }
  if (typeof entry.app_version_id !== "string" || !UUID_RE.test(entry.app_version_id)) {
    throw new Error(`invalid agent_sources app_version_id: ${String(entry.app_version_id)}`);
  }
  if (!Array.isArray(entry.sources) || entry.sources.length === 0 || entry.sources.length > 16) {
    throw new Error("agent_sources.sources must be a non-empty array of 1..16 templates");
  }
  if (Buffer.byteLength(JSON.stringify(entry.sources), "utf8") > 65536) {
    throw new Error("agent_sources.sources exceeds 65536 bytes");
  }
  const requiredKeys = [
    "authority", "id", "kind", "optOutGate", "policyTags",
    "provenanceTags", "readCapabilities", "revision", "scan",
  ].join(",");
  const seenIds = new Set();
  for (const template of entry.sources) {
    if (!template || typeof template !== "object" || Array.isArray(template)) {
      throw new Error("agent_sources template must be an object");
    }
    if (Object.keys(template).sort().join(",") !== requiredKeys) {
      throw new Error(`agent_sources template has unexpected keys: ${Object.keys(template).sort().join(",")}`);
    }
    if (typeof template.id !== "string" || template.id.length === 0 || template.id.length > 64 || seenIds.has(template.id)) {
      throw new Error(`invalid or duplicate agent_sources template id: ${String(template.id)}`);
    }
    seenIds.add(template.id);
    if (template.authority !== "matrix_owner_room" || template.optOutGate !== "team_spaces") {
      throw new Error(`unsupported agent_sources authority/optOutGate on template ${template.id}`);
    }
    if (!template.scan || typeof template.scan !== "object" || Array.isArray(template.scan)) {
      throw new Error(`invalid agent_sources scan on template ${template.id}`);
    }
  }
}

/**
 * Load canonical seed payloads from the repository sources.
 */
export function buildSeedPlan({
  repoRoot = REPO_ROOT,
  moonVersionId = undefined,
  placeholders = CANONICAL_CATALOG_PLACEHOLDERS,
} = {}) {
  const registrationsPath = join(repoRoot, "apps/shell/src/lib/app-registrations.json");
  const approvalsPath = join(repoRoot, "apps/shell/src/lib/app-registration-approvals.json");
  const registrations = JSON.parse(readFileSync(registrationsPath, "utf8"));
  const approvals = JSON.parse(readFileSync(approvalsPath, "utf8"));

  const moonRegistration = registrations.find(entry => entry?.specialist?.id === "moon");
  if (!moonRegistration || !Array.isArray(moonRegistration.agentSources) || moonRegistration.agentSources.length === 0) {
    throw new Error("Moon registration with private agentSources not found in app-registrations.json");
  }

  const moonApproval = approvals?.apps?.find(app => app?.slug === "moon");
  if (moonApproval?.appId !== moonRegistration.appId) throw new Error("Moon approval identity mismatch");
  const activeVersion = moonApproval.versions?.find(version => version?.state === "active");
  const resolvedMoonVersionId = moonVersionId ?? activeVersion?.appVersionId;
  if (!resolvedMoonVersionId || !UUID_RE.test(resolvedMoonVersionId)) {
    throw new Error(`Moon active app_version_id is missing or invalid: ${String(resolvedMoonVersionId)}`);
  }

  const seenAppIds = new Set();
  const seenSlugs = new Set();
  const seenVersionIds = new Set();
  const normalizedPlaceholders = placeholders.map(row => {
    const payload = {
      app_id: row.app_id,
      slug: row.slug,
      placeholder_version_id: row.placeholder_version_id,
      name: { vi: row.name.vi, en: row.name.en },
      avatar_src: row.avatar_src,
    };
    validatePlaceholderPayload(payload);
    if (seenAppIds.has(payload.app_id) || seenSlugs.has(payload.slug) || seenVersionIds.has(payload.placeholder_version_id)) {
      throw new Error(`duplicate placeholder identity for ${payload.slug}`);
    }
    seenAppIds.add(payload.app_id);
    seenSlugs.add(payload.slug);
    seenVersionIds.add(payload.placeholder_version_id);
    return payload;
  });
  for (const payload of normalizedPlaceholders) {
    if (seenAppIds.has(payload.placeholder_version_id) || seenVersionIds.has(payload.app_id)) {
      throw new Error(`cross-colliding placeholder identity for ${payload.slug}`);
    }
  }

  const agentSources = [
    {
      slug: "moon",
      app_id: moonRegistration.appId,
      app_version_id: resolvedMoonVersionId,
      sources: structuredClone(moonRegistration.agentSources),
    },
  ];
  for (const entry of agentSources) {
    validateAgentSourcesPayload(entry);
  }

  return {
    placeholders: normalizedPlaceholders,
    agentSources,
  };
}

function stableJson(value) {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map(stableJson).join(",")}]`;
  const keys = Object.keys(value).sort();
  return `{${keys.map(key => `${JSON.stringify(key)}:${stableJson(value[key])}`).join(",")}}`;
}

/**
 * Parse CLI arguments into a structured options object.
 */
export function parseArgs(argv, env = process.env) {
  let apply = false;
  let dryRun = false;
  let strictPlaceholders = false;
  let operatorLabel;
  let dbUrl;
  let readbackDbUrl;
  let moonVersionId;

  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === "--apply") {
      apply = true;
    } else if (arg === "--dry-run") {
      dryRun = true;
    } else if (arg === "--strict-placeholders") {
      strictPlaceholders = true;
    } else if (arg === "--operator") {
      operatorLabel = argv[++index];
      if (operatorLabel === undefined) throw new Error("--operator requires a value");
    } else if (arg === "--db-url") {
      dbUrl = argv[++index];
      if (dbUrl === undefined) throw new Error("--db-url requires a value");
    } else if (arg === "--readback-db-url") {
      readbackDbUrl = argv[++index];
      if (readbackDbUrl === undefined) throw new Error("--readback-db-url requires a value");
    } else if (arg === "--moon-version-id") {
      moonVersionId = argv[++index];
      if (moonVersionId === undefined) throw new Error("--moon-version-id requires a value");
    } else if (arg === "--help" || arg === "-h") {
      return { help: true };
    } else {
      throw new Error(`unknown argument: ${arg}`);
    }
  }

  if (apply && dryRun) {
    throw new Error("cannot pass both --apply and --dry-run");
  }

  const effectiveDbUrl = dbUrl ?? env.DATABASE_URL ?? null;
  const effectiveReadbackDbUrl = readbackDbUrl ?? env.READBACK_DATABASE_URL ?? null;

  if (apply) {
    validateOperatorLabel(operatorLabel);
    if (!effectiveDbUrl) {
      throw new Error("--apply requires --db-url or DATABASE_URL");
    }
  } else if (operatorLabel !== undefined) {
    validateOperatorLabel(operatorLabel);
  }

  return {
    help: false,
    apply,
    strictPlaceholders,
    operatorLabel: operatorLabel ?? "<operator-label-required-for-apply>",
    dbUrl: effectiveDbUrl,
    readbackDbUrl: effectiveReadbackDbUrl,
    moonVersionId,
    supabaseUrl: env.NEXT_PUBLIC_SUPABASE_URL ?? null,
    supabaseServiceRoleKey: env.SUPABASE_SERVICE_ROLE_KEY ?? null,
  };
}

/**
 * Build a readback adapter over either a `pg.Client` (assuming `service_role`)
 * or a Supabase `service_role` client.
 */
async function createReadbackReader({ dbUrl, readbackDbUrl, supabaseUrl, supabaseServiceRoleKey }) {
  const pgUrl = readbackDbUrl ?? dbUrl;
  if (pgUrl) {
    const client = new pg.Client({ connectionString: pgUrl });
    await client.connect();
    try {
      await client.query("begin read only");
      await client.query("set local role service_role");
      await client.query("select 1");
      await client.query("rollback");
      return {
        kind: readbackDbUrl ? "pg_readback_db_url" : "pg_db_url",
        async readPlaceholders() {
          await client.query("begin read only");
          try {
            await client.query("set local role service_role");
            const { rows } = await client.query("select atum.app_catalog_placeholders_read() as result");
            return rows[0]?.result;
          } finally {
            await client.query("rollback");
          }
        },
        async readAgentSources() {
          await client.query("begin read only");
          try {
            await client.query("set local role service_role");
            const { rows } = await client.query("select atum.app_agent_sources_read() as result");
            return rows[0]?.result;
          } finally {
            await client.query("rollback");
          }
        },
        async hasApp(id) {
          await client.query("begin read only");
          try {
            await client.query("set local role service_role");
            const { rows } = await client.query("select exists(select from atum.apps where id = $1::uuid) as present", [id]);
            return rows[0].present;
          } finally {
            await client.query("rollback");
          }
        },
        async resolveApp(slug) {
          await client.query("begin read only");
          try {
            await client.query("set local role service_role");
            const { rows } = await client.query("select atum.app_registry_resolve($1) as result", [slug]);
            return rows[0]?.result ?? null;
          } finally {
            await client.query("rollback");
          }
        },
        async close() {
          await client.end().catch(() => {});
        },
      };
    } catch (error) {
      await client.end().catch(() => {});
      if (readbackDbUrl || !supabaseUrl || !supabaseServiceRoleKey) {
        throw new Error(
          `service_role readback failed (${error instanceof Error ? error.message : String(error)}); ` +
          "provide --readback-db-url / READBACK_DATABASE_URL or NEXT_PUBLIC_SUPABASE_URL + SUPABASE_SERVICE_ROLE_KEY",
        );
      }
    }
  }

  if (supabaseUrl && supabaseServiceRoleKey) {
    const requireFromShell = createRequire(new URL("../apps/shell/package.json", import.meta.url));
    const { createClient } = requireFromShell("@supabase/supabase-js");
    const supabase = createClient(supabaseUrl, supabaseServiceRoleKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });
    return {
      kind: "supabase_service_role",
      async readPlaceholders() {
        const { data, error } = await supabase.schema("atum").rpc("app_catalog_placeholders_read");
        if (error) throw new Error(`app_catalog_placeholders_read failed: ${error.message}`);
        return data;
      },
      async readAgentSources() {
        const { data, error } = await supabase.schema("atum").rpc("app_agent_sources_read");
        if (error) throw new Error(`app_agent_sources_read failed: ${error.message}`);
        return data;
      },
      async hasApp(id) {
        const { data, error } = await supabase.schema("atum").from("apps").select("id").eq("id", id).maybeSingle();
        if (error) throw new Error("app identity read failed");
        return data !== null;
      },
      async resolveApp(slug) {
        const { data, error } = await supabase.schema("atum").rpc("app_registry_resolve", { p_slug: slug });
        if (error) throw new Error(`app_registry_resolve(${slug}) failed: ${error.message}`);
        return data ?? null;
      },
      async close() {},
    };
  }

  throw new Error(
    "service_role readback requires --readback-db-url / READBACK_DATABASE_URL, a DB login permitted to assume service_role, or NEXT_PUBLIC_SUPABASE_URL + SUPABASE_SERVICE_ROLE_KEY",
  );
}

/**
 * Execute the seed plan against an injected authority writer and readback reader.
 * Split out for deterministic unit testing and real PostgreSQL execution.
 */
export async function applySeedPlan({
  operatorLabel,
  plan,
  strictPlaceholders = false,
  writer,
  reader,
}) {
  validateOperatorLabel(operatorLabel);

  const placeholderResults = [];
  const agentSourceResults = [];

  await writer.begin();
  try {
    await writer.assumeAuthority();
    for (let index = 0; index < plan.placeholders.length; index += 1) {
      const payload = plan.placeholders[index];
      validatePlaceholderPayload(payload);
      const savepoint = `placeholder_${index}`;
      await writer.savepoint(savepoint);
      try {
        const stored = await writer.putPlaceholder(operatorLabel, payload);
        await writer.releaseSavepoint(savepoint);
        placeholderResults.push({
          slug: payload.slug,
          app_id: payload.app_id,
          placeholder_version_id: payload.placeholder_version_id,
          status: "upserted",
          authenticated_actor: stored?.authenticated_actor ?? null,
          operator_label: stored?.operator_label ?? operatorLabel,
        });
      } catch (error) {
        const isIssuableRefusal = error?.code === "PT409"
          && String(error?.message ?? "") === "refused:placeholder_identity_issuable";
        if (!isIssuableRefusal || strictPlaceholders) {
          throw error;
        }
        await writer.rollbackToSavepoint(savepoint);
        await writer.releaseSavepoint(savepoint);
        // Only skip when service_role readback proves the refusal is specifically
        // because this exact app_id is already active and pinned in `atum.apps`.
        const resolved = await reader.resolveApp(payload.slug);
        const app = resolved && typeof resolved === "object" ? resolved.app : null;
        const activePinned = app && typeof app === "object"
          && app.id === payload.app_id
          && app.slug === payload.slug
          && app.status === "active"
          && typeof app.active_version_id === "string"
          && UUID_RE.test(app.active_version_id);
        if (!activePinned) {
          throw new Error(
            `unexpected refused:placeholder_identity_issuable for ${payload.slug} (${payload.app_id}): app is not active and pinned`,
          );
        }
        // 0651 uses the same refusal for several independent conflicts. A pin
        // alone cannot rule out a second collision with an app, version or placeholder.
        const versionId = payload.placeholder_version_id;
        const existing = await reader.readPlaceholders();
        if (await writer.readVersion(versionId) !== null || await writer.readVersion(payload.app_id) !== null
          || await reader.hasApp(versionId) || !Array.isArray(existing)
          || existing.some(row => row.app_id === versionId || row.placeholder_version_id === payload.app_id
            || (row.app_id !== payload.app_id && (row.slug === payload.slug || row.placeholder_version_id === versionId)))) {
          throw new Error(`refused:placeholder_conflict for ${payload.slug}`);
        }
        placeholderResults.push({
          slug: payload.slug,
          app_id: payload.app_id,
          placeholder_version_id: payload.placeholder_version_id,
          status: "skipped_active_pinned",
          active_version_id: app.active_version_id,
        });
      }
    }

    for (const entry of plan.agentSources) {
      // 0651's put checks the foreign key only. Read the actual pin on the
      // writer's connection, including when the operator overrides the default.
      const pin = await writer.readVersion(entry.app_version_id);
      if (pin?.app?.id !== entry.app_id || pin.app.slug !== entry.slug || pin.app.status !== "active"
        || pin.app.active_version_id !== entry.app_version_id || pin.version?.id !== entry.app_version_id
        || pin.version.app_id !== entry.app_id || pin.version.status !== "approved") {
        throw new Error(`refused:agent_sources_pin_mismatch for ${entry.slug}`);
      }
      const stored = await writer.putAgentSources(operatorLabel, entry.app_id, entry.app_version_id, entry.sources);
      agentSourceResults.push({
        slug: entry.slug,
        app_id: entry.app_id,
        app_version_id: entry.app_version_id,
        status: "upserted",
        source_ids: entry.sources.map(source => source.id),
        authenticated_actor: stored?.authenticated_actor ?? null,
        operator_label: stored?.operator_label ?? operatorLabel,
      });
    }

    await writer.commit();
  } catch (error) {
    await writer.rollback().catch(() => {});
    throw error;
  }

  const readbackPlaceholders = await reader.readPlaceholders();
  if (!Array.isArray(readbackPlaceholders)) {
    throw new Error("readback app_catalog_placeholders_read() did not return an array");
  }
  const placeholderByAppId = new Map(readbackPlaceholders.map(row => [row.app_id, row]));
  for (const result of placeholderResults) {
    if (result.status !== "upserted") continue;
    const expected = plan.placeholders.find(row => row.app_id === result.app_id);
    const actual = placeholderByAppId.get(result.app_id);
    if (!actual
      || actual.slug !== expected.slug
      || actual.placeholder_version_id !== expected.placeholder_version_id
      || stableJson(actual.name) !== stableJson(expected.name)
      || actual.avatar_src !== expected.avatar_src) {
      throw new Error(`readback mismatch for placeholder ${expected.slug} (${expected.app_id})`);
    }
  }

  const readbackAgentSources = await reader.readAgentSources();
  if (!Array.isArray(readbackAgentSources)) {
    throw new Error("readback app_agent_sources_read() did not return an array");
  }
  const agentSourcesByAppId = new Map(readbackAgentSources.map(row => [row.app_id, row]));
  for (const entry of plan.agentSources) {
    const actual = agentSourcesByAppId.get(entry.app_id);
    if (!actual
      || actual.app_version_id !== entry.app_version_id
      || stableJson(actual.sources) !== stableJson(entry.sources)) {
      throw new Error(`readback mismatch for agent_sources ${entry.slug} (${entry.app_id})`);
    }
  }

  return {
    mode: "apply",
    operator_label: operatorLabel,
    placeholders: placeholderResults,
    agent_sources: agentSourceResults,
    readback: {
      verified: true,
      placeholder_count: readbackPlaceholders.length,
      agent_source_count: readbackAgentSources.length,
    },
  };
}

/**
 * Format the dry-run plan (canonical payloads + exact authority SQL plan).
 */
export function formatDryRunPlan({ operatorLabel, plan }) {
  return {
    mode: "dry_run",
    mutated: false,
    operator_label: operatorLabel,
    authority_role: "atum_app_registry_authority",
    placeholders: plan.placeholders.map(payload => ({
      rpc: "atum.app_catalog_placeholders_put(p_operator_label, p_placeholder)",
      payload,
    })),
    agent_sources: plan.agentSources.map(entry => ({
      rpc: "atum.app_agent_sources_put(p_operator_label, p_app, p_app_version, p_sources)",
      slug: entry.slug,
      app_id: entry.app_id,
      app_version_id: entry.app_version_id,
      sources: entry.sources,
    })),
    readback_checks: [
      "atum.app_catalog_placeholders_read()",
      "atum.app_agent_sources_read()",
    ],
  };
}

export async function runCli(argv, env = process.env) {
  const options = parseArgs(argv, env);
  if (options.help) {
    process.stdout.write(`${USAGE}\n`);
    return null;
  }
  const plan = buildSeedPlan({ moonVersionId: options.moonVersionId });
  if (!options.apply) {
    const output = formatDryRunPlan({ operatorLabel: options.operatorLabel, plan });
    process.stdout.write(`${JSON.stringify(output, null, 2)}\n`);
    return output;
  }

  const writeClient = new pg.Client({ connectionString: options.dbUrl });
  await writeClient.connect();
  const reader = await createReadbackReader(options);
  try {
    const writer = {
      begin: () => writeClient.query("begin"),
      assumeAuthority: () => writeClient.query("set local role atum_app_registry_authority"),
      savepoint: name => writeClient.query(`savepoint ${name}`),
      releaseSavepoint: name => writeClient.query(`release savepoint ${name}`),
      rollbackToSavepoint: name => writeClient.query(`rollback to savepoint ${name}`),
      readVersion: async id => {
        const { rows } = await writeClient.query("select atum.app_registry_version_read($1::uuid) as result", [id]);
        return rows[0].result;
      },
      putPlaceholder: async (label, payload) => {
        const { rows } = await writeClient.query(
          "select atum.app_catalog_placeholders_put($1, $2::jsonb) as result",
          [label, JSON.stringify(payload)],
        );
        return rows[0]?.result;
      },
      putAgentSources: async (label, appId, appVersionId, sources) => {
        const { rows } = await writeClient.query(
          "select atum.app_agent_sources_put($1, $2::uuid, $3::uuid, $4::jsonb) as result",
          [label, appId, appVersionId, JSON.stringify(sources)],
        );
        return rows[0]?.result;
      },
      commit: () => writeClient.query("commit"),
      rollback: () => writeClient.query("rollback"),
    };
    const report = await applySeedPlan({
      operatorLabel: options.operatorLabel,
      plan,
      strictPlaceholders: options.strictPlaceholders,
      writer,
      reader,
    });
    process.stdout.write(`${JSON.stringify({ ...report, readback_source: reader.kind }, null, 2)}\n`);
    return report;
  } finally {
    await reader.close().catch(() => {});
    await writeClient.end().catch(() => {});
  }
}

const invokedPath = process.argv[1] ? resolve(process.argv[1]) : "";
const selfPath = fileURLToPath(import.meta.url);
if (invokedPath === selfPath) {
  try {
    await runCli(process.argv.slice(2), process.env);
  } catch (error) {
    process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
    process.exit(1);
  }
}
