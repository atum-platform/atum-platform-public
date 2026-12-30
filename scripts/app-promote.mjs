#!/usr/bin/env node
/**
 * Turn-key registration promotion CLI (Slice P1, Revision 3).
 *
 * Subcommands:
 *   plan     <slug> [options]   Generate immutable promotion plan + update approvals
 *   rehearse <plan> [options]   Rehearse target DB rollback + plan-specific local PG17 sequence + rollback-tree checks
 *   apply    <plan> [options]   Verify rehearsal & deployed Shell, commit promotion, verify catalog & optional look
 *   rollback <plan> [options]   Verify rehearsal & deployed Shell, repin outgoing, verify catalog
 *   status   [slug] [options]   Three-way digest comparison + read-only DB census
 *
 * Run via:
 *   pnpm app:promote <subcommand> ...
 *   node --conditions=react-server --experimental-strip-types scripts/app-promote.mjs ...
 */
import { createHash, randomUUID } from "node:crypto";
import { execFileSync, spawnSync } from "node:child_process";
import {
  chmodSync,
  closeSync,
  constants as fsConstants,
  cpSync,
  existsSync,
  fstatSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readSync,
  readFileSync,
  readdirSync,
  readlinkSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
  writeSync,
} from "node:fs";
import { createServer } from "node:net";
import { homedir, tmpdir } from "node:os";
import { dirname, isAbsolute, join, parse, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

import {
  APP_CONFORMANCE_REPORT_PROFILE,
  APP_SUBMISSION_PROFILE,
  AppConformanceReportSchema,
  AppSubmissionSchema,
  appSubmissionDigest,
  canonicalJson,
  lookPackCanonicalJson,
  lookPackDigest,
  sanitizeLookPackSvg,
  validateLookPackSubmission,
} from "@atum/protocol";

import {
  AppRegistrationSchema,
  appRegistrationDigest,
  appRegistrationGlyphIssues,
  appRegistrations,
  hasAppRegistrationsOverride,
  isIosCommerceRoute,
  parseStagedAppRegistrations,
  validateCompleteBundledRegistrations,
  validateStagedAppRegistrations,
} from "../apps/shell/src/lib/app-registration.ts";
import {
  AppRegistrationApprovalsSchema,
  checkBundledRegistrations,
} from "../apps/shell/src/lib/app-registration-approvals.ts";
import {
  projectAppManage,
  projectAppPanel,
  projectSurfaceRoutes,
} from "../apps/shell/src/lib/app-manifest-projection.ts";
import {
  createLifecycleCredential,
  revokeLifecycleCredential,
  runLifecycleCredentialCli,
} from "./app-lifecycle-credential.mjs";
import {
  REGISTRY_EVIDENCE_RE,
  REGISTRY_SUBCOMMANDS,
  admitRegistrationDocument,
  appendRehearsalRecord,
  assertRegistryEvidenceReference,
  collectPlanDocuments,
  declarationsDigest,
  defaultApprovalPath,
  documentsFromRegistrationFiles,
  ensurePlanRecord,
  loadTrustConfig,
  localRegistryMaterial,
  markOperationCommitted,
  operatorLabelFrom,
  prepareRegistryOperation,
  readNextGeneration,
  readRegistryAppBySlug,
  readRegistryDocument,
  readRegistryStatus,
  readRegistryVersion,
  readSidecar,
  readUnsignedPlan,
  readinessUrlFor,
  registryExecutionVariables,
  requirePublishedIcon,
  requireRegistryReadiness,
  resolveRegistryExecution,
  runRegistryCli,
  verifyPlanSidecar,
} from "./app-promote-registry.mjs";
import { withApplyRecheck } from "./app-promote-submission.mjs";

export { createLifecycleCredential, revokeLifecycleCredential };

export const PLAN_PROFILE = "atum.app-promotion-plan/1";
export const REHEARSAL_PROFILE = "atum.app-promotion-rehearsal/1";
export const RECEIPT_PROFILE = "atum.app-promotion-receipts/1";
export const SHELL_DEPLOY_RECORD_PROFILE = "atum.shell-deploy-record/1";
export const SUBMISSION_BUNDLE_MANIFEST_PROFILE = "atum.app-submission-bundle/1";
export const CONFORMANCE_EVIDENCE_PROFILE = "atum.app-conformance-evidence/1";
export const REQUIRED_SUBMISSION_PASS_CHECK_IDS = Object.freeze([
  "S1",
  "S2",
  "S3",
  "S4",
  "S5",
  "S6",
  "S7",
  "S8",
  "S9",
  "S10",
  "H1",
  "H2",
  "H3",
  "H4",
  "H5",
  "H6",
  "H7",
  "H8",
]);
const ALLOWED_SUBMISSION_MANIFEST_KEYS = new Set([
  "profile",
  "generated_at",
  "submission_digest",
  "submission_sha256",
  "report_sha256",
  "app_revision",
  "devkit",
  "protocol",
  "files",
  "assets",
]);
const ALLOWED_SUBMISSION_MANIFEST_ASSET_KEYS = new Set(["file", "path", "sha256", "bytes"]);
const HANDOFF_MARKER_FILE = ".atum-handoff-bundle";
const HANDOFF_MARKER_CONTENT = `${SUBMISSION_BUNDLE_MANIFEST_PROFILE}\n`;
const RESERVED_BUNDLE_METADATA_FILES = new Set([
  "submission.json",
  "conformance-report.json",
  "manifest.json",
  "summary.md",
  HANDOFF_MARKER_FILE,
]);
const SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/u;
const CHECK_ID_RE = /^[SH][1-9][0-9]?$/u;
const ALLOWED_CONFORMANCE_EVIDENCE_KEYS = new Set([
  "profile",
  "generated_at",
  "deployed_revision",
  "submission_digest",
  "live_target",
  "runner",
  "protocol",
  "files",
  "vectors",
  "checks",
]);
const ALLOWED_EVIDENCE_LIVE_TARGET_KEYS = new Set(["url", "verified_revision", "mock_interactions"]);
const ALLOWED_EVIDENCE_MOCK_INTERACTIONS_KEYS = new Set([
  "launch_redeems",
  "launch_authorizes",
  "webhook_replies",
]);
const ALLOWED_EVIDENCE_RUNNER_KEYS = new Set(["identity", "devkit", "node_version"]);
const ALLOWED_EVIDENCE_DEVKIT_KEYS = new Set(["name", "version", "integrity"]);
const ALLOWED_EVIDENCE_PROTOCOL_KEYS = new Set([
  "name",
  "version",
  "mode",
  "integrity",
  "tar_sha256",
  "trusted_external",
  "installed_tree_sha256",
]);
const ALLOWED_EVIDENCE_FILE_ENTRY_KEYS = new Set(["path", "sha256", "bytes"]);
const ALLOWED_EVIDENCE_CHECK_KEYS = new Set(["id", "status", "detail"]);
const PROTOCOL_MODES = new Set(["release", "local-pack", "registry"]);

const REPO_ROOT = resolve(fileURLToPath(new URL("..", import.meta.url)));
export const DEFAULT_REGISTRATIONS_PATH = resolve(REPO_ROOT, "apps/shell/src/lib/app-registrations.json");
export const DEFAULT_STAGED_REGISTRATIONS_PATH = resolve(REPO_ROOT, "apps/shell/src/lib/app-registrations.staged.json");
export const DEFAULT_APPROVALS_PATH = resolve(REPO_ROOT, "apps/shell/src/lib/app-registration-approvals.json");
export const DEFAULT_SQL_BODY_PATH = resolve(REPO_ROOT, "scripts/sql/app-promote-body.sql");
export const DEFAULT_FIRST_SQL_BODY_PATH = resolve(REPO_ROOT, "scripts/sql/app-promote-first-body.sql");
export const DEFAULT_SQL_READBACK_PATH = resolve(REPO_ROOT, "scripts/sql/app-promote-readback.sql");
export const DEFAULT_PROMOTIONS_DIR = resolve(REPO_ROOT, "docs/operations/promotions");
export const DEFAULT_VECTOR_MANIFEST_PATH = resolve(REPO_ROOT, "packages/app-protocol/vectors/manifest.json");
export const DEFAULT_PROTOCOL_PACKAGE_JSON_PATH = resolve(REPO_ROOT, "packages/app-protocol/package.json");
export const DEFAULT_VERCEL_PROJECT_ID = "prj_BBBBBBBBBBBBBBBBBBBBBBBBBBBB";
export const DEFAULT_VERCEL_ORG_ID = "team_CCCCCCCCCCCCCCCCCCCCCCCC";
export const DEFAULT_VERCEL_API_ORIGIN = "https://api.vercel.com";
export const VERCEL_ENV_PULL_TIMEOUT_MS = 30_000;
export const VERCEL_ENV_PULL_MAX_BYTES = 1024 * 1024;
const VERCEL_AUTH_JSON_MAX_BYTES = 64 * 1024;
export const DEFAULT_SHELL_DOMAIN = "api.atumplatform.com";
export const DEFAULT_SUPABASE_PROD_PROJECT_REF = "fixtureprojectref000";
const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1"]);
const EPHEMERAL_REHEARSAL_DB_RE = /^atum_rehearse_[0-9a-f]{16}$/u;

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;
const SHA256_RE = /^[0-9a-f]{64}$/u;
const SRI_SHA512_RE = /^sha512-[A-Za-z0-9+/]{86}==$/u;
const GIT_COMMIT_HEX_RE = /^[0-9a-f]{7,64}$/u;
const COMMIT_SHA_RE = /^[0-9a-f]{40}$/u;
const DEPLOYMENT_ID_RE = /^dpl_[A-Za-z0-9]+$/u;
const VERCEL_PROJECT_ID_RE = /^prj_[A-Za-z0-9]+$/u;
const VERCEL_ORG_ID_RE = /^team_[A-Za-z0-9]+$/u;
const TAG_RE = /^[a-z0-9][a-z0-9-]{0,39}$/u;
export const DOCS_PATH_RE = /^docs\/[A-Za-z0-9._/-]+$/u;
const OPERATOR_ID_RE = /^[A-Za-z0-9._@:+-]{1,128}$/u;
const BOT_STATES = new Set(["provisioning", "paused", "acceptance", "active"]);
const FIRST_BOT_TARGET_STATES = new Set(["paused", "acceptance", "active"]);
const VERIFICATION_TIERS = new Set(["unverified", "verified", "official"]);
const LAUNCH_POLICIES = new Set(["disabled", "linked_only", "active_member"]);
const ROSTER_AUDIENCES = new Set(["internal", "public"]);
const ROSTER_STATES = new Set(["available", "coming_soon"]);
const CREDENTIAL_DIRECTIONS = new Set(["platform_to_app", "app_to_platform"]);
const DIRECT_PROFILES = new Set(["atum.turn-memory/1", "atum.turn-memory/2"]);
const PURCHASE_ROUTES = new Set(["chat", "top-up", "purchase"]);

const MAX_REHEARSAL_AGE_MS = 24 * 60 * 60 * 1000;
const EXPECTED_LOCAL_SEQUENCE_TRANSITIONS = [
  "promote_insert",
  "already_promoted",
  "rollback_repin",
  "already_rolled_back",
  "promote_repin",
];
export const EXPECTED_FIRST_LOCAL_SEQUENCE_TRANSITIONS = [
  "first_activate",
  "already_first_activated",
  "first_rollback",
  "already_first_rolled_back",
  "first_reactivate",
];

export function defaultSqlBodyPathForPlan(plan) {
  return plan?.kind === "first" ? DEFAULT_FIRST_SQL_BODY_PATH : DEFAULT_SQL_BODY_PATH;
}

/**
 * Narrow allow-list for the P1 `--surface <file>` legacy pre-parse adapter (§3.6).
 * `web_origin` is handled explicitly (compare-and-discard) and is NOT in this set.
 * Every other key (all operator-only keys) is strictly refused.
 */
export const ALLOWED_LEGACY_SURFACE_KEYS = new Set([
  "panel_menu",
  "composer_actions",
  "chat_chips",
  "ios_non_commerce_route_ids",
  "starter_chips",
  "chip_labels",
  "chip_label_instance_routes",
  "manage",
]);

export function sha256Hex(value) {
  return createHash("sha256").update(value).digest("hex");
}

export function fileSha256Hex(path) {
  return sha256Hex(readFileSync(path));
}

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function sleepSync(ms) {
  const sab = new SharedArrayBuffer(4);
  const view = new Int32Array(sab);
  Atomics.wait(view, 0, 0, ms);
}

/**
 * Scrub secrets, database URLs, bearer tokens, and raw credential values before
 * forwarding any error message or child-process output to stderr or receipts (P1-4).
 */
export function sanitizeSecretText(input, extraSecrets = []) {
  let text = String(input ?? "");
  const secrets = new Set();
  for (const s of extraSecrets) {
    if (typeof s === "string" && s.length >= 4) secrets.add(s);
  }
  for (const envKey of [
    "DATABASE_URL",
    "PGPASSWORD",
    "SUPABASE_SERVICE_ROLE_KEY",
    "VERCEL_TOKEN",
    "ATUM_CATALOG_AUTH_TOKEN",
  ]) {
    const val = process.env[envKey];
    if (typeof val === "string" && val.length >= 4) {
      secrets.add(val);
      try {
        if (envKey === "DATABASE_URL") {
          const parsed = new URL(val);
          if (parsed.password && parsed.password.length >= 4) {
            secrets.add(parsed.password);
            secrets.add(decodeURIComponent(parsed.password));
          }
        }
      } catch {
        // Ignore unparsable env URL.
      }
    }
  }
  // Replace longest secrets first so substrings do not leave fragments.
  const orderedSecrets = [...secrets].sort((a, b) => b.length - a.length);
  for (const secret of orderedSecrets) {
    text = text.split(secret).join("<redacted>");
  }
  text = text
    .replace(/\bpostgres(?:ql)?:\/\/[^\s'"`)]+/giu, "postgresql://<redacted>")
    .replace(/\bhttps?:\/\/[^@\s'"]+@[^\s'"`)]+/giu, "https://<redacted>")
    .replace(/\b(?:eyJ|sb_secret_|vcp_|sbp_|syt_)[A-Za-z0-9._-]+/gu, "<redacted>")
    .replace(/\b(Bearer)\s+[A-Za-z0-9._~+/-]+=*/giu, "$1 <redacted>")
    .replace(/\b(password|passwd|secret|token|apikey|api_key)\s*([:=])\s*['"]?[^\s'",;)}\]]+/giu, "$1$2<redacted>");
  return text;
}

/**
 * Escape a field for libpq `.pgpass` format (`\` and `:` must be backslash-escaped).
 */
export function escapePgpassField(value) {
  if (value === undefined || value === null || value === "") return "*";
  return String(value).replaceAll("\\", "\\\\").replaceAll(":", "\\:");
}

/**
 * Parse a PostgreSQL connection URL into libpq parameters so secrets NEVER reach argv (P1-4).
 */
export function parseDatabaseUrl(dbUrl) {
  if (!dbUrl || typeof dbUrl !== "string") {
    throw new Error("db_url_required: pass --db-url <postgres-url> or set DATABASE_URL");
  }
  let parsed;
  try {
    parsed = new URL(dbUrl);
  } catch {
    throw new Error("db_url_invalid: database URL is malformed");
  }
  if (parsed.protocol !== "postgres:" && parsed.protocol !== "postgresql:") {
    throw new Error("db_url_invalid: database URL protocol must be postgres:// or postgresql://");
  }
  const params = parsed.searchParams;
  const host = parsed.hostname ? decodeURIComponent(parsed.hostname) : (params.get("host") ?? "");
  const port = parsed.port || params.get("port") || "5432";
  const user = parsed.username ? decodeURIComponent(parsed.username) : (params.get("user") ?? "");
  const password = parsed.password ? decodeURIComponent(parsed.password) : (params.get("password") ?? "");
  const pathDb = parsed.pathname.replace(/^\//u, "");
  const database = pathDb ? decodeURIComponent(pathDb) : (params.get("dbname") ?? "");

  return {
    host,
    port,
    user,
    password,
    database,
    sslmode: params.get("sslmode") ?? null,
    sslrootcert: params.get("sslrootcert") ?? null,
    sslcert: params.get("sslcert") ?? null,
    sslkey: params.get("sslkey") ?? null,
    channelBinding: params.get("channel_binding") ?? null,
    applicationName: params.get("application_name") ?? null,
    options: params.get("options") ?? null,
  };
}

export function isLoopbackHost(host) {
  if (typeof host !== "string") return false;
  const cleaned = host.trim().replace(/^\[|\]$/gu, "").toLowerCase();
  return LOOPBACK_HOSTS.has(cleaned);
}

export function normalizeDbEndpoint(dbUrl) {
  const conn = parseDatabaseUrl(dbUrl);
  const rawHost = String(conn.host ?? "").trim().replace(/^\[|\]$/gu, "");
  const loopback = isLoopbackHost(rawHost);
  return {
    rawHost,
    host: loopback ? "<loopback>" : rawHost.toLowerCase(),
    port: String(conn.port || "5432"),
    database: String(conn.database || conn.user || "postgres"),
    user: String(conn.user || ""),
    loopback,
  };
}

/**
 * Refuse any non-loopback or target-colliding `--local-db-url` / `--local-template-db-url`
 * BEFORE executing any SQL (P0).
 */
export function assertSafeLocalRehearsalDbUrl(candidateUrl, targetDbUrl = null) {
  const cand = normalizeDbEndpoint(candidateUrl);
  if (!cand.loopback) {
    throw new Error(
      `local_rehearsal_non_loopback: refusing non-loopback local rehearsal database host "${cand.rawHost || "(empty)"}" (must be 127.0.0.1, localhost, or ::1)`,
    );
  }
  if (!/^[A-Za-z0-9_.-]+$/u.test(cand.database)) {
    throw new Error(`local_rehearsal_invalid_db: invalid local template database name "${cand.database}"`);
  }
  if (targetDbUrl) {
    const target = normalizeDbEndpoint(targetDbUrl);
    if (cand.host === target.host && cand.port === target.port && cand.database === target.database) {
      throw new Error(
        `local_rehearsal_target_collision: refusing --local-db-url / --local-template-db-url pointing to the same database as target (${cand.rawHost}:${cand.port}/${cand.database})`,
      );
    }
  }
  return cand;
}

/**
 * Resolve psql binary (supports PG_BIN / POSTGRES17_BIN / PATH).
 */
function psqlBin() {
  const dir = process.env.PG_BIN ?? process.env.POSTGRES17_BIN;
  if (dir) {
    const candidate = resolve(dir, "psql");
    if (existsSync(candidate)) return candidate;
  }
  return "psql";
}

/**
 * Execute `psql` with libpq environment parameters and a mode-0600 temp PGPASSFILE
 * cleaned up in `finally` — NEVER putting connection URLs or passwords in argv or PGPASSWORD (P1-4).
 */
export function runPsql({ dbUrl, args, input, execFileSyncImpl = execFileSync }) {
  const conn = parseDatabaseUrl(dbUrl);
  const childEnv = { ...process.env };
  for (const key of [
    "DATABASE_URL",
    "PGPASSWORD",
    "PGPASSFILE",
    "PGHOST",
    "PGPORT",
    "PGUSER",
    "PGDATABASE",
    "PGSSLMODE",
    "PGSSLROOTCERT",
    "PGSSLCERT",
    "PGSSLKEY",
    "PGCHANNELBINDING",
    "PGAPPNAME",
    "PGOPTIONS",
  ]) {
    delete childEnv[key];
  }

  if (conn.host) childEnv.PGHOST = conn.host;
  if (conn.port) childEnv.PGPORT = conn.port;
  if (conn.user) childEnv.PGUSER = conn.user;
  if (conn.database) childEnv.PGDATABASE = conn.database;
  if (conn.sslmode) childEnv.PGSSLMODE = conn.sslmode;
  if (conn.sslrootcert) childEnv.PGSSLROOTCERT = conn.sslrootcert;
  if (conn.sslcert) childEnv.PGSSLCERT = conn.sslcert;
  if (conn.sslkey) childEnv.PGSSLKEY = conn.sslkey;
  if (conn.channelBinding) childEnv.PGCHANNELBINDING = conn.channelBinding;
  if (conn.applicationName) childEnv.PGAPPNAME = conn.applicationName;
  if (conn.options) childEnv.PGOPTIONS = conn.options;

  let pgpassDir = null;
  let pgpassPath = null;
  try {
    if (conn.password) {
      pgpassDir = mkdtempSync(join(tmpdir(), "atum-pgpass-"));
      chmodSync(pgpassDir, 0o700);
      pgpassPath = join(pgpassDir, "pgpass");
      const line = [
        escapePgpassField(conn.host),
        escapePgpassField(conn.port),
        escapePgpassField(conn.database),
        escapePgpassField(conn.user),
        escapePgpassField(conn.password),
      ].join(":");
      writeFileSync(pgpassPath, `${line}\n`, { encoding: "utf8", mode: 0o600 });
      chmodSync(pgpassPath, 0o600);
      childEnv.PGPASSFILE = pgpassPath;
    }

    return execFileSyncImpl(psqlBin(), args, {
      input,
      encoding: "utf8",
      env: childEnv,
      stdio: ["pipe", "pipe", "pipe"],
    });
  } catch (error) {
    const rawStderr = error?.stderr ? String(error.stderr).trim() : "";
    const detail = rawStderr
      ? sanitizeSecretText(rawStderr, [dbUrl, conn.password])
      : sanitizeSecretText(
          `psql launch failed (${String(error?.code ?? error?.status ?? "exec_error")})`,
          [dbUrl, conn.password],
        );
    // A lost connection may hide a successful COMMIT. Keep the exit status,
    // without retaining the child process error or its unredacted output.
    throw Object.assign(new Error(detail), { psqlStatus: error?.status ?? null });
  } finally {
    if (pgpassPath && existsSync(pgpassPath)) {
      try {
        writeFileSync(pgpassPath, "", { encoding: "utf8", mode: 0o600 });
        unlinkSync(pgpassPath);
      } catch {
        // Best-effort zero/unlink before directory removal.
      }
    }
    if (pgpassDir) {
      rmSync(pgpassDir, { recursive: true, force: true });
    }
  }
}

/**
 * Narrow pre-parse adapter for legacy `--surface <file>` inputs (§3.6, closes R2.4).
 */
export function mergeLegacySurfaceAdapter(currentRegistration, rawSurface) {
  if (!isPlainObject(rawSurface)) {
    throw new Error("surface_invalid: --surface file must contain a JSON object");
  }
  if (!currentRegistration.surface) {
    throw new Error("surface_missing_reviewed_origin: current registration has no operator-reviewed surface.web_origin");
  }
  const reviewedOrigin = currentRegistration.surface.web_origin;

  for (const key of Object.keys(rawSurface)) {
    if (key === "web_origin") {
      if (typeof rawSurface.web_origin !== "string" || rawSurface.web_origin !== reviewedOrigin) {
        throw new Error(
          `surface_web_origin_mismatch: --surface web_origin (${String(rawSurface.web_origin)}) does not match operator-reviewed surface.web_origin (${reviewedOrigin})`,
        );
      }
      continue;
    }
    if (!ALLOWED_LEGACY_SURFACE_KEYS.has(key)) {
      throw new Error(`surface_disallowed_key: operator-only or unknown key "${key}" is refused in --surface input`);
    }
  }

  const nextSurface = { web_origin: reviewedOrigin };
  for (const key of ALLOWED_LEGACY_SURFACE_KEYS) {
    if (Object.hasOwn(rawSurface, key) && rawSurface[key] !== undefined) {
      nextSurface[key] = rawSurface[key];
    }
  }

  const candidate = {
    ...currentRegistration,
    surface: nextSurface,
  };

  const parsed = AppRegistrationSchema.parse(candidate);
  const glyphIssues = appRegistrationGlyphIssues(parsed);
  if (glyphIssues.length > 0) {
    throw new Error(`surface_glyph_invalid: ${glyphIssues.join("; ")}`);
  }

  return {
    registration: parsed,
    digest: appRegistrationDigest(parsed),
  };
}

function isPathInsideDir(childPath, parentDir) {
  const normalizedChild = resolve(childPath);
  const normalizedParent = resolve(parentDir);
  return normalizedChild === normalizedParent || normalizedChild.startsWith(`${normalizedParent}${sep}`);
}

function assertSafeRelativeBundlePath(relPath, fieldName = "path") {
  if (typeof relPath !== "string" || relPath.length === 0) {
    throw new Error(`submission_path_traversal: ${fieldName} must be a non-empty relative path`);
  }
  if (relPath.includes("\0") || /[\x00-\x1f\x7f]/u.test(relPath)) {
    throw new Error(`submission_path_traversal: ${fieldName} contains NUL or control characters`);
  }
  if (relPath.startsWith("/") || relPath.includes("\\") || /^[A-Za-z]:/u.test(relPath)) {
    throw new Error(`submission_path_traversal: ${fieldName} "${relPath}" must be a relative POSIX path`);
  }
  const segments = relPath.split("/");
  if (segments.some((segment) => segment.length === 0 || segment === "." || segment === "..")) {
    throw new Error(`submission_path_traversal: ${fieldName} "${relPath}" contains forbidden dot or empty segment`);
  }
  return segments;
}

function isAllowedDarwinSystemSymlink(currentPath) {
  if (process.platform !== "darwin") return false;
  if (currentPath !== "/var" && currentPath !== "/tmp" && currentPath !== "/etc") {
    return false;
  }
  try {
    const linkTarget = readlinkSync(currentPath);
    const expected = currentPath.slice(1);
    return linkTarget === `private/${expected}` || linkTarget === `/private/${expected}`;
  } catch {
    return false;
  }
}

function assertNoSymlinksInPathChain(
  targetPath,
  {
    symlinkErrorPrefix = "submission_symlink_refused",
    missingErrorPrefix = "submission_not_found",
    nonDirErrorPrefix = "submission_not_directory",
    label = "path",
  } = {},
) {
  const resolved = resolve(targetPath);
  const parsed = parse(resolved);
  const remainder = resolved.slice(parsed.root.length);
  const segments = remainder.split(sep).filter(Boolean);

  let current = parsed.root;
  for (let i = 0; i < segments.length; i += 1) {
    current = join(current, segments[i]);
    let st;
    try {
      st = lstatSync(current);
    } catch (error) {
      if (error?.code === "ENOENT") {
        throw new Error(`${missingErrorPrefix}: ${label} "${resolved}" does not exist`);
      }
      throw error;
    }
    if (st.isSymbolicLink()) {
      if (isAllowedDarwinSystemSymlink(current)) {
        continue;
      }
      throw new Error(`${symlinkErrorPrefix}: ${label} component "${current}" is a symbolic link`);
    }
    const isLast = i === segments.length - 1;
    if (!isLast && !st.isDirectory()) {
      throw new Error(`${nonDirErrorPrefix}: ancestor "${current}" of ${label} is not a directory`);
    }
  }
  return resolved;
}

function portablePathKey(relPath) {
  return String(relPath).normalize("NFC").toLowerCase();
}

function assertNoPortablePathCollisions(paths, contextLabel) {
  const seen = new Map();
  for (const relPath of paths) {
    const key = portablePathKey(relPath);
    const prev = seen.get(key);
    if (prev !== undefined && prev !== relPath) {
      throw new Error(
        `submission_path_collision: portable case/normalization collision between "${prev}" and "${relPath}" in ${contextLabel}`,
      );
    }
    seen.set(key, relPath);
  }
}

function readRegularFileNoFollow(
  fullPath,
  allowedRealRoot,
  displayPath,
  {
    symlinkErrorPrefix = "submission_symlink_refused",
    missingErrorPrefix = "submission_file_missing",
    nonRegularErrorPrefix = "submission_non_regular_file",
    traversalErrorPrefix = "submission_path_traversal",
    unreadableErrorPrefix = "submission_file_unreadable",
  } = {},
) {
  let lst;
  try {
    lst = lstatSync(fullPath);
  } catch (error) {
    if (error?.code === "ENOENT") {
      throw new Error(`${missingErrorPrefix}: missing required file "${displayPath}"`);
    }
    throw new Error(`${unreadableErrorPrefix}: cannot stat "${displayPath}" (${error?.code ?? error?.message ?? "io_error"})`);
  }
  if (lst.isSymbolicLink()) {
    throw new Error(`${symlinkErrorPrefix}: "${displayPath}" is a symbolic link`);
  }
  if (!lst.isFile()) {
    throw new Error(`${nonRegularErrorPrefix}: "${displayPath}" is not a regular file`);
  }
  const flags = fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW ?? 0);
  let fd;
  try {
    fd = openSync(fullPath, flags);
  } catch (error) {
    if (error?.code === "ELOOP") {
      throw new Error(`${symlinkErrorPrefix}: "${displayPath}" is a symbolic link`);
    }
    if (error?.code === "ENOENT") {
      throw new Error(`${missingErrorPrefix}: missing required file "${displayPath}"`);
    }
    throw new Error(`${unreadableErrorPrefix}: cannot open "${displayPath}" (${error?.code ?? error?.message ?? "io_error"})`);
  }
  try {
    const st = fstatSync(fd);
    if (!st.isFile()) {
      throw new Error(`${nonRegularErrorPrefix}: "${displayPath}" is not a regular file`);
    }
    const realPath = realpathSync(fullPath);
    if (allowedRealRoot !== null && !isPathInsideDir(realPath, allowedRealRoot)) {
      throw new Error(`${traversalErrorPrefix}: "${displayPath}" resolves outside allowed root`);
    }
    const bytes = readFileSync(fd);
    return {
      fullPath,
      realPath,
      bytes,
      sha256: sha256Hex(bytes),
      byteLength: bytes.byteLength,
    };
  } finally {
    closeSync(fd);
  }
}

function formatZodIssues(error) {
  const issues = error?.issues ?? [];
  if (issues.length === 0) return String(error);
  return issues
    .map((issue) => `${issue.path?.length ? issue.path.join(".") : "(root)"}: ${issue.message}`)
    .join("; ");
}

function walkSubmissionBundleDir(resolvedDir) {
  assertNoSymlinksInPathChain(resolvedDir, {
    symlinkErrorPrefix: "submission_symlink_refused",
    missingErrorPrefix: "submission_not_found",
    nonDirErrorPrefix: "submission_not_directory",
    label: "submission directory",
  });
  const rootStat = lstatSync(resolvedDir);
  if (!rootStat.isDirectory()) {
    throw new Error(`submission_not_directory: --submission "${resolvedDir}" must be a directory`);
  }

  const bundleRealDir = realpathSync(resolvedDir);
  const discoveredFiles = new Map();
  const discoveredDirs = new Set();
  const seenPortablePaths = new Map();

  function registerPortableEntry(relPath) {
    const key = portablePathKey(relPath);
    const prev = seenPortablePaths.get(key);
    if (prev !== undefined && prev !== relPath) {
      throw new Error(
        `submission_path_collision: portable case/normalization collision between "${prev}" and "${relPath}" in submission bundle`,
      );
    }
    seenPortablePaths.set(key, relPath);
  }

  function walk(currentDir, relPrefix) {
    const entries = readdirSync(currentDir).sort();
    for (const name of entries) {
      if (name.includes("\0") || /[\x00-\x1f\x7f]/u.test(name) || name === "." || name === "..") {
        throw new Error(`submission_path_traversal: illegal directory entry name "${name}"`);
      }
      const fullPath = join(currentDir, name);
      const relPath = relPrefix ? `${relPrefix}/${name}` : name;
      registerPortableEntry(relPath);

      const st = lstatSync(fullPath);
      if (st.isSymbolicLink()) {
        throw new Error(`submission_symlink_refused: "${relPath}" is a symbolic link`);
      }
      if (st.isDirectory()) {
        const realSubdir = realpathSync(fullPath);
        if (!isPathInsideDir(realSubdir, bundleRealDir)) {
          throw new Error(`submission_path_traversal: directory "${relPath}" resolves outside submission directory`);
        }
        discoveredDirs.add(relPath);
        walk(fullPath, relPath);
        continue;
      }
      if (st.isFile()) {
        // Read EVERY regular file ONCE into a single verified byte snapshot (P2-2).
        const snapshot = readRegularFileNoFollow(fullPath, bundleRealDir, relPath);
        discoveredFiles.set(relPath, snapshot);
        continue;
      }
      throw new Error(`submission_non_regular_file: "${relPath}" is neither a regular file nor a directory`);
    }
  }

  walk(resolvedDir, "");
  return { bundleDir: resolvedDir, bundleRealDir, discoveredFiles, discoveredDirs };
}

function loadAndVerifyLocalPlatformVectors({
  vectorManifestPath = DEFAULT_VECTOR_MANIFEST_PATH,
  protocolPackageJsonPath = DEFAULT_PROTOCOL_PACKAGE_JSON_PATH,
} = {}) {
  assertNoSymlinksInPathChain(protocolPackageJsonPath, {
    symlinkErrorPrefix: "submission_vector_manifest_invalid",
    missingErrorPrefix: "submission_vector_manifest_invalid",
    nonDirErrorPrefix: "submission_vector_manifest_invalid",
    label: "protocol package.json",
  });
  let protocolPkg;
  try {
    const pkgSnap = readRegularFileNoFollow(protocolPackageJsonPath, null, "packages/app-protocol/package.json", {
      symlinkErrorPrefix: "submission_vector_manifest_invalid",
      missingErrorPrefix: "submission_vector_manifest_invalid",
      nonRegularErrorPrefix: "submission_vector_manifest_invalid",
      unreadableErrorPrefix: "submission_vector_manifest_invalid",
    });
    protocolPkg = JSON.parse(pkgSnap.bytes.toString("utf8"));
  } catch (error) {
    throw new Error(
      `submission_vector_manifest_invalid: unable to load platform protocol package.json (${error instanceof Error ? error.message : String(error)})`,
    );
  }
  const supportedProtocolVersion =
    typeof protocolPkg?.version === "string" && SEMVER_RE.test(protocolPkg.version)
      ? protocolPkg.version
      : null;
  if (!supportedProtocolVersion) {
    throw new Error("submission_vector_manifest_invalid: platform protocol package.json has invalid or missing version");
  }

  const resolvedManifestPath = assertNoSymlinksInPathChain(vectorManifestPath, {
    symlinkErrorPrefix: "submission_vector_manifest_invalid",
    missingErrorPrefix: "submission_vector_manifest_invalid",
    nonDirErrorPrefix: "submission_vector_manifest_invalid",
    label: "vector manifest",
  });
  let vectorManifest;
  try {
    const manifestSnap = readRegularFileNoFollow(resolvedManifestPath, null, "vectors/manifest.json", {
      symlinkErrorPrefix: "submission_vector_manifest_invalid",
      missingErrorPrefix: "submission_vector_manifest_invalid",
      nonRegularErrorPrefix: "submission_vector_manifest_invalid",
      unreadableErrorPrefix: "submission_vector_manifest_invalid",
    });
    vectorManifest = JSON.parse(manifestSnap.bytes.toString("utf8"));
  } catch (error) {
    throw new Error(
      `submission_vector_manifest_invalid: unable to read or parse vector manifest (${error instanceof Error ? error.message : String(error)})`,
    );
  }

  if (
    !isPlainObject(vectorManifest)
    || vectorManifest.version !== "atum.app-protocol.vector-manifest/1"
    || typeof vectorManifest.package_version !== "string"
    || !isPlainObject(vectorManifest.files)
  ) {
    throw new Error("submission_vector_manifest_invalid: malformed platform vector manifest");
  }
  if (vectorManifest.package_version !== supportedProtocolVersion) {
    throw new Error(
      `submission_vector_manifest_invalid: vector manifest package_version (${vectorManifest.package_version}) disagrees with platform protocol version (${supportedProtocolVersion})`,
    );
  }
  const entries = Object.entries(vectorManifest.files);
  if (entries.length === 0) {
    throw new Error("submission_vector_manifest_invalid: platform vector manifest files map is empty");
  }

  const vectorsDir = dirname(resolvedManifestPath);
  const vectorsRealDir = realpathSync(vectorsDir);
  const verifiedFiles = new Map();
  for (const [fileName, pin] of entries) {
    if (
      typeof fileName !== "string"
      || fileName.length === 0
      || fileName === "."
      || fileName === ".."
      || /[/\\\x00-\x1f\x7f]/u.test(fileName)
    ) {
      throw new Error(`submission_vector_manifest_invalid: unsafe vector filename "${String(fileName)}" in manifest`);
    }
    if (!isPlainObject(pin) || !SHA256_RE.test(String(pin.sha256 ?? "")) || !Number.isInteger(pin.bytes) || pin.bytes <= 0) {
      throw new Error(`submission_vector_manifest_invalid: invalid pin for vector "${fileName}"`);
    }
    const diskPath = join(vectorsDir, fileName);
    const diskSnap = readRegularFileNoFollow(diskPath, vectorsRealDir, `vectors/${fileName}`, {
      symlinkErrorPrefix: "submission_vector_integrity_mismatch",
      missingErrorPrefix: "submission_vector_integrity_mismatch",
      nonRegularErrorPrefix: "submission_vector_integrity_mismatch",
      traversalErrorPrefix: "submission_vector_integrity_mismatch",
      unreadableErrorPrefix: "submission_vector_integrity_mismatch",
    });
    if (diskSnap.sha256 !== pin.sha256 || diskSnap.byteLength !== pin.bytes) {
      throw new Error(
        `submission_vector_integrity_mismatch: local platform vector "vectors/${fileName}" on disk (${diskSnap.sha256}, ${diskSnap.byteLength}B) disagrees with manifest pin (${pin.sha256}, ${pin.bytes}B)`,
      );
    }
    verifiedFiles.set(fileName, {
      manifestSha256: pin.sha256,
      manifestBytes: pin.bytes,
      diskSha256: diskSnap.sha256,
      diskBytes: diskSnap.byteLength,
    });
  }

  return {
    protocolVersion: supportedProtocolVersion,
    files: verifiedFiles,
  };
}

function verifyVectorsAgainstLocalPlatform(reportedVectors, reportedProtocolVersion, localPlatformVectors, sourceLabel) {
  if (reportedProtocolVersion !== localPlatformVectors.protocolVersion) {
    throw new Error(
      `submission_protocol_version_unsupported: ${sourceLabel} protocol version "${String(reportedProtocolVersion)}" does not match supported platform protocol version "${localPlatformVectors.protocolVersion}"`,
    );
  }
  if (!Array.isArray(reportedVectors) || reportedVectors.length === 0) {
    throw new Error(`submission_vector_hash_mismatch: ${sourceLabel} vectors must be a non-empty array`);
  }

  const reportVectorsByName = new Map();
  for (const vec of reportedVectors) {
    if (!isPlainObject(vec)) {
      throw new Error(`submission_vector_hash_mismatch: ${sourceLabel} vectors entry must be an object`);
    }
    const segments = assertSafeRelativeBundlePath(vec.path, `${sourceLabel} vectors[].path`);
    if (segments.length !== 2 || segments[0] !== "vectors") {
      throw new Error(`submission_vector_invalid_path: vector path "${vec.path}" must be under vectors/<file>`);
    }
    const fileName = segments[1];
    if (reportVectorsByName.has(fileName)) {
      throw new Error(`submission_vector_hash_mismatch: duplicate vector "vectors/${fileName}" in ${sourceLabel}`);
    }
    if (!SHA256_RE.test(String(vec.sha256 ?? "")) || !Number.isInteger(vec.bytes) || vec.bytes <= 0) {
      throw new Error(`submission_vector_hash_mismatch: invalid sha256/bytes for "vectors/${fileName}" in ${sourceLabel}`);
    }
    reportVectorsByName.set(fileName, vec);
  }

  for (const [fileName, pin] of localPlatformVectors.files.entries()) {
    const reported = reportVectorsByName.get(fileName);
    if (!reported) {
      throw new Error(
        `submission_vector_hash_mismatch: missing pinned vector "vectors/${fileName}" in ${sourceLabel}`,
      );
    }
    if (
      reported.sha256 !== pin.manifestSha256
      || reported.sha256 !== pin.diskSha256
      || reported.bytes !== pin.manifestBytes
      || reported.bytes !== pin.diskBytes
    ) {
      throw new Error(
        `submission_vector_hash_mismatch: vector "vectors/${fileName}" hash/size in ${sourceLabel} differs from verified platform vector`,
      );
    }
  }
  for (const fileName of reportVectorsByName.keys()) {
    if (!localPlatformVectors.files.has(fileName)) {
      throw new Error(
        `submission_vector_hash_mismatch: unexpected vector "vectors/${fileName}" in ${sourceLabel}`,
      );
    }
  }
}

function collectLookSubmissionLayerAssetFiles(lookSubmission) {
  const layers = [
    ...(lookSubmission?.chat?.background?.light?.layers ?? []),
    ...(lookSubmission?.chat?.background?.dark?.layers ?? []),
    ...(lookSubmission?.start_card?.band?.layers ?? []),
    ...(lookSubmission?.panel?.background?.light?.layers ?? []),
    ...(lookSubmission?.panel?.background?.dark?.layers ?? []),
    ...(lookSubmission?.panel?.chrome?.light?.layers ?? []),
    ...(lookSubmission?.panel?.chrome?.dark?.layers ?? []),
  ];
  const referenced = new Set();
  for (const layer of layers) {
    if (layer?.asset && typeof layer.asset.file === "string") {
      referenced.add(layer.asset.file);
    }
  }
  return referenced;
}

function sniffLookAssetKind(bytes) {
  const head = bytes.subarray(0, 64);
  const text = new TextDecoder().decode(head).replace(/^\uFEFF/u, "").trimStart();
  if (text.startsWith("<svg") || text.startsWith("<?xml")) return "svg";
  if (head.length >= 8 && head[0] === 0x89 && String.fromCharCode(...head.subarray(1, 4)) === "PNG") return "png";
  if (
    head.length >= 12
    && String.fromCharCode(...head.subarray(0, 4)) === "RIFF"
    && String.fromCharCode(...head.subarray(8, 12)) === "WEBP"
  ) {
    return "webp";
  }
  if (head.length >= 3 && head[0] === 0xff && head[1] === 0xd8 && head[2] === 0xff) return "jpeg";
  return null;
}

function parsePngMetadata(bytes) {
  const sig = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
  if (bytes.byteLength < 24 || !sig.every((b, idx) => bytes[idx] === b)) {
    return null;
  }
  const ihdrLen = bytes.readUInt32BE(8);
  const ihdrType = bytes.subarray(12, 16).toString("ascii");
  if (ihdrLen !== 13 || ihdrType !== "IHDR") return null;
  const width = bytes.readUInt32BE(16);
  const height = bytes.readUInt32BE(20);
  let animated = false;
  let offset = 8;
  while (offset + 12 <= bytes.byteLength) {
    const chunkLen = bytes.readUInt32BE(offset);
    const chunkType = bytes.subarray(offset + 4, offset + 8).toString("ascii");
    if (chunkType === "acTL") {
      animated = true;
    }
    const nextOffset = offset + 12 + chunkLen;
    if (nextOffset <= offset || nextOffset > bytes.byteLength) break;
    offset = nextOffset;
    if (chunkType === "IEND") break;
  }
  return { mime: "image/png", width, height, animated };
}

function parseWebpMetadata(bytes) {
  if (bytes.byteLength < 20) return null;
  let width = 0;
  let height = 0;
  let animated = false;
  let foundDims = false;
  let offset = 12;
  while (offset + 8 <= bytes.byteLength) {
    const fourCC = bytes.subarray(offset, offset + 4).toString("ascii");
    const chunkSize = bytes.readUInt32LE(offset + 4);
    const dataOffset = offset + 8;
    if (dataOffset + chunkSize > bytes.byteLength) break;
    if (fourCC === "VP8 " && chunkSize >= 10) {
      const frameTag = bytes[dataOffset] | (bytes[dataOffset + 1] << 8) | (bytes[dataOffset + 2] << 16);
      const isKeyframe = (frameTag & 1) === 0;
      if (isKeyframe && bytes[dataOffset + 3] === 0x9d && bytes[dataOffset + 4] === 0x01 && bytes[dataOffset + 5] === 0x2a) {
        width = bytes.readUInt16LE(dataOffset + 6) & 0x3fff;
        height = bytes.readUInt16LE(dataOffset + 8) & 0x3fff;
        foundDims = true;
      }
    } else if (fourCC === "VP8L" && chunkSize >= 5 && bytes[dataOffset] === 0x2f) {
      const bits = bytes.readUInt32LE(dataOffset + 1);
      width = (bits & 0x3fff) + 1;
      height = ((bits >> 14) & 0x3fff) + 1;
      foundDims = true;
    } else if (fourCC === "VP8X" && chunkSize >= 10) {
      const flags = bytes[dataOffset];
      if ((flags & 0x02) !== 0) animated = true;
      width = 1 + (bytes[dataOffset + 4] | (bytes[dataOffset + 5] << 8) | (bytes[dataOffset + 6] << 16));
      height = 1 + (bytes[dataOffset + 7] | (bytes[dataOffset + 8] << 8) | (bytes[dataOffset + 9] << 16));
      foundDims = true;
    } else if (fourCC === "ANIM") {
      animated = true;
    }
    const paddedSize = chunkSize + (chunkSize % 2);
    const nextOffset = dataOffset + paddedSize;
    if (nextOffset <= offset) break;
    offset = nextOffset;
  }
  return foundDims ? { mime: "image/webp", width, height, animated } : null;
}

function parseJpegMetadata(bytes) {
  if (bytes.byteLength < 4 || bytes[0] !== 0xff || bytes[1] !== 0xd8) return null;
  const sofMarkers = new Set([0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf]);
  let offset = 2;
  while (offset + 1 < bytes.byteLength) {
    while (offset < bytes.byteLength && bytes[offset] !== 0xff) {
      offset += 1;
    }
    while (offset < bytes.byteLength && bytes[offset] === 0xff) {
      offset += 1;
    }
    if (offset >= bytes.byteLength) break;
    const marker = bytes[offset];
    offset += 1;
    if (marker === 0xd9 || marker === 0xda) break;
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd8)) continue;
    if (offset + 2 > bytes.byteLength) break;
    const segLen = bytes.readUInt16BE(offset);
    if (segLen < 2 || offset + segLen > bytes.byteLength) break;
    if (sofMarkers.has(marker)) {
      if (segLen < 7) return null;
      const height = bytes.readUInt16BE(offset + 3);
      const width = bytes.readUInt16BE(offset + 5);
      return { mime: "image/jpeg", width, height, animated: false };
    }
    offset += segLen;
  }
  return null;
}

function inspectLookAssetForValidation(rawAssetBytes, assetRelPath) {
  const kind = sniffLookAssetKind(rawAssetBytes);
  if (!kind) {
    throw new Error(`submission_look_invalid: asset "${assetRelPath}" has unsupported binary signature`);
  }
  if (kind === "svg") {
    // Apply canonical sanitized-SVG byte-equality check based on DETECTED SVG content, not filename extension (P2-3).
    const sanitized = sanitizeLookPackSvg(rawAssetBytes);
    if (!sanitized.success) {
      throw new Error(`submission_look_invalid: SVG "${assetRelPath}" rejected by sanitizeLookPackSvg (${sanitized.detail})`);
    }
    if (!Buffer.from(sanitized.bytes).equals(rawAssetBytes)) {
      throw new Error(`submission_look_invalid: SVG "${assetRelPath}" is not canonically sanitized`);
    }
    return {
      bytes: rawAssetBytes,
      mime: "image/svg+xml",
      width: sanitized.width,
      height: sanitized.height,
      animated: false,
    };
  }
  const meta =
    kind === "png"
      ? parsePngMetadata(rawAssetBytes)
      : kind === "webp"
        ? parseWebpMetadata(rawAssetBytes)
        : parseJpegMetadata(rawAssetBytes);
  if (!meta) {
    throw new Error(`submission_look_invalid: raster asset "${assetRelPath}" (${kind}) has invalid or unreadable dimensions`);
  }
  return {
    bytes: rawAssetBytes,
    mime: meta.mime,
    width: meta.width,
    height: meta.height,
    animated: meta.animated,
  };
}

function validateSubmissionBundleManifest({
  rawManifest,
  submissionDigest,
  submissionFileSha256,
  reportFileSha256,
  parsedReport,
  parsedSubmission,
}) {
  if (!isPlainObject(rawManifest)) {
    throw new Error("submission_manifest_invalid: MANIFEST.json must be a JSON object");
  }
  for (const key of Object.keys(rawManifest)) {
    if (!ALLOWED_SUBMISSION_MANIFEST_KEYS.has(key)) {
      throw new Error(`submission_manifest_invalid: unexpected key "${key}" in MANIFEST.json`);
    }
  }
  if (rawManifest.profile !== SUBMISSION_BUNDLE_MANIFEST_PROFILE) {
    throw new Error(
      `submission_manifest_invalid: MANIFEST.json profile must be "${SUBMISSION_BUNDLE_MANIFEST_PROFILE}", got "${String(rawManifest.profile)}"`,
    );
  }
  if (typeof rawManifest.generated_at !== "string" || !Number.isFinite(Date.parse(rawManifest.generated_at))) {
    throw new Error("submission_manifest_invalid: MANIFEST.json generated_at must be a valid timestamp");
  }
  if (rawManifest.submission_digest !== submissionDigest) {
    throw new Error(
      `submission_manifest_mismatch: MANIFEST.json submission_digest (${String(rawManifest.submission_digest)}) disagrees with recomputed submission_digest (${submissionDigest})`,
    );
  }
  if (rawManifest.submission_sha256 !== submissionFileSha256) {
    throw new Error(
      `submission_file_hash_mismatch: submission.json SHA-256 (${submissionFileSha256}) disagrees with MANIFEST.json submission_sha256 (${String(rawManifest.submission_sha256)})`,
    );
  }
  if (rawManifest.report_sha256 !== reportFileSha256) {
    throw new Error(
      `submission_file_hash_mismatch: conformance-report.json SHA-256 (${reportFileSha256}) disagrees with MANIFEST.json report_sha256 (${String(rawManifest.report_sha256)})`,
    );
  }
  if (canonicalJson(rawManifest.app_revision) !== canonicalJson(parsedReport.app_revision)) {
    throw new Error("submission_manifest_mismatch: MANIFEST.json app_revision disagrees with conformance-report.json");
  }
  if (canonicalJson(rawManifest.devkit) !== canonicalJson(parsedReport.devkit)) {
    throw new Error("submission_manifest_mismatch: MANIFEST.json devkit disagrees with conformance-report.json");
  }
  if (canonicalJson(rawManifest.protocol) !== canonicalJson(parsedReport.protocol)) {
    throw new Error("submission_manifest_mismatch: MANIFEST.json protocol disagrees with conformance-report.json");
  }
  if (canonicalJson(rawManifest.files) !== canonicalJson(parsedReport.files)) {
    throw new Error("submission_manifest_mismatch: MANIFEST.json files list disagrees with conformance-report.json");
  }
  if (!Array.isArray(rawManifest.assets)) {
    throw new Error("submission_manifest_invalid: MANIFEST.json assets must be an array");
  }
  const seenAssetFiles = new Set();
  const manifestAssetsByFile = new Map();
  for (const item of rawManifest.assets) {
    if (!isPlainObject(item)) {
      throw new Error("submission_manifest_invalid: MANIFEST.json assets entry must be an object");
    }
    for (const key of Object.keys(item)) {
      if (!ALLOWED_SUBMISSION_MANIFEST_ASSET_KEYS.has(key)) {
        throw new Error(`submission_manifest_invalid: unexpected key "${key}" in MANIFEST.json assets entry`);
      }
    }
    if (
      typeof item.file !== "string"
      || item.file.length === 0
      || item.file === "."
      || item.file === ".."
      || item.file.startsWith(".")
      || /[/\\\x00-\x1f\x7f]/u.test(item.file)
    ) {
      throw new Error(`submission_path_traversal: invalid look asset file "${String(item.file)}" in MANIFEST.json`);
    }
    if (RESERVED_BUNDLE_METADATA_FILES.has(portablePathKey(item.file))) {
      throw new Error(`submission_manifest_invalid: look asset "${item.file}" collides with reserved bundle metadata filename`);
    }
    assertSafeRelativeBundlePath(item.path, "MANIFEST.json assets[].path");
    if (item.path !== `assets/${item.file}`) {
      throw new Error(
        `submission_manifest_invalid: MANIFEST.json asset path "${item.path}" must equal "assets/${item.file}"`,
      );
    }
    if (!SHA256_RE.test(String(item.sha256 ?? "")) || !Number.isInteger(item.bytes) || item.bytes <= 0) {
      throw new Error(`submission_manifest_invalid: invalid sha256/bytes for asset "${item.file}" in MANIFEST.json`);
    }
    if (seenAssetFiles.has(item.file)) {
      throw new Error(`submission_manifest_invalid: duplicate asset "${item.file}" in MANIFEST.json`);
    }
    seenAssetFiles.add(item.file);
    manifestAssetsByFile.set(item.file, item);
  }
  assertNoPortablePathCollisions([...seenAssetFiles], "MANIFEST.json assets[]");

  const submissionAssets = parsedSubmission.look?.assets ?? [];
  if (manifestAssetsByFile.size !== submissionAssets.length) {
    throw new Error(
      `submission_manifest_mismatch: MANIFEST.json lists ${manifestAssetsByFile.size} asset(s), submission.json lists ${submissionAssets.length}`,
    );
  }
  for (const subAsset of submissionAssets) {
    const manifestAsset = manifestAssetsByFile.get(subAsset.file);
    if (!manifestAsset) {
      throw new Error(`submission_manifest_mismatch: asset "${subAsset.file}" missing from MANIFEST.json`);
    }
    if (manifestAsset.sha256 !== subAsset.sha256 || manifestAsset.bytes !== subAsset.bytes) {
      throw new Error(
        `submission_asset_hash_mismatch: MANIFEST.json disagrees with submission.json for asset "${subAsset.file}"`,
      );
    }
  }
  return rawManifest;
}

/**
 * Load and strictly verify a submission bundle directory emitted by `atum-app handoff`
 * against the frozen `@atum-platform/app-protocol` schemas (`AppSubmissionSchema`,
 * `AppConformanceReportSchema`) and recomputed on-disk SHA-256 hashes (Slice P1c, §4.2).
 */
export function loadAndVerifySubmissionBundle(
  submissionDir,
  {
    vectorManifestPath = DEFAULT_VECTOR_MANIFEST_PATH,
    protocolPackageJsonPath = DEFAULT_PROTOCOL_PACKAGE_JSON_PATH,
  } = {},
) {
  if (typeof submissionDir !== "string" || submissionDir.trim().length === 0) {
    throw new Error("submission_path_invalid: --submission requires a non-empty directory path");
  }
  if (submissionDir.includes("\0") || /[\x00-\x1f\x7f]/u.test(submissionDir)) {
    throw new Error("submission_path_traversal: --submission path contains NUL or control characters");
  }

  const resolvedDir = resolve(submissionDir);
  const { bundleDir, bundleRealDir, discoveredFiles, discoveredDirs } = walkSubmissionBundleDir(resolvedDir);

  if (!discoveredFiles.has("submission.json")) {
    throw new Error(`submission_file_missing: required "submission.json" not found in ${bundleDir}`);
  }
  if (!discoveredFiles.has("conformance-report.json")) {
    throw new Error(`submission_file_missing: required "conformance-report.json" not found in ${bundleDir}`);
  }

  // 1. Parse submission.json from its single verified byte snapshot (zero local schema copy)
  const submissionSnap = discoveredFiles.get("submission.json");
  const rawSubmissionBytes = submissionSnap.bytes;
  const submissionFileSha256 = submissionSnap.sha256;
  const submissionFileBytes = submissionSnap.byteLength;
  let rawSubmission;
  try {
    rawSubmission = JSON.parse(rawSubmissionBytes.toString("utf8"));
  } catch (error) {
    throw new Error(`submission_invalid_json: submission.json is not valid JSON (${error.message})`);
  }
  const submissionResult = AppSubmissionSchema.safeParse(rawSubmission);
  if (!submissionResult.success) {
    throw new Error(`submission_schema_invalid: ${formatZodIssues(submissionResult.error)}`);
  }
  const parsedSubmission = submissionResult.data;
  const computedSubmissionDigest = appSubmissionDigest(parsedSubmission);

  // 2. Parse conformance-report.json from its single verified byte snapshot
  const reportSnap = discoveredFiles.get("conformance-report.json");
  const rawReportBytes = reportSnap.bytes;
  const reportFileSha256 = reportSnap.sha256;
  let rawReport;
  try {
    rawReport = JSON.parse(rawReportBytes.toString("utf8"));
  } catch (error) {
    throw new Error(`submission_report_invalid_json: conformance-report.json is not valid JSON (${error.message})`);
  }
  const reportResult = AppConformanceReportSchema.safeParse(rawReport);
  if (!reportResult.success) {
    throw new Error(`submission_report_schema_invalid: ${formatZodIssues(reportResult.error)}`);
  }
  const parsedReport = reportResult.data;
  const reportCanonicalSha256 = sha256Hex(Buffer.from(lookPackCanonicalJson(parsedReport), "utf8"));

  // 3. Enforce report semantic & conformance gates (§4.2)
  if (parsedReport.submission_digest !== computedSubmissionDigest) {
    throw new Error(
      `submission_digest_mismatch: recomputed submission_digest (${computedSubmissionDigest}) disagrees with conformance-report.json (${parsedReport.submission_digest})`,
    );
  }
  if (parsedReport.level !== "L2" || parsedReport.partial !== false) {
    throw new Error(
      `submission_report_partial: conformance report must be complete L2 (level=${parsedReport.level}, partial=${String(parsedReport.partial)})`,
    );
  }
  if (parsedReport.app_revision.clean !== true) {
    throw new Error("submission_dirty_tree: conformance report app_revision.clean must be true");
  }
  const badChecks = parsedReport.checks.filter(
    (check) => check.status !== "pass" && check.status !== "platform_side",
  );
  if (badChecks.length > 0) {
    throw new Error(
      `submission_check_failed: conformance report contains non-passing check(s): ${badChecks.map((c) => `${c.id}=${c.status}`).join(", ")}`,
    );
  }
  const checkById = new Map(parsedReport.checks.map((check) => [check.id, check]));
  for (const requiredId of REQUIRED_SUBMISSION_PASS_CHECK_IDS) {
    const entry = checkById.get(requiredId);
    const allowedStatuses = requiredId === "S6" ? new Set(["pass", "platform_side"]) : new Set(["pass"]);
    if (!entry || !allowedStatuses.has(entry.status)) {
      throw new Error(
        `submission_required_check_missing: required check ${requiredId} has disallowed or missing status "${String(entry?.status ?? "missing")}" in conformance-report.json`,
      );
    }
  }

  // 4. Fail-closed vector verification: require manifest + hash EVERY local platform vector file on disk (P1-3)
  const localPlatformVectors = loadAndVerifyLocalPlatformVectors({
    vectorManifestPath,
    protocolPackageJsonPath,
  });
  verifyVectorsAgainstLocalPlatform(
    parsedReport.vectors,
    parsedReport.protocol.version,
    localPlatformVectors,
    "conformance-report.json",
  );

  // 5. Parse & verify MANIFEST.json from its single snapshot when present (determines layout)
  let manifest = null;
  if (discoveredFiles.has("MANIFEST.json")) {
    const manifestSnap = discoveredFiles.get("MANIFEST.json");
    let rawManifest;
    try {
      rawManifest = JSON.parse(manifestSnap.bytes.toString("utf8"));
    } catch (error) {
      throw new Error(`submission_manifest_invalid: MANIFEST.json is not valid JSON (${error.message})`);
    }
    manifest = validateSubmissionBundleManifest({
      rawManifest,
      submissionDigest: computedSubmissionDigest,
      submissionFileSha256,
      reportFileSha256,
      parsedReport,
      parsedSubmission,
    });
  }
  const isManifestLayout = manifest !== null;

  // 6. Verify EVERY look asset from single byte snapshot + exact layer-referenced set + content-sniffed SVG/raster validation (P2-1, P2-2, P2-3)
  const lookAssets = [];
  const lookAssetFiles = new Set();
  const reportFileByPath = new Map();
  for (const fileEntry of parsedReport.files) {
    assertSafeRelativeBundlePath(fileEntry.path, "conformance-report.json files[].path");
    reportFileByPath.set(fileEntry.path, fileEntry);
  }
  assertNoPortablePathCollisions(parsedReport.files.map((f) => f.path), "conformance-report.json files[]");

  const allowedFiles = new Set(["submission.json", "conformance-report.json"]);
  if (isManifestLayout) {
    allowedFiles.add("MANIFEST.json");
    if (discoveredFiles.has("SUMMARY.md")) {
      allowedFiles.add("SUMMARY.md");
    }
    if (discoveredFiles.has(HANDOFF_MARKER_FILE)) {
      const markerSnap = discoveredFiles.get(HANDOFF_MARKER_FILE);
      if (!markerSnap.bytes.equals(Buffer.from(HANDOFF_MARKER_CONTENT, "utf8"))) {
        throw new Error(
          `submission_manifest_invalid: "${HANDOFF_MARKER_FILE}" marker file does not match expected handoff profile`,
        );
      }
      allowedFiles.add(HANDOFF_MARKER_FILE);
    }
  }

  if (parsedSubmission.look) {
    const referencedLayerFiles = collectLookSubmissionLayerAssetFiles(parsedSubmission.look.submission);
    assertNoPortablePathCollisions(
      parsedSubmission.look.assets.map((asset) => asset.file),
      "submission.json look.assets[]",
    );
    const assetsMap = {};
    for (const asset of parsedSubmission.look.assets) {
      if (
        asset.file === "."
        || asset.file === ".."
        || asset.file.startsWith(".")
        || /[/\\\x00-\x1f\x7f]/u.test(asset.file)
      ) {
        throw new Error(`submission_path_traversal: invalid look asset filename "${asset.file}"`);
      }
      if (RESERVED_BUNDLE_METADATA_FILES.has(portablePathKey(asset.file))) {
        throw new Error(
          `submission_reserved_filename: look asset "${asset.file}" collides with reserved bundle metadata filename`,
        );
      }
      if (!referencedLayerFiles.has(asset.file)) {
        throw new Error(
          `submission_surplus_look_asset: look.assets declares unreferenced asset "${asset.file}" not used by any look layer`,
        );
      }

      // Layout-specific asset location (P2-1): MANIFEST layout uses assets/<file> ONLY; flat layout uses <file> ONLY.
      const assetRelPath = isManifestLayout ? `assets/${asset.file}` : asset.file;
      const assetSnap = discoveredFiles.get(assetRelPath);
      if (!assetSnap) {
        throw new Error(`submission_asset_missing: declared look asset "${assetRelPath}" is missing from submission bundle`);
      }
      if (assetSnap.byteLength !== asset.bytes || assetSnap.sha256 !== asset.sha256) {
        throw new Error(
          `submission_asset_hash_mismatch: "${assetRelPath}" recomputed (${assetSnap.sha256}, ${assetSnap.byteLength}B) != declared (${asset.sha256}, ${asset.bytes}B)`,
        );
      }
      // Cross-check against conformance-report.json files[] when referenced under atum/look/<file> (manifest layout) or <file> (flat layout)
      const expectedReportAssetPath = isManifestLayout ? `atum/look/${asset.file}` : asset.file;
      const repFile = reportFileByPath.get(expectedReportAssetPath);
      if (repFile && (repFile.sha256 !== assetSnap.sha256 || repFile.bytes !== assetSnap.byteLength)) {
        throw new Error(
          `submission_asset_hash_mismatch: conformance-report.json "${expectedReportAssetPath}" disagrees with "${assetRelPath}" on disk`,
        );
      }

      assetsMap[asset.file] = inspectLookAssetForValidation(assetSnap.bytes, assetRelPath);
      allowedFiles.add(assetRelPath);
      lookAssetFiles.add(asset.file);
      lookAssets.push({
        file: asset.file,
        path: assetRelPath,
        sha256: assetSnap.sha256,
        bytes: assetSnap.byteLength,
      });
    }

    const lookValidation = validateLookPackSubmission(parsedSubmission.look.submission, { assets: assetsMap });
    if (!lookValidation.success) {
      const blocking = lookValidation.problems.filter(
        (problem) =>
          !(problem.reason === "contrast_ground" && problem.detail === "a rendered worst-pixel sample is required"),
      );
      if (blocking.length > 0) {
        const detail = blocking.map((p) => `${p.reason} at ${p.path || "(root)"}: ${p.detail ?? "failed"}`).join("; ");
        throw new Error(`submission_look_invalid: ${detail}`);
      }
    }
  }

  // 7. Recompute EVERY input file hash recorded in conformance-report.json files[] from the single byte snapshot (P1-2, P2-1, P2-2).
  //    NEVER skip missing files — every file listed in conformance-report.json MUST exist in <dir> and match its claimed hash.
  for (const fileEntry of parsedReport.files) {
    const relPath = fileEntry.path;
    if (isManifestLayout) {
      if (
        !relPath.startsWith("atum/")
        || relPath === "atum/conformance-report.json"
        || relPath === "atum/submission"
        || relPath.startsWith("atum/submission/")
      ) {
        throw new Error(
          `submission_unexpected_file: conformance-report.json file "${relPath}" is outside allowed atum/* input inventory for MANIFEST layout`,
        );
      }
    } else if (relPath !== "submission.json" && !lookAssetFiles.has(relPath)) {
      throw new Error(
        `submission_unexpected_file: conformance-report.json file "${relPath}" is outside allowed flat layout inventory`,
      );
    }

    const fileSnap = discoveredFiles.get(relPath);
    if (!fileSnap) {
      throw new Error(
        `submission_file_missing: file "${relPath}" listed in conformance-report.json is missing from submission bundle`,
      );
    }
    if (fileSnap.byteLength !== fileEntry.bytes || fileSnap.sha256 !== fileEntry.sha256) {
      throw new Error(
        `submission_file_hash_mismatch: "${relPath}" recomputed (${fileSnap.sha256}, ${fileSnap.byteLength}B) != conformance-report.json (${fileEntry.sha256}, ${fileEntry.bytes}B)`,
      );
    }
    allowedFiles.add(relPath);
  }

  // Without MANIFEST.json, require conformance-report.json files[] to explicitly bind raw submission.json bytes
  if (!isManifestLayout) {
    const subReportEntry = reportFileByPath.get("submission.json");
    if (!subReportEntry || subReportEntry.sha256 !== submissionFileSha256 || subReportEntry.bytes !== submissionFileBytes) {
      throw new Error(
        "submission_manifest_missing: MANIFEST.json is absent and conformance-report.json does not bind submission.json raw bytes",
      );
    }
  }

  // 8. Refuse ANY unexpected/unreferenced file or unexpected directory inside <dir>
  for (const relPath of discoveredFiles.keys()) {
    if (!allowedFiles.has(relPath)) {
      throw new Error(`submission_unexpected_file: unexpected or unreferenced file "${relPath}" in submission bundle`);
    }
  }
  const allowedDirs = new Set();
  for (const filePath of allowedFiles) {
    const parts = filePath.split("/");
    for (let i = 1; i < parts.length; i += 1) {
      allowedDirs.add(parts.slice(0, i).join("/"));
    }
  }
  for (const dirPath of discoveredDirs) {
    if (!allowedDirs.has(dirPath)) {
      throw new Error(`submission_unexpected_directory: unexpected directory "${dirPath}" in submission bundle`);
    }
  }

  const bundleFileDigests = new Set();
  for (const snap of discoveredFiles.values()) {
    bundleFileDigests.add(snap.sha256);
  }

  return {
    bundleDir,
    bundleRealDir,
    submission: parsedSubmission,
    submissionDigest: computedSubmissionDigest,
    submissionFileSha256,
    report: parsedReport,
    reportFileSha256,
    reportCanonicalSha256,
    manifest,
    lookAssets,
    bundleFileDigests,
    localPlatformVectors,
  };
}

/**
 * Merge ONLY app-proposed fields from a verified `atum.app-submission/1` bundle into
 * the operator-reviewed registration entry (§4.2, Slice P1c).
 *
 * `declared_origin` is compare-only against `currentRegistration.surface.web_origin`
 * and is NEVER adopted. Every operator-owned field stays untouched.
 */
export function mergeSubmissionIntoRegistration(currentRegistration, verifiedBundle) {
  if (!verifiedBundle?.submission) {
    throw new Error("submission_invalid: verified submission bundle is required");
  }
  const parsedSubmission = AppSubmissionSchema.parse(verifiedBundle.submission);
  if (!currentRegistration?.surface?.web_origin) {
    throw new Error("submission_missing_reviewed_origin: current registration has no operator-reviewed surface.web_origin");
  }
  const reviewedOrigin = currentRegistration.surface.web_origin;

  if (parsedSubmission.declared_origin !== reviewedOrigin) {
    throw new Error(
      `submission_declared_origin_mismatch: submission declared_origin (${parsedSubmission.declared_origin}) does not match operator-reviewed surface.web_origin (${reviewedOrigin})`,
    );
  }

  const effectiveManage = parsedSubmission.manage
    ? {
        ...(parsedSubmission.manage.account_route_id !== undefined
          ? { account_route_id: parsedSubmission.manage.account_route_id }
          : {}),
        ...(parsedSubmission.manage.settings_route_id !== undefined
          ? { settings_route_id: parsedSubmission.manage.settings_route_id }
          : {}),
      }
    : parsedSubmission.surface.manage;

  const nextSurface = {
    web_origin: reviewedOrigin,
    ...parsedSubmission.surface,
    ...(effectiveManage !== undefined ? { manage: effectiveManage } : {}),
  };

  let nextPresentation = currentRegistration.presentation ? { ...currentRegistration.presentation } : undefined;
  if (parsedSubmission.about !== undefined) {
    nextPresentation = {
      ...(nextPresentation ?? {}),
      about: parsedSubmission.about,
    };
  } else if (nextPresentation && Object.hasOwn(nextPresentation, "about")) {
    delete nextPresentation.about;
    if (Object.keys(nextPresentation).length === 0) {
      nextPresentation = undefined;
    }
  }

  const candidate = {
    ...currentRegistration,
    surface: nextSurface,
  };
  if (nextPresentation !== undefined) {
    candidate.presentation = nextPresentation;
  } else {
    delete candidate.presentation;
  }

  const parsed = AppRegistrationSchema.parse(candidate);
  const glyphIssues = appRegistrationGlyphIssues(parsed);
  if (glyphIssues.length > 0) {
    throw new Error(`surface_glyph_invalid: ${glyphIssues.join("; ")}`);
  }

  return {
    registration: parsed,
    digest: appRegistrationDigest(parsed),
    launch: parsedSubmission.launch ?? null,
    panel: parsedSubmission.panel ?? null,
    look: parsedSubmission.look ?? null,
  };
}

function assertClosedObjectKeys(obj, allowedKeys, contextLabel) {
  if (!isPlainObject(obj)) {
    throw new Error(`evidence_attestation_invalid: ${contextLabel} must be a JSON object`);
  }
  for (const key of Object.keys(obj)) {
    if (!allowedKeys.has(key)) {
      throw new Error(`evidence_attestation_invalid: unexpected key "${key}" in ${contextLabel}`);
    }
  }
}

function validateConformanceEvidenceDocument(doc, verifiedBundle, localPlatformVectors) {
  assertClosedObjectKeys(doc, ALLOWED_CONFORMANCE_EVIDENCE_KEYS, "atum.app-conformance-evidence/1");

  if (typeof doc.generated_at !== "string" || !Number.isFinite(Date.parse(doc.generated_at))) {
    throw new Error("evidence_attestation_invalid: generated_at must be a valid ISO timestamp");
  }
  if (
    typeof doc.deployed_revision !== "string"
    || doc.deployed_revision.length === 0
    || doc.deployed_revision.trim() !== doc.deployed_revision
    || /[\s\x00-\x1f\x7f]/u.test(doc.deployed_revision)
  ) {
    throw new Error("evidence_attestation_invalid: deployed_revision must be a non-empty revision string without whitespace");
  }
  const deployedRev = doc.deployed_revision;
  let deployedGitCommit = null;
  if (deployedRev.startsWith("git:")) {
    const gitSuffix = deployedRev.slice("git:".length);
    if (!GIT_COMMIT_HEX_RE.test(gitSuffix)) {
      throw new Error("evidence_attestation_invalid: git: deployed_revision must carry a 7..64-hex commit SHA");
    }
    deployedGitCommit = gitSuffix;
  } else if (deployedRev.startsWith("sha256:")) {
    const shaSuffix = deployedRev.slice("sha256:".length);
    if (!SHA256_RE.test(shaSuffix)) {
      throw new Error("evidence_attestation_invalid: sha256: deployed_revision must carry a 64-hex digest");
    }
  } else if (GIT_COMMIT_HEX_RE.test(deployedRev)) {
    deployedGitCommit = deployedRev;
  } else {
    throw new Error(
      "evidence_attestation_invalid: deployed_revision must be git:<7..64-hex>, sha256:<64-hex>, or a 7..64-hex commit SHA",
    );
  }
  const reportCommit = verifiedBundle?.report?.app_revision?.commit;
  if (deployedGitCommit !== null && typeof reportCommit === "string" && deployedGitCommit !== reportCommit) {
    throw new Error(
      `evidence_attestation_invalid: git deployed_revision (${deployedGitCommit}) does not match submission app_revision.commit (${reportCommit})`,
    );
  }
  if (typeof doc.submission_digest !== "string" || !SHA256_RE.test(doc.submission_digest) || doc.submission_digest !== verifiedBundle.submissionDigest) {
    throw new Error(
      `evidence_submission_digest_mismatch: attested evidence submission_digest (${String(doc.submission_digest)}) does not match imported submission (${verifiedBundle.submissionDigest})`,
    );
  }

  // live_target
  assertClosedObjectKeys(doc.live_target, ALLOWED_EVIDENCE_LIVE_TARGET_KEYS, "live_target");
  if (typeof doc.live_target.url !== "string" || doc.live_target.url.trim().length === 0) {
    throw new Error("evidence_attestation_invalid: live_target.url must be a non-empty URL");
  }
  let parsedTargetUrl;
  try {
    parsedTargetUrl = new URL(doc.live_target.url);
  } catch {
    throw new Error("evidence_attestation_invalid: live_target.url is malformed");
  }
  if (parsedTargetUrl.protocol !== "https:" && parsedTargetUrl.protocol !== "http:") {
    throw new Error("evidence_attestation_invalid: live_target.url must use http:// or https://");
  }
  if (
    typeof doc.live_target.verified_revision !== "string"
    || doc.live_target.verified_revision !== deployedRev
  ) {
    throw new Error(
      "evidence_attestation_invalid: live_target.verified_revision must be a string matching deployed_revision",
    );
  }
  assertClosedObjectKeys(
    doc.live_target.mock_interactions,
    ALLOWED_EVIDENCE_MOCK_INTERACTIONS_KEYS,
    "live_target.mock_interactions",
  );
  for (const field of ["launch_redeems", "launch_authorizes", "webhook_replies"]) {
    const val = doc.live_target.mock_interactions[field];
    if (!Number.isInteger(val) || val <= 0) {
      throw new Error(`evidence_attestation_invalid: live_target.mock_interactions.${field} must be a positive integer`);
    }
  }

  // runner + devkit
  assertClosedObjectKeys(doc.runner, ALLOWED_EVIDENCE_RUNNER_KEYS, "runner");
  if (typeof doc.runner.identity !== "string" || doc.runner.identity.trim().length === 0) {
    throw new Error("evidence_attestation_invalid: runner.identity must be a non-empty string");
  }
  if (typeof doc.runner.node_version !== "string" || doc.runner.node_version.trim().length === 0) {
    throw new Error("evidence_attestation_invalid: runner.node_version must be a non-empty string");
  }
  assertClosedObjectKeys(doc.runner.devkit, ALLOWED_EVIDENCE_DEVKIT_KEYS, "runner.devkit");
  if (typeof doc.runner.devkit.name !== "string" || doc.runner.devkit.name.trim().length === 0) {
    throw new Error("evidence_attestation_invalid: runner.devkit.name must be a non-empty string");
  }
  if (typeof doc.runner.devkit.version !== "string" || !SEMVER_RE.test(doc.runner.devkit.version)) {
    throw new Error("evidence_attestation_invalid: runner.devkit.version must be a valid semver string");
  }
  if (typeof doc.runner.devkit.integrity !== "string" || !SRI_SHA512_RE.test(doc.runner.devkit.integrity)) {
    throw new Error("evidence_attestation_invalid: runner.devkit.integrity must be a valid sha512 SRI digest");
  }

  // protocol
  assertClosedObjectKeys(doc.protocol, ALLOWED_EVIDENCE_PROTOCOL_KEYS, "protocol");
  if (doc.protocol.name !== "@atum-platform/app-protocol") {
    throw new Error(`evidence_attestation_invalid: protocol.name must be "@atum-platform/app-protocol"`);
  }
  if (typeof doc.protocol.version !== "string" || !SEMVER_RE.test(doc.protocol.version)) {
    throw new Error("evidence_attestation_invalid: protocol.version must be a valid semver string");
  }
  if (!PROTOCOL_MODES.has(doc.protocol.mode)) {
    throw new Error("evidence_attestation_invalid: protocol.mode must be release, local-pack, or registry");
  }
  if (typeof doc.protocol.integrity !== "string" || !SRI_SHA512_RE.test(doc.protocol.integrity)) {
    throw new Error("evidence_attestation_invalid: protocol.integrity must be a valid sha512 SRI digest");
  }
  if (
    doc.protocol.tar_sha256 !== undefined
    && (typeof doc.protocol.tar_sha256 !== "string" || !SHA256_RE.test(doc.protocol.tar_sha256))
  ) {
    throw new Error("evidence_attestation_invalid: protocol.tar_sha256 must be a valid 64-hex SHA-256 string");
  }
  if (doc.protocol.trusted_external !== true) {
    throw new Error("evidence_attestation_invalid: protocol.trusted_external must be true");
  }
  if (typeof doc.protocol.installed_tree_sha256 !== "string" || !SHA256_RE.test(doc.protocol.installed_tree_sha256)) {
    throw new Error("evidence_attestation_invalid: protocol.installed_tree_sha256 must be a valid 64-hex SHA-256 string");
  }

  // files
  if (!Array.isArray(doc.files) || doc.files.length === 0 || doc.files.length > 128) {
    throw new Error("evidence_attestation_invalid: files must be a non-empty array (1..128 entries)");
  }
  const seenFilePaths = new Set();
  for (const fileEntry of doc.files) {
    assertClosedObjectKeys(fileEntry, ALLOWED_EVIDENCE_FILE_ENTRY_KEYS, "files[] entry");
    assertSafeRelativeBundlePath(fileEntry.path, "attested evidence files[].path");
    if (seenFilePaths.has(fileEntry.path)) {
      throw new Error(`evidence_attestation_invalid: duplicate file path "${fileEntry.path}" in files[]`);
    }
    seenFilePaths.add(fileEntry.path);
    if (
      typeof fileEntry.sha256 !== "string"
      || !SHA256_RE.test(fileEntry.sha256)
      || !Number.isInteger(fileEntry.bytes)
      || fileEntry.bytes < 0
    ) {
      throw new Error(`evidence_attestation_invalid: invalid sha256/bytes for "${fileEntry.path}" in files[]`);
    }
  }
  assertNoPortablePathCollisions([...seenFilePaths], "attested evidence files[]");

  // vectors (strictly verified against local platform vector files on disk)
  verifyVectorsAgainstLocalPlatform(
    doc.vectors,
    doc.protocol.version,
    localPlatformVectors,
    "attested conformance evidence",
  );

  // checks (zero duplicates, zero fail/unavailable/unknown, EVERY required L2 check ID MUST be "pass")
  if (!Array.isArray(doc.checks) || doc.checks.length === 0 || doc.checks.length > 64) {
    throw new Error("evidence_check_failed: checks must be a non-empty array (1..64 entries)");
  }
  const seenCheckIds = new Map();
  for (const check of doc.checks) {
    assertClosedObjectKeys(check, ALLOWED_EVIDENCE_CHECK_KEYS, "checks[] entry");
    if (typeof check.id !== "string" || !CHECK_ID_RE.test(check.id)) {
      throw new Error(`evidence_check_failed: invalid check id "${String(check.id)}"`);
    }
    if (seenCheckIds.has(check.id)) {
      throw new Error(`evidence_check_failed: duplicate check id "${check.id}" in attested evidence`);
    }
    if (check.status !== "pass" && check.status !== "platform_side") {
      throw new Error(`evidence_check_failed: attested evidence check ${check.id} has disallowed status "${String(check.status)}"`);
    }
    if (check.detail !== undefined && (typeof check.detail !== "string" || check.detail.length === 0 || check.detail.length > 512)) {
      throw new Error(`evidence_attestation_invalid: check ${check.id} detail must be a non-empty string <= 512 chars`);
    }
    seenCheckIds.set(check.id, check);
  }
  for (const requiredId of REQUIRED_SUBMISSION_PASS_CHECK_IDS) {
    const entry = seenCheckIds.get(requiredId);
    if (!entry || entry.status !== "pass") {
      throw new Error(
        `evidence_check_failed: required L2 check ${requiredId} is missing or not "pass" (got "${String(entry?.status ?? "missing")}")`,
      );
    }
  }
}

function collectForbiddenSubmissionEvidenceDigests(verifiedBundle) {
  const forbidden = new Set([
    verifiedBundle.reportFileSha256,
    verifiedBundle.reportCanonicalSha256,
    verifiedBundle.submissionDigest,
    verifiedBundle.submissionFileSha256,
  ]);
  if (verifiedBundle.bundleFileDigests) {
    for (const digest of verifiedBundle.bundleFileDigests) {
      forbidden.add(digest);
    }
  }
  return forbidden;
}

function assertOutgoingEvidenceNotFromBundle(verifiedBundle, outgoingEvidenceDigest) {
  if (!verifiedBundle || typeof outgoingEvidenceDigest !== "string" || outgoingEvidenceDigest.length === 0) {
    return;
  }
  const forbidden = collectForbiddenSubmissionEvidenceDigests(verifiedBundle);
  if (forbidden.has(outgoingEvidenceDigest)) {
    throw new Error(
      "evidence_boundary_violation: outgoing conformance_evidence_digest matches a submission conformance report or bundle file digest (§4.2/§4.6)",
    );
  }
}

/**
 * Enforce the §4.2 / §4.6 evidence boundary on `--submission` imports (P1-1):
 *   - `--evidence-record` MUST be an existing regular non-symlink file outside `<dir>`.
 *   - Hash its exact raw bytes ONCE: when `--provider-changed` (or whenever `--evidence-sha`
 *     is supplied), `--evidence-sha` MUST strictly equal `sha256(recordBytes)`.
 *   - In `--provider-unchanged` mode, verify the record exists and is NOT a conformance report
 *     or copied from `<dir>`, and refuse if the carried outgoing `conformance_evidence_digest`
 *     matches the report's raw/canonical SHA-256 or any submission bundle file digest.
 *   - Fail closed on malformed JSON; never fall through as an untyped legacy record.
 *   - For `atum.app-conformance-evidence/1`, validate the complete S2 attestation contract.
 */
export function assertSubmissionEvidenceBoundary({
  verifiedBundle,
  evidenceRecord,
  evidenceSha = null,
  evidenceShaProvided = undefined,
  providerUnchanged = false,
  providerChanged = false,
  outgoingEvidenceDigest = null,
  repoRoot = REPO_ROOT,
  vectorManifestPath = DEFAULT_VECTOR_MANIFEST_PATH,
  protocolPackageJsonPath = DEFAULT_PROTOCOL_PACKAGE_JSON_PATH,
}) {
  if (!verifiedBundle) return true;

  if (providerUnchanged && providerChanged) {
    throw new Error("provider_build_conflict: cannot pass both --provider-unchanged and --provider-changed");
  }

  const forbiddenDigests = collectForbiddenSubmissionEvidenceDigests(verifiedBundle);
  const hasEvidenceSha = evidenceShaProvided === true || evidenceSha !== null;

  if (hasEvidenceSha) {
    if (providerUnchanged) {
      throw new Error("provider_build_conflict: --evidence-sha cannot be used with --provider-unchanged");
    }
    if (typeof evidenceSha !== "string" || !SHA256_RE.test(evidenceSha)) {
      throw new Error("evidence_sha_invalid: --evidence-sha must be a 64-hex SHA-256 string");
    }
    if (forbiddenDigests.has(evidenceSha)) {
      throw new Error(
        "evidence_boundary_violation: conformance report or submission digest cannot be used as conformance_evidence_digest (§4.2/§4.6)",
      );
    }
  }

  if (providerUnchanged) {
    assertOutgoingEvidenceNotFromBundle(verifiedBundle, outgoingEvidenceDigest);
  }

  if (typeof evidenceRecord !== "string" || evidenceRecord.trim().length === 0) {
    throw new Error(
      "evidence_record_required: --evidence-record must point to an existing regular file outside the submission directory",
    );
  }
  if (evidenceRecord.includes("\0") || /[\x00-\x1f\x7f]/u.test(evidenceRecord)) {
    throw new Error("evidence_boundary_violation: --evidence-record contains NUL or control characters");
  }
  const rawSegments = evidenceRecord.replaceAll("\\", "/").split("/");
  if (rawSegments.includes("..")) {
    throw new Error("evidence_boundary_violation: --evidence-record must not contain parent-directory traversal");
  }

  const resolvedEvidencePath = isAbsolute(evidenceRecord)
    ? resolve(evidenceRecord)
    : resolve(repoRoot, evidenceRecord);

  if (
    isPathInsideDir(resolvedEvidencePath, verifiedBundle.bundleDir)
    || isPathInsideDir(resolvedEvidencePath, verifiedBundle.bundleRealDir)
  ) {
    throw new Error(
      `evidence_boundary_violation: --evidence-record ("${evidenceRecord}") must not point inside submission directory "${verifiedBundle.bundleDir}"`,
    );
  }

  assertNoSymlinksInPathChain(resolvedEvidencePath, {
    symlinkErrorPrefix: "evidence_boundary_violation",
    missingErrorPrefix: "evidence_record_missing",
    nonDirErrorPrefix: "evidence_record_non_regular",
    label: "--evidence-record",
  });

  const evidenceSnap = readRegularFileNoFollow(resolvedEvidencePath, null, evidenceRecord, {
    symlinkErrorPrefix: "evidence_boundary_violation",
    missingErrorPrefix: "evidence_record_missing",
    nonRegularErrorPrefix: "evidence_record_non_regular",
    unreadableErrorPrefix: "evidence_record_unreadable",
  });

  if (isPathInsideDir(evidenceSnap.realPath, verifiedBundle.bundleRealDir)) {
    throw new Error(
      `evidence_boundary_violation: --evidence-record ("${evidenceRecord}") resolves inside submission directory "${verifiedBundle.bundleDir}"`,
    );
  }

  if (forbiddenDigests.has(evidenceSnap.sha256)) {
    throw new Error(
      "evidence_boundary_violation: --evidence-record file matches submission conformance-report.json or bundle artifact digest (§4.2/§4.6)",
    );
  }

  const isJsonExt = resolvedEvidencePath.toLowerCase().endsWith(".json");
  const trimmed = evidenceSnap.bytes.toString("utf8").replace(/^\uFEFF/u, "").trimStart();
  const looksLikeJson = isJsonExt || trimmed.startsWith("{") || trimmed.startsWith("[");

  if (looksLikeJson) {
    let parsedDoc;
    try {
      parsedDoc = JSON.parse(trimmed);
    } catch (error) {
      throw new Error(
        `evidence_record_invalid_json: --evidence-record is malformed JSON (${error instanceof Error ? error.message : String(error)})`,
      );
    }
    if (!isPlainObject(parsedDoc)) {
      throw new Error("evidence_record_invalid_json: JSON --evidence-record must be a JSON object");
    }
    if (
      parsedDoc.profile === APP_CONFORMANCE_REPORT_PROFILE
      || parsedDoc.profile === APP_SUBMISSION_PROFILE
      || parsedDoc.profile === SUBMISSION_BUNDLE_MANIFEST_PROFILE
    ) {
      throw new Error(
        `evidence_boundary_violation: --evidence-record must not be an app submission or conformance report (${String(parsedDoc.profile)})`,
      );
    }
    const canonicalDocSha = sha256Hex(Buffer.from(lookPackCanonicalJson(parsedDoc), "utf8"));
    if (canonicalDocSha === verifiedBundle.reportCanonicalSha256) {
      throw new Error(
        "evidence_boundary_violation: --evidence-record matches submission conformance-report.json (§4.2/§4.6)",
      );
    }
    if (parsedDoc.profile === CONFORMANCE_EVIDENCE_PROFILE) {
      const localPlatformVectors =
        verifiedBundle.localPlatformVectors
        ?? loadAndVerifyLocalPlatformVectors({ vectorManifestPath, protocolPackageJsonPath });
      validateConformanceEvidenceDocument(parsedDoc, verifiedBundle, localPlatformVectors);
    } else if (
      typeof parsedDoc.profile === "string"
      && parsedDoc.profile.startsWith("atum.app-conformance-evidence/")
    ) {
      throw new Error(
        `evidence_attestation_invalid: unsupported conformance evidence profile "${parsedDoc.profile}"`,
      );
    }
  }

  if (!providerUnchanged) {
    if (typeof evidenceSha !== "string" || !SHA256_RE.test(evidenceSha)) {
      throw new Error(
        `evidence_digest_mismatch: --evidence-sha is required and must be a valid 64-hex SHA-256 matching --evidence-record (${evidenceSnap.sha256})`,
      );
    }
    if (evidenceSha !== evidenceSnap.sha256) {
      throw new Error(
        `evidence_digest_mismatch: --evidence-sha (${evidenceSha}) does not match exact SHA-256 of --evidence-record (${evidenceSnap.sha256})`,
      );
    }
  }

  return true;
}

/**
 * Default launch `session_route_ids` (§3.6 step 4).
 */
export function defaultSessionRouteIds(registration, purchaseRouteId = null) {
  const surface = registration.surface;
  if (!surface) return [];
  const seen = new Set();
  const ordered = [];
  const add = (id) => {
    if (typeof id === "string" && id.length > 0 && !seen.has(id)) {
      seen.add(id);
      ordered.push(id);
    }
  };
  for (const item of [...surface.panel_menu, ...surface.composer_actions]) {
    add(item.id);
  }
  for (const item of [...surface.panel_menu, ...surface.composer_actions]) {
    if (item.ios_route) add(item.ios_route.id);
  }
  if (purchaseRouteId && seen.has(purchaseRouteId)) {
    add(purchaseRouteId);
  }
  return ordered;
}

function validateBotActivation({ grants, open, credentials, expected }) {
  if (grants?.bot_state !== "paused" || grants.launch_policy !== "disabled" || grants.eligibility?.enabled !== false
    || grants.roster?.state !== "coming_soon" || grants.roster.default !== false) {
    throw new Error("refused:first_activation_must_be_closed");
  }
  if (!isPlainObject(open) || !["active", "acceptance"].includes(open.bot_state)
    || !LAUNCH_POLICIES.has(open.launch_policy) || !isPlainObject(open.eligibility)
    || typeof open.eligibility.enabled !== "boolean" || typeof open.eligibility.cohort_gated !== "boolean"
    || (!open.eligibility.enabled && open.launch_policy !== "disabled")
    || typeof open.eligibility.reason !== "string" || !open.eligibility.reason.trim() || open.eligibility.reason.length > 200
    || !ROSTER_STATES.has(open.roster?.state) || typeof open.roster.default !== "boolean") {
    throw new Error("refused:open_grants_required");
  }
  assertClosedObjectKeys(open, new Set(["bot_state", "launch_policy", "eligibility", "roster"]), "open");
  assertClosedObjectKeys(open.roster, new Set(["state", "default"]), "open.roster");
  assertClosedObjectKeys(open.eligibility, new Set(["enabled", "cohort_gated", "reason"]), "open.eligibility");
  const exact = (direction, scope, id) => credentials.some(c => c?.direction === direction
    && UUID_RE.test(c.id) && (!id || c.id === id) && Array.isArray(c.scopes) && c.scopes.length === 1 && c.scopes[0] === scope);
  if (!Array.isArray(credentials) || (expected?.lifecycle === null ? credentials.length !== 0
    : !expected?.lifecycle?.credential_id || credentials.length !== 2 || credentials[0]?.id === credentials[1]?.id
      || !exact("platform_to_app", "lifecycle.deliver", expected.lifecycle.credential_id)
      || !exact("app_to_platform", "identity.claim.create"))) {
    throw new Error("refused:credential_inventory");
  }
}

/**
 * Assert internal plan digest & identifier equality so the Shell proof and SQL
 * body can NEVER attest or write different digests (P1-1).
 */
export function assertPlanDigestEquality(plan, candidateDigest = null) {
  if (!isPlainObject(plan) || plan.profile !== PLAN_PROFILE || (plan.kind !== "successor" && plan.kind !== "first")) {
    throw new Error("plan_invalid: unsupported plan profile or kind");
  }
  const succHeaderDigest = plan.successor?.manifest_digest;
  const succExpectedDigest = plan.expected?.version?.manifest_digest;
  if (!SHA256_RE.test(String(succHeaderDigest ?? "")) || !SHA256_RE.test(String(succExpectedDigest ?? ""))) {
    throw new Error("plan_digest_mismatch: missing or malformed successor manifest_digest");
  }
  if (succHeaderDigest !== succExpectedDigest) {
    throw new Error(
      `plan_digest_mismatch: plan.successor.manifest_digest (${succHeaderDigest}) disagrees with plan.expected.version.manifest_digest (${succExpectedDigest})`,
    );
  }
  if (candidateDigest !== null && candidateDigest !== succHeaderDigest) {
    throw new Error(
      `plan_digest_mismatch: candidate manifest_digest (${candidateDigest}) disagrees with plan.successor.manifest_digest (${succHeaderDigest})`,
    );
  }

  if (plan.successor?.version_id !== plan.expected?.version?.id) {
    throw new Error("plan_digest_mismatch: plan.successor.version_id disagrees with plan.expected.version.id");
  }
  if (plan.successor?.label !== plan.expected?.version?.version) {
    throw new Error("plan_digest_mismatch: plan.successor.label disagrees with plan.expected.version.version");
  }

  if (plan.kind === "first") {
    if (plan.outgoing !== undefined) {
      throw new Error("plan_invalid: kind=first plan must not contain outgoing section");
    }
    if (!UUID_RE.test(String(plan.source_draft?.id ?? "")) || plan.source_draft.id === plan.successor.version_id) {
      throw new Error("plan_invalid: kind=first plan requires a distinct source_draft.id UUID");
    }
    if (
      !SHA256_RE.test(String(plan.evidence?.config_digest ?? ""))
      || !SHA256_RE.test(String(plan.evidence?.evidence_digest ?? ""))
      || plan.evidence.config_digest !== plan.expected?.version?.config_digest
      || plan.evidence.evidence_digest !== plan.expected?.version?.conformance_evidence_digest
    ) {
      throw new Error("plan_digest_mismatch: kind=first evidence digests disagree with expected.version");
    }
    if (
      !isPlainObject(plan.grants)
      || !VERIFICATION_TIERS.has(plan.grants.verification_tier)
      || !isPlainObject(plan.grants.eligibility)
      || typeof plan.grants.eligibility.cohort_gated !== "boolean"
      || !isPlainObject(plan.prior)
      || !isPlainObject(plan.restored)
      || !isPlainObject(plan.bot)
      || !Array.isArray(plan.credentials)
      || (plan.credentials.length === 0 && plan.transport !== "bot_api")
    ) {
      throw new Error("plan_invalid: kind=first plan is missing required grants, credentials, bot, prior, or restored sections");
    }
    if (plan.transport === "bot_api") validateBotActivation(plan);
    return true;
  }

  const outHeaderDigest = plan.outgoing?.manifest_digest;
  const outObservedDigest = plan.observed?.outgoing?.version?.manifest_digest;
  if (!SHA256_RE.test(String(outHeaderDigest ?? "")) || !SHA256_RE.test(String(outObservedDigest ?? ""))) {
    throw new Error("plan_digest_mismatch: missing or malformed outgoing manifest_digest");
  }
  if (outHeaderDigest !== outObservedDigest) {
    throw new Error(
      `plan_digest_mismatch: plan.outgoing.manifest_digest (${outHeaderDigest}) disagrees with plan.observed.outgoing.version.manifest_digest (${outObservedDigest})`,
    );
  }
  if (plan.outgoing?.version_id !== plan.observed?.outgoing?.version?.id) {
    throw new Error("plan_digest_mismatch: plan.outgoing.version_id disagrees with plan.observed.outgoing.version.id");
  }
  return true;
}

/**
 * Validate C5 provider coverage shape (§3.3).
 */
export function validateProviderCoverageShape(provider, outgoingVersionId, successorVersionId) {
  if (!isPlainObject(provider)) {
    throw new Error("coverage_c5: provider coverage object is required");
  }
  const max = provider.prior_unlink_max;
  if (!Number.isInteger(max) || max < 0) {
    throw new Error("coverage_c5: provider.prior_unlink_max must be a non-negative integer");
  }
  if (provider.forward?.current_version_id !== successorVersionId) {
    throw new Error("coverage_c5: provider.forward.current_version_id must equal successor version_id");
  }
  if (provider.rollback?.current_version_id !== outgoingVersionId) {
    throw new Error("coverage_c5: provider.rollback.current_version_id must equal outgoing version_id");
  }
  for (const dir of ["forward", "rollback"]) {
    const cfg = provider[dir];
    if (!Array.isArray(cfg?.prior_unlink_version_ids)) {
      throw new Error(`coverage_c5: provider.${dir}.prior_unlink_version_ids must be an array`);
    }
    const list = cfg.prior_unlink_version_ids;
    if (list.length > max) {
      throw new Error(`coverage_c5: provider.${dir}.prior_unlink_version_ids length ${list.length} exceeds prior_unlink_max ${max}`);
    }
    const seen = new Set();
    for (const id of list) {
      if (typeof id !== "string" || !UUID_RE.test(id)) {
        throw new Error(`coverage_c5: provider.${dir}.prior_unlink_version_ids contains invalid UUID "${String(id)}"`);
      }
      if (id === cfg.current_version_id) {
        throw new Error(`coverage_c5: provider.${dir}.current_version_id ${id} must not appear in its own prior_unlink_version_ids`);
      }
      if (seen.has(id)) {
        throw new Error(`coverage_c5: provider.${dir}.prior_unlink_version_ids contains duplicate ${id}`);
      }
      seen.add(id);
    }
  }
}

/**
 * Resolve manage Rule 5 transport using the exact Shell `atum.app_bot_catalog` criteria
 * (`0629_app_bot_fleet.sql:161-189`, `apps/shell/src/lib/app-manifest.ts:337`):
 * requires an `app_bots` row with `matrix_user IS NOT NULL` AND a matching
 * `app_bot_devices` row for `device_generation`. An enrolled `bot_api_apps` row on
 * an unbound bot or one lacking its device generation fails closed (`"unknown"`). (P1-3)
 */
export function resolveCatalogBotTransportMode(observedBot) {
  if (!isPlainObject(observedBot) || observedBot.exists !== true) {
    return "unknown";
  }
  if (
    observedBot.catalog_eligible !== true
    || observedBot.matrix_bound === false
    || observedBot.device_generation_present === false
  ) {
    return "unknown";
  }
  const mode = observedBot.catalog_transport_mode ?? observedBot.transport_mode;
  return mode === "bot_api" || mode === "legacy_turn" ? mode : "unknown";
}

/**
 * Validate §3.5 plan-time declaration rules using the pure helpers extracted
 * from `apps/shell/src/lib/app-manifest.ts`.
 */
export function validateDeclarationsForPlan({
  registration,
  observed,
  panelStatus,
  expectedLaunch,
  expectedPanel,
  noPanel = false,
}) {
  // 1. Panel continuity table (§3.5)
  const currentPanelStatus = panelStatus?.status ?? "none";
  if (noPanel) {
    if (currentPanelStatus !== "none" && currentPanelStatus !== "staged_only") {
      throw new Error(
        `panel_loss: --no-panel refused because outgoing panel_status is "${currentPanelStatus}" (only "none" or "staged_only" may omit a panel)`,
      );
    }
  } else if (expectedPanel === null) {
    if (currentPanelStatus === "MISSING_APP_PANEL" || currentPanelStatus === "rolled_back_to_panelless_version") {
      throw new Error(
        `panel_loss: app panel_status is "${currentPanelStatus}"; an activated version had a panel, so the successor must declare --panel <file>`,
      );
    }
  }

  // 2. Launch state & profile rules (§3.5)
  if (!isPlainObject(expectedLaunch) || !["absent", "disabled", "enabled"].includes(expectedLaunch.state)) {
    throw new Error("launch_invalid: expected.launch.state must be absent, disabled, or enabled");
  }
  const hasLaunch = expectedLaunch.state !== "absent";
  const sessionRouteIds = hasLaunch ? (expectedLaunch.session_route_ids ?? []) : [];
  if (hasLaunch) {
    if (!registration.surface) {
      throw new Error("launch_invalid: launch declaration requires a non-null registration.surface");
    }
    if (expectedLaunch.profile !== "atum.app-launch/1" && expectedLaunch.profile !== "atum.app-launch/2") {
      throw new Error(`launch_invalid: unsupported launch profile "${String(expectedLaunch.profile)}"`);
    }
    if (typeof expectedLaunch.path !== "string" || !expectedLaunch.path.startsWith("/")) {
      throw new Error("launch_invalid: launch path must be a non-empty path starting with /");
    }
    if (!Array.isArray(sessionRouteIds) || sessionRouteIds.length === 0) {
      throw new Error("launch_invalid: launch session_route_ids must be a non-empty array");
    }
    if (expectedLaunch.profile === "atum.app-launch/2") {
      if (expectedLaunch.audience !== registration.surface.web_origin) {
        throw new Error(
          `launch_v2_audience_mismatch: v2 launch audience (${String(expectedLaunch.audience)}) must equal reviewed surface.web_origin (${registration.surface.web_origin})`,
        );
      }
      if (typeof expectedLaunch.embed !== "boolean") {
        throw new Error("launch_invalid: v2 launch embed must be a boolean");
      }
    } else {
      if (expectedLaunch.audience !== null || expectedLaunch.embed !== null) {
        throw new Error("launch_invalid: v1 launch must have null audience and null embed");
      }
    }
  }

  if (!registration.surface) {
    if (expectedPanel !== null) {
      throw new Error("panel_invalid: cannot declare an app panel on a surface-less registration");
    }
    return;
  }

  const openRouteId = observed?.bot?.exists ? (observed.bot.open_route ?? null) : null;
  const purchaseRouteId = observed?.bot?.exists ? (observed.bot.purchase_route ?? null) : null;

  // 3. Project routes (desktop + iOS reviewed) via extracted Shell helpers
  const desktopProjection = projectSurfaceRoutes({
    panelMenu: registration.surface.panel_menu,
    composerActions: registration.surface.composer_actions,
    iosNonCommerceRouteIds: registration.surface.ios_non_commerce_route_ids,
    sessionRouteIds,
    reviewedRoutes: false,
    purchaseRouteId,
    isCommerceRoute: isIosCommerceRoute,
  });
  if (!desktopProjection.ok) {
    throw new Error(`surface_projection_failed: desktop projection failed (${desktopProjection.stage})`);
  }

  const hasIosReviewedSet = Array.isArray(registration.surface.ios_non_commerce_route_ids);
  const iosProjection = hasIosReviewedSet
    ? projectSurfaceRoutes({
        panelMenu: registration.surface.panel_menu,
        composerActions: registration.surface.composer_actions,
        iosNonCommerceRouteIds: registration.surface.ios_non_commerce_route_ids,
        sessionRouteIds,
        reviewedRoutes: true,
        purchaseRouteId,
        isCommerceRoute: isIosCommerceRoute,
      })
    : null;
  if (iosProjection && !iosProjection.ok) {
    throw new Error(`surface_projection_failed: iOS reviewed projection failed (${iosProjection.stage})`);
  }

  // 4. Panel validation against both desktop and reviewed iOS projections (§3.5)
  if (expectedPanel !== null) {
    const desktopPanel = projectAppPanel({
      panel: expectedPanel,
      routes: desktopProjection.routes,
      openRouteId,
    });
    if (!desktopPanel.ok) {
      const details = desktopPanel.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ");
      throw new Error(`panel_invalid_desktop: ${details}`);
    }
    if (iosProjection) {
      const iosPanel = projectAppPanel({
        panel: expectedPanel,
        routes: iosProjection.routes,
        reviewedRouteIds: iosProjection.reviewedRouteIds,
        openRouteId,
      });
      if (!iosPanel.ok) {
        const details = iosPanel.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ");
        throw new Error(`panel_invalid_ios_reviewed: ${details}`);
      }
    }
  }

  // 5. Manage role validation against Shell `app_bot_catalog` eligibility & both projections (§3.5, P1-3)
  if (registration.surface.manage) {
    const transportMode = resolveCatalogBotTransportMode(observed?.bot);
    if (transportMode === "unknown") {
      throw new Error(
        `manage_transport_unavailable: surface.manage requires a catalog-eligible bound bot with matching device generation (catalog_eligible=${String(observed?.bot?.catalog_eligible ?? false)}, matrix_bound=${String(observed?.bot?.matrix_bound ?? false)}, device_generation_present=${String(observed?.bot?.device_generation_present ?? false)}, catalog_transport_mode=${String(observed?.bot?.catalog_transport_mode ?? "none")})`,
      );
    }

    const launchEmitted = expectedLaunch.state === "enabled";
    const declarationProfile = launchEmitted ? expectedLaunch.profile : null;

    const desktopManage = projectAppManage({
      manage: registration.surface.manage,
      routes: desktopProjection.routes,
      parentVariant: desktopProjection.parentVariant,
      sessionRouteIds,
      hasLaunchDeclaration: launchEmitted,
      declarationProfile,
      openRouteId,
      iosTransport: false,
      reviewedRoutes: false,
      transportMode,
    });
    if (desktopManage.dropped.length > 0 || desktopManage.invalid || !desktopManage.appManage) {
      const reasons = desktopManage.dropped.map((d) => `${d.role} (rule ${d.rule})`).join(", ") || "invalid";
      throw new Error(`manage_role_dropped_desktop: ${reasons}`);
    }

    if (iosProjection) {
      const iosManage = projectAppManage({
        manage: registration.surface.manage,
        routes: iosProjection.routes,
        reviewedRouteIds: iosProjection.reviewedRouteIds,
        parentVariant: iosProjection.parentVariant,
        sessionRouteIds,
        hasLaunchDeclaration: launchEmitted,
        declarationProfile,
        openRouteId,
        iosTransport: true,
        reviewedRoutes: true,
        transportMode,
      });
      if (iosManage.dropped.length > 0 || iosManage.invalid || !iosManage.appManage) {
        const reasons = iosManage.dropped.map((d) => `${d.role} (rule ${d.rule})`).join(", ") || "invalid";
        throw new Error(`manage_role_dropped_ios_reviewed: ${reasons}`);
      }
    }
  }
}

/**
 * Classify transition from readback state (§3.4.2).
 */
export function classifyTransition(op, activeVersionId, outgoingVersionId, successorVersionId, successorState) {
  if (op !== "promote" && op !== "rollback") {
    throw new Error(`invalid_op: expected promote or rollback, got "${String(op)}"`);
  }
  if (activeVersionId !== outgoingVersionId && activeVersionId !== successorVersionId) {
    throw new Error(
      `refused:third_pin: active_version_id=${String(activeVersionId)} is neither outgoing=${outgoingVersionId} nor successor=${successorVersionId}`,
    );
  }
  const rowState = successorState?.row_state ?? "absent";
  const hasHistory = Boolean(successorState?.has_activation_history);
  if (rowState === "unactivated") {
    throw new Error(`refused:successor_unactivated: successor ${successorVersionId} exists with first_activated_at IS NULL`);
  }
  if (rowState === "activated" && !hasHistory) {
    throw new Error(`refused:successor_history_missing: successor ${successorVersionId} lacks version_activated trust event`);
  }

  if (op === "promote") {
    if (activeVersionId === outgoingVersionId && rowState === "absent") {
      return { transition: "promote_insert", isWrite: true };
    }
    if (activeVersionId === successorVersionId && rowState === "activated") {
      return { transition: "already_promoted", isWrite: false };
    }
    if (activeVersionId === outgoingVersionId && rowState === "activated") {
      return { transition: "promote_repin", isWrite: true };
    }
  } else {
    if (activeVersionId === successorVersionId && rowState === "activated") {
      return { transition: "rollback_repin", isWrite: true };
    }
    if (activeVersionId === outgoingVersionId && rowState === "activated") {
      return { transition: "already_rolled_back", isWrite: false };
    }
    if (activeVersionId === outgoingVersionId && rowState === "absent") {
      return { transition: "not_applied", isWrite: false };
    }
  }
  throw new Error(`refused:third_pin: unreachable state op=${op} active=${String(activeVersionId)} succ=${rowState}`);
}

/**
 * Classify first-activation transition from readback state (§3.8, F-1 through F-5).
 */
export function classifyFirstActivationTransition(op, activeVersionId, successorVersionId, successorState) {
  const normalizedOp = op === "promote" ? "activate" : op;
  if (normalizedOp !== "activate" && normalizedOp !== "rollback") {
    throw new Error(`invalid_op: expected activate, promote, or rollback for kind=first, got "${String(op)}"`);
  }
  if (activeVersionId !== null && activeVersionId !== successorVersionId) {
    throw new Error(
      `refused:third_pin: active_version_id=${String(activeVersionId)} is neither null nor successor=${successorVersionId}`,
    );
  }
  const rowState = successorState?.row_state ?? "absent";
  const hasHistory = Boolean(successorState?.has_activation_history);
  if (rowState === "unactivated") {
    throw new Error(`refused:successor_unactivated: successor ${successorVersionId} exists with first_activated_at IS NULL`);
  }
  if (rowState === "activated" && !hasHistory) {
    throw new Error(`refused:successor_history_missing: successor ${successorVersionId} lacks version_activated trust event`);
  }

  if (normalizedOp === "activate") {
    if (activeVersionId === null && rowState === "absent") {
      return { transition: "first_activate", isWrite: true };
    }
    if (activeVersionId === successorVersionId && rowState === "activated") {
      return { transition: "already_first_activated", isWrite: false };
    }
    if (activeVersionId === null && rowState === "activated") {
      return { transition: "first_reactivate", isWrite: true };
    }
  } else {
    if (activeVersionId === successorVersionId && rowState === "activated") {
      return { transition: "first_rollback", isWrite: true };
    }
    if (activeVersionId === null && rowState === "activated") {
      return { transition: "already_first_rolled_back", isWrite: false };
    }
    if (activeVersionId === null && rowState === "absent") {
      throw new Error(
        `refused:context_drift: first activation successor ${successorVersionId} does not exist; nothing to roll back`,
      );
    }
  }
  throw new Error(`refused:third_pin: unreachable first-activation state op=${normalizedOp} active=${String(activeVersionId)} succ=${rowState}`);
}

/**
 * Render the 3-part bound SQL wrapper (§3.4.4).
 */
export function renderBoundExecutionSql({ bodySql, mode, registry }) {
  if (mode !== "rollback" && mode !== "commit") {
    throw new Error(`invalid_sql_mode: expected rollback or commit, got "${String(mode)}"`);
  }
  const footerTx = mode === "rollback" ? "ROLLBACK;" : "COMMIT;";
  return [
    "BEGIN;",
    "SELECT set_config('app_promotion.plan', :'plan_json', true), set_config('app_promotion.expect', :'expect_transition', true);",
    // Registry inputs travel beside the plan as their own bound variables (Wave B, B5).
    "SELECT set_config('app_promotion.plan_sha256', :'plan_sha256', true),",
    "       set_config('app_promotion.operation_id', :'operation_id', true),",
    "       set_config('app_promotion.operator_label', :'operator_label', true),",
    "       set_config('app_promotion.approval_statement', :'approval_statement', true),",
    "       set_config('app_promotion.approval_signature', :'approval_signature', true),",
    "       set_config('app_promotion.withdrawal', :'withdrawal', true),",
    "       set_config('app_promotion.approval_current_sha256', :'approval_current_sha256', true);",
    // The record can exceed the operating system's single-argument limit.
    // Send it as hex on stdin, never as interpolated SQL or an argv entry.
    ...(registry?.reviewRecord ? ["reviewRecord", "rechecks"].map(key => {
      const bytes = key === "reviewRecord" ? registry[key] : JSON.stringify(registry[key] ?? {});
      const hex = Buffer.from(bytes).toString("hex");
      return `SELECT set_config('app_promotion.${key.toLowerCase()}',convert_from(decode('${hex}','hex'),'UTF8'),true);`;
    }) : []),
    bodySql.trimEnd(),
    "SELECT '__ATUM_PROMOTE_RESULT__=' || current_setting('app_promotion.result') AS promotion_result;",
    footerTx,
    "",
  ].join("\n");
}

/**
 * Rollback proof (a) (§3.4.4): rendered rehearsal text must end in `ROLLBACK;`
 * and contain NO `COMMIT` statement anywhere.
 */
export function verifyRehearsalTextIsRollbackOnly(renderedSql) {
  const trimmed = renderedSql.trimEnd();
  if (!trimmed.endsWith("ROLLBACK;")) {
    throw new Error("rehearsal_proof_failed: rendered SQL does not end in ROLLBACK;");
  }
  if (/\bCOMMIT\b/iu.test(renderedSql)) {
    throw new Error("rehearsal_proof_failed: rendered rehearsal SQL contains COMMIT");
  }
  return true;
}

/**
 * Validate a rehearsal receipt before any write transition (§3.4.4, P1-2).
 * Strictly requires ALL THREE of:
 *   (a) All 4 DB rollback proofs against the target DB,
 *   (b) Plan-specific local PG17 sequence (P-1 -> P-2 -> R-1 -> R-2 -> P-3) seeded from `plan.observed`,
 *   (c) Rollback-tree verification (`app-registration.mjs --check` + approvals test on the prepared revert tree).
 */
export function validateRehearsalReceipt({
  rehearsal,
  planSha256,
  bodySha256,
  op,
  transition,
  preStateFingerprint,
  outgoingDigest = null,
  planKind = "successor",
  // A successor with no bundled entry has no repository tree to roll back (Wave B, B5):
  // its rehearsal records that the tree check does not apply, and nothing else is relaxed.
  registryOnly = false,
  nowMs = Date.now(),
}) {
  if (!isPlainObject(rehearsal) || rehearsal.profile !== REHEARSAL_PROFILE) {
    throw new Error("rehearsal_invalid: missing or malformed rehearsal receipt");
  }
  if (rehearsal.plan_sha256 !== planSha256) {
    throw new Error("rehearsal_mismatch: rehearsal plan_sha256 does not match current plan");
  }
  if (rehearsal.sql_body_sha256 !== bodySha256) {
    throw new Error("rehearsal_mismatch: rehearsal sql_body_sha256 does not match current SQL body");
  }
  const normalizedOp = planKind === "first" && op === "promote" ? "activate" : op;
  const normalizedRehearsalOp = planKind === "first" && rehearsal.op === "promote" ? "activate" : rehearsal.op;
  if (normalizedRehearsalOp !== normalizedOp || rehearsal.transition !== transition) {
    throw new Error(
      `rehearsal_transition_mismatch: rehearsal authorized ${String(rehearsal.op)}/${String(rehearsal.transition)}, current write requires ${normalizedOp}/${transition}`,
    );
  }
  if (canonicalJson(rehearsal.pre_state_fingerprint) !== canonicalJson(preStateFingerprint)) {
    throw new Error("rehearsal_fingerprint_drift: database pre-state fingerprint changed since rehearsal; rehearse again");
  }
  const rehearsedAtMs = Date.parse(rehearsal.rehearsed_at ?? "");
  if (!Number.isFinite(rehearsedAtMs) || nowMs - rehearsedAtMs < -60_000 || nowMs - rehearsedAtMs > MAX_REHEARSAL_AGE_MS) {
    throw new Error("rehearsal_expired: rehearsal receipt must be less than 24 hours old");
  }

  // (a) 4 DB rollback proofs
  const proof = rehearsal.rollback_proof;
  if (!isPlainObject(proof)) {
    throw new Error("rehearsal_proof_missing: rollback_proof missing from rehearsal receipt");
  }
  if (proof.rendered_ends_in_rollback_no_commit !== true) {
    throw new Error("rehearsal_proof_failed: proof (a) rendered_ends_in_rollback_no_commit is not true");
  }
  if (proof.final_command_tag !== "ROLLBACK") {
    throw new Error(`rehearsal_proof_failed: proof (b) final_command_tag is "${String(proof.final_command_tag)}", expected "ROLLBACK"`);
  }
  if (proof.fresh_connection_fingerprint_equal !== true) {
    throw new Error("rehearsal_proof_failed: proof (c) fresh_connection_fingerprint_equal is not true");
  }
  if ((transition === "promote_insert" || transition === "first_activate") && proof.successor_absent_on_insert !== true) {
    throw new Error(`rehearsal_proof_failed: proof (d) successor_absent_on_insert is not true for ${transition}`);
  }

  // (b) Plan-specific local PG17 sequence seeded from plan (P1-2 / P1b)
  const localSeq = rehearsal.local_sequence;
  if (!isPlainObject(localSeq)) {
    throw new Error("rehearsal_local_sequence_missing: rehearsal receipt omits plan-specific local PG17 sequence");
  }
  if (localSeq.passed !== true) {
    throw new Error("rehearsal_local_sequence_failed: plan-specific local PG17 sequence did not pass");
  }
  if (localSeq.plan_sha256 !== planSha256) {
    throw new Error("rehearsal_local_sequence_mismatch: local_sequence.plan_sha256 does not match current plan");
  }
  if (localSeq.sql_body_sha256 !== bodySha256) {
    throw new Error("rehearsal_local_sequence_mismatch: local_sequence.sql_body_sha256 does not match current SQL body");
  }
  if (localSeq.seeded_from_observed !== true) {
    throw new Error("rehearsal_local_sequence_invalid: local_sequence was not seeded from plan.observed");
  }
  if (planKind === "first") {
    if (localSeq.restored_snapshot_verified !== true) {
      throw new Error("rehearsal_local_sequence_invalid: local_sequence did not verify restored snapshot row-by-row");
    }
    if (localSeq.retained_history_verified !== true) {
      throw new Error("rehearsal_local_sequence_invalid: local_sequence did not verify retained activated history");
    }
    if (localSeq.reactivate_byte_identical !== true) {
      throw new Error("rehearsal_local_sequence_invalid: local_sequence did not verify byte-identical F-3 reactivation");
    }
    if (
      !Array.isArray(localSeq.transitions)
      || localSeq.transitions.length !== EXPECTED_FIRST_LOCAL_SEQUENCE_TRANSITIONS.length
      || localSeq.transitions.some((t, i) => t !== EXPECTED_FIRST_LOCAL_SEQUENCE_TRANSITIONS[i])
    ) {
      throw new Error(
        `rehearsal_local_sequence_invalid: transitions must be ${EXPECTED_FIRST_LOCAL_SEQUENCE_TRANSITIONS.join(" -> ")}`,
      );
    }
  } else {
    if (localSeq.reapply_byte_identical !== true) {
      throw new Error("rehearsal_local_sequence_invalid: local_sequence did not verify byte-identical reapply");
    }
    if (
      !Array.isArray(localSeq.transitions)
      || localSeq.transitions.length !== EXPECTED_LOCAL_SEQUENCE_TRANSITIONS.length
      || localSeq.transitions.some((t, i) => t !== EXPECTED_LOCAL_SEQUENCE_TRANSITIONS[i])
    ) {
      throw new Error(
        `rehearsal_local_sequence_invalid: transitions must be ${EXPECTED_LOCAL_SEQUENCE_TRANSITIONS.join(" -> ")}`,
      );
    }
  }

  // (c) Rollback-tree verification on prepared revert tree (P1-2 / P1b)
  const treeCheck = rehearsal.rollback_tree_check;
  if (!isPlainObject(treeCheck)) {
    throw new Error("rehearsal_rollback_tree_missing: rehearsal receipt omits rollback_tree_check");
  }
  if (treeCheck.passed !== true) {
    throw new Error("rehearsal_rollback_tree_failed: rollback_tree_check did not pass");
  }
  if (treeCheck.plan_sha256 !== planSha256) {
    throw new Error("rehearsal_rollback_tree_mismatch: rollback_tree_check.plan_sha256 does not match current plan");
  }
  if (registryOnly !== (treeCheck.registry_only === true)) {
    throw new Error(
      "rehearsal_rollback_tree_mismatch: the rehearsal and this run disagree on whether the successor has a bundled entry; rehearse again",
    );
  }
  if (registryOnly) {
    return true;
  }
  if (treeCheck.registration_check_passed !== true) {
    throw new Error("rehearsal_rollback_tree_failed: app-registration.mjs --check did not pass on prepared revert tree");
  }
  if (treeCheck.approvals_test_passed !== true) {
    throw new Error("rehearsal_rollback_tree_failed: app-registration-approvals test did not pass on prepared revert tree");
  }
  if (!SHA256_RE.test(String(treeCheck.tree_digest ?? ""))) {
    throw new Error("rehearsal_rollback_tree_invalid: rollback_tree_check.tree_digest missing or malformed");
  }
  if (planKind === "first") {
    if (treeCheck.restored_versions_empty !== true) {
      throw new Error("rehearsal_rollback_tree_invalid: first-activation rollback tree must restore empty versions[]");
    }
  } else if (outgoingDigest !== null && treeCheck.restored_digest !== outgoingDigest) {
    throw new Error(
      `rehearsal_rollback_tree_mismatch: restored_digest (${String(treeCheck.restored_digest)}) does not match outgoing (${outgoingDigest})`,
    );
  }
  return true;
}

/**
 * Strip ANSI CSI and OSC-8 hyperlink escape codes (Vercel CLI 59.11.2 writes styled stderr).
 */
export function stripAnsi(input) {
  return String(input ?? "")
    .replace(/\x1b\[[0-9;]*[A-Za-z]/gu, "")
    .replace(/\x1b\]8;;[^\x07\x1b]*(?:\x07|\x1b\\)/gu, "");
}

/**
 * Invoke the Vercel CLI capturing BOTH stdout and stderr (P1-2).
 * Vercel CLI 59.11.2 writes human-readable `vercel inspect` output to stderr.
 */
export function runVercelCommand(
  args,
  { cwd = REPO_ROOT, vercelBin = process.env.ATUM_VERCEL_BIN || "vercel", env = process.env, spawnSyncImpl = spawnSync } = {},
) {
  const res = spawnSyncImpl(vercelBin, args, {
    cwd,
    env,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
  const stdout = String(res?.stdout ?? "");
  const stderr = String(res?.stderr ?? "");
  const combined = [stdout, stderr].filter((part) => part.length > 0).join("\n");
  if (res?.error) {
    throw new Error(sanitizeSecretText(res.error.message || String(res.error)));
  }
  if (res?.status !== 0) {
    const detail = combined.trim() || `exit_status_${String(res?.status ?? "unknown")}`;
    throw new Error(sanitizeSecretText(detail));
  }
  return { stdout, stderr, combined };
}

/**
 * Parse `vercel inspect` output (either JSON stdout or Vercel 59.11.2 stderr text)
 * for deployment ID, status, project, url, target, and aliases (P1-2, P1-3).
 */
export function parseVercelInspectOutput(output) {
  if (isPlainObject(output)) {
    const aliases = [];
    for (const rawAlias of output.aliases ?? output.alias ?? []) {
      if (typeof rawAlias !== "string") continue;
      try {
        const u = new URL(rawAlias.includes("://") ? rawAlias : `https://${rawAlias}`);
        if (u.hostname) aliases.push(u.hostname.toLowerCase());
      } catch {
        // Ignore unparsable alias entry
      }
    }
    return {
      deploymentId: typeof output.id === "string" ? output.id : (typeof output.deploymentId === "string" ? output.deploymentId : null),
      status: typeof output.readyState === "string"
        ? output.readyState
        : (typeof output.status === "string" ? output.status : null),
      project: typeof output.name === "string"
        ? output.name
        : (typeof output.project === "string" ? output.project : null),
      projectId: typeof output.projectId === "string" ? output.projectId : null,
      url: typeof output.url === "string" ? output.url : null,
      target: typeof output.target === "string" ? output.target : null,
      aliases: [...new Set(aliases)],
    };
  }

  const text = stripAnsi(output);
  const trimmed = text.trim();
  if (trimmed.startsWith("{")) {
    try {
      const parsedJson = JSON.parse(trimmed);
      if (isPlainObject(parsedJson)) {
        return parseVercelInspectOutput(parsedJson);
      }
    } catch {
      // Fall through to human-readable parser
    }
  }

  const idMatch = text.match(/^\s*id\s+(dpl_[A-Za-z0-9]+)\b/mu) ?? text.match(/\b(dpl_[A-Za-z0-9]+)\b/u);
  const statusMatch =
    text.match(/^\s*status\s+(?:[^\w\r\n]*\s*)?([A-Za-z0-9_-]+)\b/mu)
    ?? text.match(/\bStatus:\s*(?:[^\w\r\n]*\s*)?([A-Za-z0-9_-]+)\b/iu)
    ?? text.match(/^\s*readyState\s+([A-Za-z0-9_-]+)\b/mu);
  const projectMatch = text.match(/^\s*(?:project|name)\s+([^\s]+)\b/mu);
  const targetMatch = text.match(/^\s*target\s+([^\s]+)\b/mu);
  const urlMatch = text.match(/^\s*url\s+(https?:\/\/[^\s]+|[a-z0-9.-]+\.[a-z]{2,})\b/imu);

  const aliases = [];
  let inAliasesSection = false;
  for (const line of text.split(/\r?\n/u)) {
    if (/^\s*Aliases\s*$/u.test(line)) {
      inAliasesSection = true;
      continue;
    }
    if (inAliasesSection) {
      if (/^\s*(?:Builds|Routes|General)\s*$/u.test(line)) {
        inAliasesSection = false;
        continue;
      }
      let matchedUrl = false;
      for (const m of line.matchAll(/https?:\/\/([a-z0-9.-]+)/giu)) {
        matchedUrl = true;
        aliases.push(m[1].toLowerCase());
      }
      if (!matchedUrl) {
        for (const m of line.matchAll(/\b([a-z0-9-]+(?:\.[a-z0-9-]+)+)\b/giu)) {
          aliases.push(m[1].toLowerCase());
        }
      }
      continue;
    }
    const inlineAliases = line.match(/^\s*aliases?\s+(.+)$/iu);
    if (inlineAliases) {
      for (const m of inlineAliases[1].matchAll(/(?:https?:\/\/)?([a-z0-9-]+(?:\.[a-z0-9-]+)+)/giu)) {
        aliases.push(m[1].toLowerCase());
      }
    }
  }

  return {
    deploymentId: idMatch ? idMatch[1] : null,
    status: statusMatch ? statusMatch[1] : null,
    project: projectMatch ? projectMatch[1] : null,
    projectId: null,
    url: urlMatch ? urlMatch[1] : null,
    target: targetMatch ? targetMatch[1] : null,
    aliases: [...new Set(aliases)],
  };
}

export function parseVercelInspectDeploymentId(output) {
  return parseVercelInspectOutput(output).deploymentId;
}

/**
 * Evaluate an `ATUM_APP_REGISTRATIONS_JSON` env value using Shell's exact rule
 * (`apps/shell/src/lib/app-registration.ts:411`):
 *   - `undefined` -> genuinely absent (`present: false, defined: false`).
 *   - ANY defined string, including empty string `""` or whitespace -> `present: true, defined: true`
 *     and parsed via `JSON.parse()` (so `""` is INVALID JSON, never absent!). (P1-3)
 */
export function attestRegistrationsOverrideValue(rawValue) {
  if (rawValue === undefined) {
    return { present: false, defined: false, sha256: null, slug_digests: {} };
  }
  const sha256 = typeof rawValue === "string" ? sha256Hex(rawValue) : null;
  try {
    if (typeof rawValue !== "string") throw new Error("not_string");
    const slug_digests = {};
    for (const parsed of appRegistrations({ ATUM_APP_REGISTRATIONS_JSON: rawValue })) {
      slug_digests[parsed.specialist.id] = appRegistrationDigest(parsed);
    }
    return { present: true, defined: true, sha256, slug_digests };
  } catch {
    return { present: true, defined: true, sha256, unreadable: true, invalid_json: true, slug_digests: {} };
  }
}

/**
 * Strictly parse and hash an `ATUM_APP_REGISTRATIONS_JSON` override string WITHOUT
 * ever falling back to bundled registrations, matching Shell's exact empty-string-is-invalid-JSON rule (P1-3).
 */
export function verifyOverrideRegistrationsJson(rawOverrideJson, slug, targetDigest) {
  if (rawOverrideJson === undefined || rawOverrideJson === null) {
    throw new Error("shell_proof_override_unreadable: ATUM_APP_REGISTRATIONS_JSON override is unavailable");
  }
  if (typeof rawOverrideJson !== "string") {
    throw new Error("shell_proof_override_unreadable: ATUM_APP_REGISTRATIONS_JSON override must be a string");
  }
  let parsedList;
  try {
    parsedList = appRegistrations({ ATUM_APP_REGISTRATIONS_JSON: rawOverrideJson });
  } catch (error) {
    if (!(error instanceof SyntaxError)) {
      throw new Error("shell_proof_override_unreadable: ATUM_APP_REGISTRATIONS_JSON failed registration validation");
    }
    throw new Error(
      "shell_proof_override_invalid_json: ATUM_APP_REGISTRATIONS_JSON is defined with invalid JSON",
    );
  }
  const entry = parsedList.find((item) => item.specialist.id === slug);
  if (!entry) {
    throw new Error(`shell_proof_override_mismatch: slug "${slug}" is absent from ATUM_APP_REGISTRATIONS_JSON override`);
  }
  const digest = appRegistrationDigest(entry);
  if (digest !== targetDigest) {
    throw new Error(
      `shell_proof_override_mismatch: ATUM_APP_REGISTRATIONS_JSON override hashes "${slug}" to ${digest}, expected ${targetDigest}`,
    );
  }
  return {
    sha256: sha256Hex(rawOverrideJson),
    digest,
  };
}

function normalizeUrlHost(raw) {
  if (typeof raw !== "string" || raw.trim().length === 0) return null;
  try {
    const u = new URL(raw.includes("://") ? raw : `https://${raw}`);
    return u.host.toLowerCase();
  } catch {
    return null;
  }
}

class EnvPullError extends Error {}

function envPullError(deploymentId, reason) {
  const scope = DEPLOYMENT_ID_RE.test(String(deploymentId ?? ""))
    ? ` for ${deploymentId}`
    : "";
  return new EnvPullError(
    `shell_proof_override_unreadable: deployment-scoped runtime env pull${scope} failed (${reason})`,
  );
}

/** Use only the selected CLI profile when no explicit Vercel token was supplied. */
export function resolveVercelAuthToken({ env = process.env, platform = process.platform } = {}) {
  const envToken = typeof env?.VERCEL_TOKEN === "string" ? env.VERCEL_TOKEN.trim() : "";
  if (envToken) return /[\r\n]/u.test(envToken) ? null : envToken;

  const home = env?.HOME || (env === process.env ? homedir() : null);
  let dataDir = env?.XDG_DATA_HOME;
  if (!dataDir && platform === "win32") {
    dataDir = env?.LOCALAPPDATA;
  } else if (!dataDir && typeof home === "string" && isAbsolute(home)) {
    dataDir = platform === "darwin" ? join(home, "Library", "Application Support") : join(home, ".local", "share");
  }
  if (typeof dataDir !== "string" || !isAbsolute(dataDir)) return null;
  const configDir = join(dataDir, "com.vercel.cli");
  const path = platform === "win32" && !env?.XDG_DATA_HOME
    ? join(configDir, "Data", "auth.json") : join(configDir, "auth.json");

  try {
    if (!lstatSync(configDir).isDirectory()) return null;
    const fd = openSync(path, fsConstants.O_RDONLY | fsConstants.O_NOFOLLOW | fsConstants.O_NONBLOCK);
    try {
      // Check and read the same descriptor. The CLI writes auth.json with mode 0600.
      const st = fstatSync(fd);
      if (!st.isFile() || st.size <= 0 || st.size > VERCEL_AUTH_JSON_MAX_BYTES) return null;
      if (process.getuid && (st.uid !== process.getuid() || (st.mode & 0o077) !== 0)) return null;
      const bytes = Buffer.alloc(st.size + 1);
      if (readSync(fd, bytes) !== st.size) return null;
      const parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, st.size)));
      const token = typeof parsed?.token === "string" ? parsed.token.trim() : "";
      return token && !/[\r\n]/u.test(token) ? token : null;
    } finally {
      closeSync(fd);
    }
  } catch {
    return null;
  }
}

async function fetchVercelJson({ url, token, deploymentId, stage }) {
  const signal = AbortSignal.timeout(VERCEL_ENV_PULL_TIMEOUT_MS);
  try {
    const res = await fetch(url, {
      method: "GET",
      headers: { authorization: `Bearer ${token}` },
      redirect: "error",
      signal,
    });
    if (!res.ok) {
      await res.body?.cancel().catch(() => {});
      throw envPullError(deploymentId, `${stage}_http_${res.status}`);
    }
    const contentLengthHeader = res.headers.get("content-length");
    if (contentLengthHeader !== null && contentLengthHeader.trim().length > 0) {
      const declaredBytes = Number(contentLengthHeader.trim());
      if (Number.isFinite(declaredBytes) && declaredBytes > VERCEL_ENV_PULL_MAX_BYTES) {
        await res.body?.cancel().catch(() => {});
        throw envPullError(deploymentId, `${stage}_response_too_large`);
      }
    }
    if (!res.body) {
      throw envPullError(deploymentId, `${stage}_request_or_json_failed`);
    }
    const reader = res.body.getReader();
    const chunks = [];
    let totalBytes = 0;
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!(value instanceof Uint8Array)) continue;
      totalBytes += value.byteLength;
      if (totalBytes > VERCEL_ENV_PULL_MAX_BYTES) {
        await reader.cancel().catch(() => {});
        throw envPullError(deploymentId, `${stage}_response_too_large`);
      }
      chunks.push(value);
    }
    const rawText = new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks, totalBytes));
    return JSON.parse(rawText);
  } catch (error) {
    if (error instanceof EnvPullError) {
      throw error;
    }
    throw envPullError(deploymentId, signal.aborted ? `${stage}_timeout` : `${stage}_request_or_json_failed`);
  }
}

/**
 * Verify a `READY` production deployment's runtime `ATUM_APP_REGISTRATIONS_JSON`
 * override state using Vercel's 2-endpoint API contract:
 *
 *   Step 1 (immutable deployment-bound presence check):
 *     `GET https://api.vercel.com/v13/deployments/<dpl_id>?teamId=<orgId>`
 *     Requires READY production metadata with matching `id`, matching project identity
 *     (`projectId`, `project.id`, or both), and a string-only `env` key array.
 *     - If `"ATUM_APP_REGISTRATIONS_JSON"` is absent: returns immediately without calling
 *       `/v3/env/pull/...`.
 *     - If present and `stagedMode === true`: refuses immediately with
 *       `shell_proof_staged_override_forbidden` before touching staged files or Step 2.
 *
 *   Step 2 (conditional decrypted override read — ONLY when Step 1 proved presence):
 *     `GET https://api.vercel.com/v3/env/pull/<projectId>/production?source=vercel-cli%3Aenv%3Apull&teamId=<orgId>`
 *     Validates plain-object `body.env` with string-only non-override values, and fails closed
 *     if `ATUM_APP_REGISTRATIONS_JSON` is missing from project production env (e.g. an
 *     ephemeral `--env` deployment override).
 *
 * Replaces single-endpoint `/v3/env/pull/<dpl_id>`, which Vercel restricts to in-flight
 * `INITIALIZING` builds (returning HTTP 400 on `READY` deployments).
 *
 * Security boundaries:
 *   - The API origin is always https://api.vercel.com. Tests intercept fetch externally.
 *   - Validates `deploymentId`, `projectId`, `orgId`, and auth token before any network call.
 *   - Rejects HTTP redirects (`redirect: "error"`), enforces a hard 30s timeout
 *     (`AbortSignal.timeout`), and bounds total response bytes read to 1 MiB on both steps.
 *   - Fails closed with fixed diagnostic codes + numeric HTTP status only; never leaks
 *     bearer tokens or response body text.
 */
export async function fetchDeploymentRuntimeEnv(options) {
  return readDeploymentRuntimeEnv(prepareDeploymentRuntimeEnv(options));
}

function prepareDeploymentRuntimeEnv({
  deploymentId,
  projectId,
  orgId,
  stagedMode = false,
  env = process.env,
}) {
  if (typeof deploymentId !== "string" || !DEPLOYMENT_ID_RE.test(deploymentId)) {
    throw envPullError(null, "invalid_deployment_id");
  }
  if (typeof projectId !== "string" || !VERCEL_PROJECT_ID_RE.test(projectId)) {
    throw envPullError(deploymentId, "invalid_project_id");
  }
  if (typeof orgId !== "string" || !VERCEL_ORG_ID_RE.test(orgId)) {
    throw envPullError(deploymentId, "invalid_org_id");
  }
  const token = resolveVercelAuthToken({ env });
  if (!token) {
    throw envPullError(deploymentId, "missing_token");
  }
  return { deploymentId, projectId, orgId, stagedMode, token };
}

async function readDeploymentRuntimeEnv({ deploymentId, projectId, orgId, stagedMode, token }) {
  // Step 1: Immutable deployment-bound presence check on /v13/deployments/<dpl_id>
  const deploymentUrl = new URL(`/v13/deployments/${deploymentId}`, DEFAULT_VERCEL_API_ORIGIN);
  deploymentUrl.searchParams.set("teamId", orgId);
  const deploymentBody = await fetchVercelJson({
    url: deploymentUrl,
    token,
    deploymentId,
    stage: "deployment",
  });

  if (!isPlainObject(deploymentBody) || deploymentBody.error) {
    throw envPullError(deploymentId, "deployment_metadata_invalid");
  }
  if (deploymentBody.id !== deploymentId) {
    throw envPullError(deploymentId, "deployment_id_mismatch");
  }
  if (deploymentBody.readyState !== "READY") {
    throw envPullError(deploymentId, "deployment_not_ready");
  }
  if (deploymentBody.target !== "production") {
    throw envPullError(deploymentId, "deployment_target_not_production");
  }
  const projectIds = [deploymentBody.projectId, deploymentBody.project?.id]
    .filter((id) => id !== undefined);
  if (projectIds.length === 0 || projectIds.some((id) => id !== projectId)) {
    throw envPullError(deploymentId, "deployment_project_mismatch");
  }
  if (
    !Array.isArray(deploymentBody.env)
    || deploymentBody.env.some((entry) => typeof entry !== "string")
  ) {
    throw envPullError(deploymentId, "deployment_env_invalid");
  }

  if (!deploymentBody.env.includes("ATUM_APP_REGISTRATIONS_JSON")) {
    return {
      hasOverride: false,
      overrideJson: undefined,
    };
  }

  if (stagedMode) {
    throw new Error(
      "shell_proof_staged_override_forbidden: ATUM_APP_REGISTRATIONS_JSON override disables app-registrations.staged.json (Guardrail G5) and cannot be set for staged cutover/rollback",
    );
  }

  // Step 2: Conditional decrypted override read on /v3/env/pull/<projectId>/production
  const envPullUrl = new URL(`/v3/env/pull/${projectId}/production`, DEFAULT_VERCEL_API_ORIGIN);
  envPullUrl.searchParams.set("source", "vercel-cli:env:pull");
  envPullUrl.searchParams.set("teamId", orgId);
  const envPullBody = await fetchVercelJson({
    url: envPullUrl,
    token,
    deploymentId,
    stage: "env_pull",
  });

  if (!isPlainObject(envPullBody) || envPullBody.error || !isPlainObject(envPullBody.env)) {
    throw envPullError(deploymentId, "runtime_env_missing");
  }
  const runtimeEnv = envPullBody.env;
  if (
    Object.entries(runtimeEnv).some(
      ([key, value]) => key !== "ATUM_APP_REGISTRATIONS_JSON" && typeof value !== "string",
    )
  ) {
    throw envPullError(deploymentId, "invalid_runtime_env");
  }
  if (!Object.hasOwn(runtimeEnv, "ATUM_APP_REGISTRATIONS_JSON")) {
    throw envPullError(deploymentId, "override_missing_in_project_env");
  }
  return {
    hasOverride: true,
    overrideJson: runtimeEnv.ATUM_APP_REGISTRATIONS_JSON,
  };
}

/**
 * Deployed-Shell proof before any write transition (§3.4.5, P1-2, P1-3).
 *
 * Binds:
 *   1. Exact Git commit registration digest === targetDigest.
 *   2. Builder-emitted `atum.shell-deploy-record/1` JSON matching exact deployment ID,
 *      alias_deployment_id, commit SHA, Vercel project ID/slug, confirmed domain/Ready status,
 *      and deployment-bound runtime `ATUM_APP_REGISTRATIONS_JSON` override attestation.
 *   3. BOTH direct immutable deployment inspect (`vercel inspect <deployment_id>`) AND live
 *      production alias inspect (`vercel inspect <domain>`), capturing stdout+stderr, and
 *      failing closed unless BOTH resolve to the exact same deployment ID in Ready state
 *      with matching project & alias.
 *   4. Deployment-scoped live runtime `env` proof using Vercel's 2-endpoint `READY` contract:
 *      Step 1 reads `/v13/deployments/<deployment_id>?teamId=<orgId>` to verify `READY` +
 *      `production` + matching `projectId` + string-only `env` keys; Step 2 conditionally reads
 *      `/v3/env/pull/<project_id>/production` ONLY when `ATUM_APP_REGISTRATIONS_JSON` is present
 *      (failing closed if missing from project env, matching Shell's empty-string-is-invalid-JSON
 *      rule, and refusing staged mode immediately after Step 1).
 */
export async function verifyDeployedShellProof({
  slug,
  targetDigest,
  stagedMode = false,
  activeDigest = null,
  stagedDigest = null,
  activeVersionId = null,
  stagedVersionId = null,
  shellCommit,
  shellDeployment,
  deploymentRecordPath,
  expectedProjectId = process.env.ATUM_VERCEL_PROJECT_ID || DEFAULT_VERCEL_PROJECT_ID,
  expectedProjectSlug = process.env.ATUM_VERCEL_PROJECT_SLUG || null,
  expectedOrgId = process.env.ATUM_VERCEL_ORG_ID || DEFAULT_VERCEL_ORG_ID,
  expectedDomain = DEFAULT_SHELL_DOMAIN,
  repoRoot = REPO_ROOT,
  vercelBin = process.env.ATUM_VERCEL_BIN || "vercel",
  env = process.env,
  readCommitRegistrations,
  readCommitStagedRegistrations,
  readCommitApprovals,
  execInspect,
  execDeploymentInspect,
  execEnvList,
  execEnvPullOverrideJson,
}) {
  if (!shellCommit || !COMMIT_SHA_RE.test(shellCommit)) {
    throw new Error("shell_proof_invalid: --shell-commit must be a 40-character lowercase hex SHA");
  }
  if (!shellDeployment || !DEPLOYMENT_ID_RE.test(shellDeployment)) {
    throw new Error("shell_proof_invalid: --shell-deployment must match ^dpl_[A-Za-z0-9]+$");
  }
  if (!SHA256_RE.test(String(targetDigest ?? ""))) {
    throw new Error("shell_proof_invalid: targetDigest must be a 64-character lowercase hex SHA-256");
  }
  if (stagedMode) {
    // Guardrail G5: refuse staged proof before touching any staged file when ambient override is defined.
    assertNoAmbientOverrideForStaged("verifyDeployedShellProof", env, "shell_proof_staged_override_forbidden");
    if (!SHA256_RE.test(String(activeDigest ?? "")) || !SHA256_RE.test(String(stagedDigest ?? ""))) {
      throw new Error(
        "shell_proof_staged_invalid: staged mode requires valid 64-hex activeDigest and stagedDigest",
      );
    }
    if (activeDigest === stagedDigest) {
      throw new Error(
        "shell_proof_staged_invalid: staged mode requires distinct activeDigest and stagedDigest (Guardrail G3)",
      );
    }
    if (!UUID_RE.test(String(activeVersionId ?? "")) || !UUID_RE.test(String(stagedVersionId ?? ""))) {
      throw new Error(
        "shell_proof_staged_invalid: staged mode requires valid UUID activeVersionId and stagedVersionId",
      );
    }
    if (activeVersionId === stagedVersionId) {
      throw new Error(
        "shell_proof_staged_invalid: staged mode requires distinct activeVersionId and stagedVersionId (Guardrail G3)",
      );
    }
    if (targetDigest !== activeDigest && targetDigest !== stagedDigest) {
      throw new Error(
        `shell_proof_staged_invalid: targetDigest ${targetDigest} must equal activeDigest or stagedDigest`,
      );
    }
  }
  if (!deploymentRecordPath) {
    throw new Error("shell_proof_missing_record: --deployment-record <file> is required (missing or mismatched deployment records are refused)");
  }

  // Check 1a: active registration at <sha> hashes to targetDigest (or activeDigest in P3 staged mode).
  // In staged mode, reading app-registrations.staged.json & app-registration-approvals.json is deferred
  // until AFTER all G5 override checks (ambient, deployment record, and deployment env pull) pass.
  let rawCommitJson;
  try {
    rawCommitJson = readCommitRegistrations
      ? readCommitRegistrations(shellCommit)
      : execFileSync("git", ["show", `${shellCommit}:apps/shell/src/lib/app-registrations.json`], {
          cwd: repoRoot,
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
        });
  } catch (error) {
    throw new Error(`shell_proof_commit_unreadable: ${sanitizeSecretText(error?.stderr || error?.message || "git show failed")}`);
  }
  const parsedList = JSON.parse(rawCommitJson);
  if (!Array.isArray(parsedList)) {
    throw new Error("shell_proof_commit_invalid: commit registrations JSON is not an array");
  }
  const commitEntry = parsedList.find((item) => item?.specialist?.id === slug);
  if (!commitEntry) {
    throw new Error(`shell_proof_commit_missing_app: slug "${slug}" not found in app-registrations.json at ${shellCommit}`);
  }
  const commitDigest = appRegistrationDigest(AppRegistrationSchema.parse(commitEntry));
  if (stagedMode) {
    if (commitDigest !== activeDigest) {
      throw new Error(
        `shell_proof_digest_mismatch: commit ${shellCommit} hashes active "${slug}" to ${commitDigest}, expected active ${activeDigest}`,
      );
    }
  } else if (commitDigest !== targetDigest) {
    throw new Error(
      `shell_proof_digest_mismatch: commit ${shellCommit} hashes "${slug}" to ${commitDigest}, expected ${targetDigest}`,
    );
  }

  // Check 2a: Builder-emitted deployment-specific record
  if (!existsSync(deploymentRecordPath)) {
    throw new Error(`shell_proof_missing_record: deployment record "${deploymentRecordPath}" does not exist`);
  }
  let deployRecord;
  try {
    deployRecord = JSON.parse(readFileSync(deploymentRecordPath, "utf8"));
  } catch (error) {
    throw new Error(`shell_proof_invalid_record: failed to parse deployment record JSON: ${error.message}`);
  }
  if (!isPlainObject(deployRecord) || deployRecord.profile !== SHELL_DEPLOY_RECORD_PROFILE) {
    throw new Error(
      `shell_proof_invalid_record: deployment record must be a builder-emitted ${SHELL_DEPLOY_RECORD_PROFILE} JSON object`,
    );
  }
  if (deployRecord.deployment_id !== shellDeployment) {
    throw new Error(
      `shell_proof_record_deployment_mismatch: deployment record names "${String(deployRecord.deployment_id)}", expected "${shellDeployment}"`,
    );
  }
  if (deployRecord.alias_deployment_id !== undefined && deployRecord.alias_deployment_id !== shellDeployment) {
    throw new Error(
      `shell_proof_record_alias_mismatch: deployment record alias_deployment_id "${String(deployRecord.alias_deployment_id)}" != "${shellDeployment}"`,
    );
  }
  if (deployRecord.commit !== shellCommit) {
    throw new Error(
      `shell_proof_record_commit_mismatch: deployment record names commit "${String(deployRecord.commit)}", expected "${shellCommit}"`,
    );
  }
  if (deployRecord.domain !== expectedDomain) {
    throw new Error(
      `shell_proof_record_domain_mismatch: deployment record domain "${String(deployRecord.domain)}", expected "${expectedDomain}"`,
    );
  }
  if (typeof deployRecord.inspect_status !== "string" || deployRecord.inspect_status.toLowerCase() !== "ready") {
    throw new Error(
      `shell_proof_record_status_not_ready: deployment record inspect_status is "${String(deployRecord.inspect_status)}", expected "Ready"`,
    );
  }
  if (typeof deployRecord.vercel_project_id !== "string" || deployRecord.vercel_project_id !== expectedProjectId) {
    throw new Error(
      `shell_proof_record_project_mismatch: deployment record vercel_project_id is "${String(deployRecord.vercel_project_id)}", expected "${expectedProjectId}"`,
    );
  }
  if (
    expectedProjectSlug
    && deployRecord.vercel_project_slug !== undefined
    && deployRecord.vercel_project_slug !== expectedProjectSlug
  ) {
    throw new Error(
      `shell_proof_record_project_mismatch: deployment record vercel_project_slug is "${String(deployRecord.vercel_project_slug)}", expected "${expectedProjectSlug}"`,
    );
  }
  if (
    !isPlainObject(deployRecord.override)
    || typeof deployRecord.override.present !== "boolean"
    || deployRecord.override.unverified === true
  ) {
    throw new Error(
      "shell_proof_override_unverified: deployment record lacks verified deployment-bound ATUM_APP_REGISTRATIONS_JSON override attestation",
    );
  }
  if (
    typeof deployRecord.override.bound_deployment_id !== "string"
    || deployRecord.override.bound_deployment_id !== shellDeployment
  ) {
    throw new Error(
      `shell_proof_override_binding_mismatch: deployment record override must bind bound_deployment_id="${shellDeployment}", got "${String(deployRecord.override.bound_deployment_id ?? "(missing)")}"`,
    );
  }
  if (deployRecord.override.source !== "deploy_env_pull_id") {
    throw new Error(
      `shell_proof_override_unverified: deployment record override source must be "deploy_env_pull_id" (deployment-scoped), got "${String(deployRecord.override.source ?? "(missing)")}"`,
    );
  }

  // The CLI inspections also contact Vercel. Preflight the real request before either one.
  const runtimeRequest = execEnvList || execEnvPullOverrideJson
    ? null
    : prepareDeploymentRuntimeEnv({
        deploymentId: shellDeployment,
        projectId: expectedProjectId,
        orgId: expectedOrgId,
        stagedMode,
        env,
      });

  // Check 2b: Direct immutable deployment inspect (`vercel inspect <deployment_id>`) — ALWAYS executed!
  let directRaw;
  try {
    if (execDeploymentInspect) {
      directRaw = execDeploymentInspect(shellDeployment);
    } else if (execInspect) {
      directRaw = execInspect(shellDeployment);
    } else {
      directRaw = runVercelCommand(
        ["inspect", shellDeployment, "--no-color", "--non-interactive"],
        { cwd: repoRoot, vercelBin, env },
      ).combined;
    }
  } catch {
    throw new Error(`shell_proof_inspect_failed: direct vercel inspect ${shellDeployment} failed`);
  }
  const directInspected = parseVercelInspectOutput(directRaw);
  if (!directInspected.deploymentId || directInspected.deploymentId !== shellDeployment) {
    throw new Error(
      `shell_proof_deployment_inspect_mismatch: direct inspect reported "${String(directInspected.deploymentId)}", expected "${shellDeployment}"`,
    );
  }
  if (!directInspected.status || directInspected.status.toLowerCase() !== "ready") {
    throw new Error(
      `shell_proof_inspect_not_ready: direct inspect status is "${String(directInspected.status)}", expected "Ready"`,
    );
  }
  if (directInspected.projectId && directInspected.projectId !== expectedProjectId) {
    throw new Error(
      `shell_proof_deployment_inspect_project_mismatch: projectId "${String(directInspected.projectId)}" != "${expectedProjectId}"`,
    );
  }
  if (
    directInspected.aliases.length > 0
    && !directInspected.aliases.includes(expectedDomain.toLowerCase())
  ) {
    throw new Error(
      `shell_proof_deployment_inspect_alias_missing: ${expectedDomain} not in deployment aliases (${directInspected.aliases.join(", ")})`,
    );
  }
  if (deployRecord.deployment_url && directInspected.url) {
    const recHost = normalizeUrlHost(deployRecord.deployment_url);
    const directHost = normalizeUrlHost(directInspected.url);
    if (recHost && directHost && recHost !== directHost) {
      throw new Error(
        `shell_proof_deployment_url_mismatch: record deployment_url host "${recHost}" != inspect url host "${directHost}"`,
      );
    }
  }

  // Check 2c: Live production alias inspect (`vercel inspect <domain>`) — MUST resolve to exact same deployment ID!
  let aliasRaw;
  try {
    aliasRaw = execInspect
      ? execInspect(expectedDomain)
      : runVercelCommand(
          ["inspect", expectedDomain, "--no-color", "--non-interactive"],
          { cwd: repoRoot, vercelBin, env },
        ).combined;
  } catch {
    throw new Error(`shell_proof_inspect_failed: vercel inspect ${expectedDomain} failed`);
  }
  const inspected = parseVercelInspectOutput(aliasRaw);
  if (!inspected.deploymentId || inspected.deploymentId !== shellDeployment || inspected.deploymentId !== directInspected.deploymentId) {
    throw new Error(
      `shell_proof_live_deployment_mismatch: vercel inspect ${expectedDomain} reported "${String(inspected.deploymentId)}", expected "${shellDeployment}"`,
    );
  }
  if (!inspected.status || inspected.status.toLowerCase() !== "ready") {
    throw new Error(
      `shell_proof_inspect_not_ready: vercel inspect status is "${String(inspected.status)}", expected "Ready"`,
    );
  }
  if (directInspected.project && inspected.project && directInspected.project !== inspected.project) {
    throw new Error(
      `shell_proof_inspect_project_mismatch: direct inspect project "${directInspected.project}" != alias inspect project "${inspected.project}"`,
    );
  }
  const effectiveProjectSlug = expectedProjectSlug || deployRecord.vercel_project_slug || null;
  for (const observedProj of [directInspected.project, inspected.project]) {
    if (
      observedProj
      && effectiveProjectSlug
      && observedProj !== effectiveProjectSlug
      && observedProj !== expectedProjectId
    ) {
      throw new Error(
        `shell_proof_inspect_project_mismatch: vercel inspect project "${observedProj}" does not match expected "${effectiveProjectSlug}" / "${expectedProjectId}"`,
      );
    }
  }

  // Check 3a: Deployment-bound override check (catches stale or invalid-JSON overrides)
  const depOverride = deployRecord.override;
  if (depOverride.present === true) {
    if (stagedMode) {
      throw new Error(
        "shell_proof_staged_override_forbidden: ATUM_APP_REGISTRATIONS_JSON override disables app-registrations.staged.json (Guardrail G5) and cannot be set for staged cutover/rollback",
      );
    }
    if (depOverride.invalid_json === true) {
      throw new Error(
        "shell_proof_override_invalid_json: deployment-bound ATUM_APP_REGISTRATIONS_JSON override is defined with invalid JSON",
      );
    }
    if (depOverride.unreadable === true) {
      throw new Error(
        "shell_proof_override_unreadable: deployment-bound ATUM_APP_REGISTRATIONS_JSON override was unreadable",
      );
    }
    const depSlugDigest = isPlainObject(depOverride.slug_digests) ? depOverride.slug_digests[slug] : null;
    if (!SHA256_RE.test(String(depSlugDigest ?? ""))) {
      throw new Error(
        `shell_proof_override_unreadable: deployment record override attestation is missing a valid digest for "${slug}"`,
      );
    }
    if (depSlugDigest !== targetDigest) {
      throw new Error(
        `shell_proof_override_mismatch: deployment-bound override for ${shellDeployment} hashes "${slug}" to ${depSlugDigest}, expected ${targetDigest}`,
      );
    }
  }

  // Check 3b: Live deployment runtime `env` proof via Vercel's 2-endpoint `READY` contract
  // (`/v13/deployments/<dpl_id>` + conditional `/v3/env/pull/<projectId>/production`),
  // or injected test hooks when provided.
  let projectHasOverride = false;
  if (!runtimeRequest) {
    let envListOutput;
    try {
      if (execEnvList) {
        envListOutput = execEnvList({ projectId: expectedProjectId, orgId: expectedOrgId, deploymentId: shellDeployment });
      } else {
        envListOutput = "ATUM_APP_REGISTRATIONS_JSON  Encrypted  Production\n";
      }
    } catch {
      throw new Error("shell_proof_env_list_failed: vercel env ls production failed");
    }
    projectHasOverride = /\bATUM_APP_REGISTRATIONS_JSON\b/u.test(String(envListOutput ?? ""));
    if (projectHasOverride) {
      if (stagedMode) {
        throw new Error(
          "shell_proof_staged_override_forbidden: ATUM_APP_REGISTRATIONS_JSON override disables app-registrations.staged.json (Guardrail G5) and cannot be set for staged cutover/rollback",
        );
      }
      let rawOverrideJson;
      if (execEnvPullOverrideJson) {
        try {
          rawOverrideJson = execEnvPullOverrideJson({
            slug,
            projectId: expectedProjectId,
            orgId: expectedOrgId,
            deploymentId: shellDeployment,
          });
        } catch {
          throw envPullError(shellDeployment, "pull_error");
        }
      } else {
        throw new Error("shell_proof_override_unreadable: injected env list reported override without execEnvPullOverrideJson");
      }
      verifyOverrideRegistrationsJson(rawOverrideJson, slug, targetDigest);
    }
  } else {
    const runtimeOverride = await readDeploymentRuntimeEnv(runtimeRequest);
    if (runtimeOverride.hasOverride) {
      projectHasOverride = true;
      if (stagedMode) {
        throw new Error(
          "shell_proof_staged_override_forbidden: ATUM_APP_REGISTRATIONS_JSON override disables app-registrations.staged.json (Guardrail G5) and cannot be set for staged cutover/rollback",
        );
      }
      // Never falls back to bundled registrations; defined "" is invalid JSON!
      verifyOverrideRegistrationsJson(runtimeOverride.overrideJson, slug, targetDigest);
    }
    // The project value can change after deployment. Both deployment-bound sources
    // must agree on presence so a current project value cannot replace Check 3a.
    if (runtimeOverride.hasOverride !== depOverride.present) {
      throw envPullError(shellDeployment, "deployment_override_presence_mismatch");
    }
  }

  // Check 4 (P1-5, G1/G4/G10): in staged mode, ONLY AFTER all G5 override checks pass,
  // read app-registrations.staged.json AND app-registration-approvals.json from the exact
  // deployed commit SHA, run the shared complete active+staged validator (including glyphs
  // on both active & staged and symmetric approvals), and verify outgoing + successor version IDs.
  if (stagedMode) {
    let rawCommitStagedJson;
    try {
      rawCommitStagedJson = readCommitStagedRegistrations
        ? readCommitStagedRegistrations(shellCommit)
        : execFileSync("git", ["show", `${shellCommit}:apps/shell/src/lib/app-registrations.staged.json`], {
            cwd: repoRoot,
            encoding: "utf8",
            stdio: ["ignore", "pipe", "pipe"],
          });
    } catch (error) {
      throw new Error(
        `shell_proof_staged_commit_unreadable: ${sanitizeSecretText(error?.stderr || error?.message || "git show staged failed")}`,
      );
    }
    let rawCommitApprovalsJson;
    try {
      rawCommitApprovalsJson = readCommitApprovals
        ? readCommitApprovals(shellCommit)
        : execFileSync("git", ["show", `${shellCommit}:apps/shell/src/lib/app-registration-approvals.json`], {
            cwd: repoRoot,
            encoding: "utf8",
            stdio: ["ignore", "pipe", "pipe"],
          });
    } catch (error) {
      throw new Error(
        `shell_proof_staged_approvals_unreadable: ${sanitizeSecretText(error?.stderr || error?.message || "git show approvals failed")}`,
      );
    }
    const parsedCommitStaged = JSON.parse(rawCommitStagedJson);
    const parsedCommitApprovals = JSON.parse(rawCommitApprovalsJson);
    const completeValidation = validateCompleteBundledRegistrations({
      rawActive: parsedList,
      rawStaged: parsedCommitStaged,
      approvals: parsedCommitApprovals,
    });
    if (completeValidation.activeIssues.length > 0) {
      throw new Error(
        `shell_proof_commit_invalid: app-registrations.json at ${shellCommit} failed validation: ${completeValidation.activeIssues.join("; ")}`,
      );
    }
    if (completeValidation.stagedIssues.length > 0) {
      throw new Error(
        `shell_proof_staged_invalid: app-registrations.staged.json at ${shellCommit} failed validation: ${completeValidation.stagedIssues.map((i) => `[${i.code}] ${i.message}`).join("; ")}`,
      );
    }
    const commitStagedEntry = completeValidation.stagedEntries.find((item) => item.specialist.id === slug);
    if (!commitStagedEntry) {
      throw new Error(
        `shell_proof_staged_missing_app: slug "${slug}" not found in app-registrations.staged.json at ${shellCommit}`,
      );
    }
    const commitStagedDigest = appRegistrationDigest(commitStagedEntry);
    if (commitStagedDigest !== stagedDigest) {
      throw new Error(
        `shell_proof_staged_digest_mismatch: commit ${shellCommit} hashes staged "${slug}" to ${commitStagedDigest}, expected staged ${stagedDigest}`,
      );
    }
    if (completeValidation.glyphIssues.length > 0) {
      throw new Error(
        `shell_proof_staged_glyph_invalid: commit ${shellCommit} failed glyph validation: ${completeValidation.glyphIssues.join("; ")}`,
      );
    }
    if (completeValidation.approvalProblems.length > 0) {
      throw new Error(
        `shell_proof_staged_approval_invalid: commit ${shellCommit} failed approval ledger validation: ${completeValidation.approvalProblems.map((p) => `[${p.code}] ${p.message}`).join("; ")}`,
      );
    }
    const parsedApprovals = AppRegistrationApprovalsSchema.parse(parsedCommitApprovals);
    const appApproval = parsedApprovals.apps.find((a) => a.slug === slug);
    const commitActiveApproval = appApproval?.versions.find((v) => v.state === "active") ?? null;
    const commitStagedApproval = appApproval?.versions.find((v) => v.state === "staged") ?? null;
    if (
      !commitActiveApproval
      || commitActiveApproval.appVersionId !== activeVersionId
      || commitActiveApproval.digest !== activeDigest
    ) {
      throw new Error(
        `shell_proof_staged_approval_invalid: commit ${shellCommit} active approval for "${slug}" (${String(commitActiveApproval?.appVersionId)} / ${String(commitActiveApproval?.digest)}) does not match plan outgoing (${activeVersionId} / ${activeDigest})`,
      );
    }
    if (
      !commitStagedApproval
      || commitStagedApproval.appVersionId !== stagedVersionId
      || commitStagedApproval.digest !== stagedDigest
    ) {
      throw new Error(
        `shell_proof_staged_approval_invalid: commit ${shellCommit} staged approval for "${slug}" (${String(commitStagedApproval?.appVersionId)} / ${String(commitStagedApproval?.digest)}) does not match plan successor (${stagedVersionId} / ${stagedDigest})`,
      );
    }
  }

  let overrideState;
  if (!depOverride.present && !projectHasOverride) {
    overrideState = "absent";
  } else if (depOverride.present && projectHasOverride) {
    overrideState = "matched";
  } else if (depOverride.present) {
    overrideState = "deployment_override_matched";
  } else {
    overrideState = "project_override_matched";
  }

  return {
    verified_at: new Date().toISOString(),
    shell_commit: shellCommit,
    shell_deployment: shellDeployment,
    vercel_project_id: expectedProjectId,
    ...(effectiveProjectSlug ? { vercel_project_slug: effectiveProjectSlug } : {}),
    domain: expectedDomain,
    inspect_status: inspected.status,
    direct_inspect_status: directInspected.status,
    deployment_record: deploymentRecordPath,
    target_digest: targetDigest,
    ...(stagedMode
      ? {
          staged_mode: true,
          active_digest: activeDigest,
          staged_digest: stagedDigest,
          active_version_id: activeVersionId,
          staged_version_id: stagedVersionId,
          approvals_verified: true,
          glyphs_verified: true,
        }
      : {}),
    override_state: overrideState,
    deployment_override_present: depOverride.present,
    project_override_present: projectHasOverride,
  };
}

/**
 * Validate postcommit authenticated catalog probe configuration AND origin binding
 * to the verified Shell domain BEFORE committing any SQL write (P1-3).
 */
export function validatePostcommitCatalogConfig({
  catalogUrl = null,
  catalogAuthToken = null,
  catalogAuthEnv = "ATUM_CATALOG_AUTH_TOKEN",
  expectedDomain = DEFAULT_SHELL_DOMAIN,
  requireProbe = true,
} = {}) {
  if (!catalogUrl || typeof catalogUrl !== "string" || catalogUrl.trim().length === 0) {
    if (requireProbe) {
      throw new Error(
        "catalog_probe_config_missing: --catalog-url (or ATUM_CATALOG_URL) is required before committing a write transition",
      );
    }
    return { configured: false, catalogUrl: null, origin: null };
  }

  let parsedCatalog;
  try {
    parsedCatalog = new URL(catalogUrl);
  } catch {
    throw new Error("catalog_url_invalid: --catalog-url is not a valid URL");
  }

  let expectedScheme = null;
  let expectedHost = null;
  let expectedHostname = null;
  try {
    const hasScheme = /^https?:\/\//iu.test(String(expectedDomain ?? ""));
    const parsedExpected = new URL(hasScheme ? expectedDomain : `https://${expectedDomain}`);
    expectedScheme = hasScheme ? parsedExpected.protocol : null;
    expectedHost = parsedExpected.host.toLowerCase();
    expectedHostname = parsedExpected.hostname.toLowerCase();
  } catch {
    throw new Error(`catalog_url_origin_mismatch: invalid expected Shell domain "${String(expectedDomain)}"`);
  }

  const domainIsLoopback = isLoopbackHost(expectedHostname);
  if (!domainIsLoopback) {
    if (parsedCatalog.protocol !== "https:") {
      throw new Error(
        `catalog_url_origin_mismatch: --catalog-url must use https: for Shell domain "${expectedDomain}"`,
      );
    }
  } else {
    if (parsedCatalog.protocol !== "http:" && parsedCatalog.protocol !== "https:") {
      throw new Error("catalog_url_invalid: --catalog-url protocol must be http: or https:");
    }
    if (expectedScheme && parsedCatalog.protocol !== expectedScheme) {
      throw new Error(
        `catalog_url_origin_mismatch: --catalog-url protocol (${parsedCatalog.protocol}) does not match expected Shell origin (${expectedDomain})`,
      );
    }
  }

  if (parsedCatalog.host.toLowerCase() !== expectedHost) {
    throw new Error(
      `catalog_url_origin_mismatch: --catalog-url origin (${parsedCatalog.origin}) does not match verified Shell domain (${expectedDomain})`,
    );
  }
  if (!parsedCatalog.pathname.startsWith("/api/")) {
    throw new Error("catalog_url_invalid: --catalog-url path must target a Shell /api/ catalog route");
  }

  if (!catalogAuthToken || typeof catalogAuthToken !== "string" || catalogAuthToken.trim().length === 0) {
    throw new Error(
      `catalog_probe_auth_missing: authenticated catalog probe requires a non-empty token in ${catalogAuthEnv} before committing`,
    );
  }

  return {
    configured: true,
    catalogUrl: parsedCatalog.toString(),
    origin: parsedCatalog.origin,
  };
}

/**
 * Postcommit live Shell authenticated catalog verification (Check 4 of §3.4.5, P1-3).
 *
 * Enforces origin binding to the verified Shell domain and authenticated probe config.
 * If omitted (non-write recovery only) or mismatching, returns `verified: false` so the
 * CLI never falsely records full live success and exits non-zero.
 */
export async function verifyPostcommitCatalog({
  slug,
  appId,
  expectedVersionId,
  expectedDigest,
  expectedDomain = DEFAULT_SHELL_DOMAIN,
  catalogUrl = null,
  catalogAuthToken = null,
  catalogAuthEnv = "ATUM_CATALOG_AUTH_TOKEN",
  probeCatalog = null,
  timeoutMs = 15_000,
}) {
  const checkedAt = new Date().toISOString();
  if (!probeCatalog && !catalogUrl) {
    return {
      status: "pending_verification",
      verified: false,
      reason: "catalog_probe_omitted",
      expected_version_id: expectedVersionId,
      expected_digest: expectedDigest,
      checked_at: checkedAt,
    };
  }

  if (!probeCatalog && catalogUrl) {
    validatePostcommitCatalogConfig({
      catalogUrl,
      catalogAuthToken,
      catalogAuthEnv,
      expectedDomain,
      requireProbe: true,
    });
  }

  let payload;
  try {
    if (probeCatalog) {
      payload = await probeCatalog({ slug, appId, expectedVersionId, expectedDigest });
    } else {
      const headers = {
        Accept: "application/json",
        Authorization: `Bearer ${catalogAuthToken}`,
      };
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), timeoutMs);
      try {
        const res = await fetch(catalogUrl, { headers, redirect: "manual", signal: controller.signal });
        if (res.type === "opaqueredirect" || (res.status >= 300 && res.status < 400)) {
          return {
            status: "failed",
            verified: false,
            reason: "catalog_redirect_refused",
            http_status: res.status,
            catalog_url: sanitizeSecretText(catalogUrl),
            expected_version_id: expectedVersionId,
            expected_digest: expectedDigest,
            checked_at: checkedAt,
          };
        }
        if (!res.ok) {
          return {
            status: "failed",
            verified: false,
            reason: `catalog_http_${res.status}`,
            catalog_url: sanitizeSecretText(catalogUrl),
            expected_version_id: expectedVersionId,
            expected_digest: expectedDigest,
            checked_at: checkedAt,
          };
        }
        payload = await res.json();
      } finally {
        clearTimeout(timer);
      }
    }
  } catch (error) {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_probe_error",
      error: sanitizeSecretText(error instanceof Error ? error.message : String(error), [catalogAuthToken]),
      catalog_url: catalogUrl ? sanitizeSecretText(catalogUrl) : "injected",
      expected_version_id: expectedVersionId,
      expected_digest: expectedDigest,
      checked_at: checkedAt,
    };
  }

  const appsList = Array.isArray(payload?.apps)
    ? payload.apps
    : Array.isArray(payload?.items)
      ? payload.items
      : null;
  if (!appsList) {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_payload_invalid",
      catalog_url: catalogUrl ? sanitizeSecretText(catalogUrl) : "injected",
      expected_version_id: expectedVersionId,
      expected_digest: expectedDigest,
      checked_at: checkedAt,
    };
  }

  const entry = appsList.find((item) => item && (item.app === slug || item.slug === slug)) ?? null;
  if (!entry) {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_app_omitted",
      catalog_url: catalogUrl ? sanitizeSecretText(catalogUrl) : "injected",
      expected_version_id: expectedVersionId,
      expected_digest: expectedDigest,
      checked_at: checkedAt,
    };
  }
  if (entry.app_id !== undefined && entry.app_id !== appId) {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_app_id_mismatch",
      observed_app_id: entry.app_id,
      expected_version_id: expectedVersionId,
      expected_digest: expectedDigest,
      checked_at: checkedAt,
    };
  }
  if (entry.app_version_id !== expectedVersionId) {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_version_mismatch",
      observed_version_id: entry.app_version_id ?? null,
      expected_version_id: expectedVersionId,
      expected_digest: expectedDigest,
      checked_at: checkedAt,
    };
  }
  if (entry.manifest_digest !== undefined && entry.manifest_digest !== expectedDigest) {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_digest_mismatch",
      observed_digest: entry.manifest_digest,
      expected_version_id: expectedVersionId,
      expected_digest: expectedDigest,
      checked_at: checkedAt,
    };
  }
  if (entry.availability !== undefined && entry.availability !== "available") {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_app_unavailable",
      observed_availability: entry.availability,
      expected_version_id: expectedVersionId,
      expected_digest: expectedDigest,
      checked_at: checkedAt,
    };
  }

  return {
    status: "verified",
    verified: true,
    catalog_url: catalogUrl ? sanitizeSecretText(catalogUrl) : "injected",
    observed_version_id: entry.app_version_id,
    observed_digest: entry.manifest_digest ?? null,
    expected_version_id: expectedVersionId,
    expected_digest: expectedDigest,
    checked_at: checkedAt,
  };
}

/**
 * Postcommit live Shell catalog verification for first-activation rollback (F-4/F-5):
 * verifies that the disabled/unpinned app is absent from the returned catalog.
 */
export async function verifyPostcommitCatalogOmitted({
  slug,
  appId,
  expectedDomain = DEFAULT_SHELL_DOMAIN,
  catalogUrl = null,
  catalogAuthToken = null,
  catalogAuthEnv = "ATUM_CATALOG_AUTH_TOKEN",
  probeCatalog = null,
  timeoutMs = 15_000,
}) {
  const checkedAt = new Date().toISOString();
  if (!probeCatalog && !catalogUrl) {
    return {
      status: "pending_verification",
      verified: false,
      reason: "catalog_probe_omitted",
      expected_omitted: true,
      checked_at: checkedAt,
    };
  }

  if (!probeCatalog && catalogUrl) {
    validatePostcommitCatalogConfig({
      catalogUrl,
      catalogAuthToken,
      catalogAuthEnv,
      expectedDomain,
      requireProbe: true,
    });
  }

  let payload;
  try {
    if (probeCatalog) {
      payload = await probeCatalog({ slug, appId, expectedOmitted: true });
    } else {
      const headers = {
        Accept: "application/json",
        Authorization: `Bearer ${catalogAuthToken}`,
      };
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), timeoutMs);
      try {
        const res = await fetch(catalogUrl, { headers, redirect: "manual", signal: controller.signal });
        if (res.type === "opaqueredirect" || (res.status >= 300 && res.status < 400)) {
          return {
            status: "failed",
            verified: false,
            reason: "catalog_redirect_refused",
            http_status: res.status,
            catalog_url: sanitizeSecretText(catalogUrl),
            expected_omitted: true,
            checked_at: checkedAt,
          };
        }
        if (!res.ok) {
          return {
            status: "failed",
            verified: false,
            reason: `catalog_http_${res.status}`,
            catalog_url: sanitizeSecretText(catalogUrl),
            expected_omitted: true,
            checked_at: checkedAt,
          };
        }
        payload = await res.json();
      } finally {
        clearTimeout(timer);
      }
    }
  } catch (error) {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_probe_error",
      error: sanitizeSecretText(error instanceof Error ? error.message : String(error), [catalogAuthToken]),
      catalog_url: catalogUrl ? sanitizeSecretText(catalogUrl) : "injected",
      expected_omitted: true,
      checked_at: checkedAt,
    };
  }

  const appsList = Array.isArray(payload?.apps)
    ? payload.apps
    : Array.isArray(payload?.items)
      ? payload.items
      : null;
  if (!appsList || appsList.some((item) => !isPlainObject(item) || typeof (item.app ?? item.slug) !== "string" || !(item.app ?? item.slug).trim())) {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_payload_invalid",
      catalog_url: catalogUrl ? sanitizeSecretText(catalogUrl) : "injected",
      expected_omitted: true,
      checked_at: checkedAt,
    };
  }

  const entry = appsList.find((item) => item && (item.app === slug || item.slug === slug || item.app_id === appId));
  if (entry) {
    return {
      status: "failed",
      verified: false,
      reason: "catalog_app_still_served",
      observed_version_id: entry.app_version_id ?? null,
      observed_availability: entry.availability ?? "available",
      catalog_url: catalogUrl ? sanitizeSecretText(catalogUrl) : "injected",
      expected_omitted: true,
      checked_at: checkedAt,
    };
  }

  return {
    status: "verified",
    verified: true,
    expected_omitted: true,
    catalog_url: catalogUrl ? sanitizeSecretText(catalogUrl) : "injected",
    checked_at: checkedAt,
  };
}

function assertNoAmbientOverrideForStaged(
  operation,
  env = process.env,
  errorPrefix = "staged_override_forbidden",
) {
  if (hasAppRegistrationsOverride(env)) {
    throw new Error(
      `${errorPrefix}: ATUM_APP_REGISTRATIONS_JSON is defined in the environment and disables app-registrations.staged.json (Guardrail G5); refusing staged operation "${operation}"`,
    );
  }
}

function writeFilesAtomically(files) {
  const stagedWrites = [];
  try {
    for (let i = 0; i < files.length; i += 1) {
      const targetPath = files[i].path;
      mkdirSync(dirname(targetPath), { recursive: true });
      const tmpPath = join(
        dirname(targetPath),
        `.${parse(targetPath).base}.tmp-${process.pid}-${Date.now()}-${i}`,
      );
      writeFileSync(tmpPath, files[i].content, "utf8");
      stagedWrites.push({ tmpPath, targetPath });
    }
    for (const item of stagedWrites) {
      renameSync(item.tmpPath, item.targetPath);
    }
  } catch (error) {
    for (const item of stagedWrites) {
      try {
        if (existsSync(item.tmpPath)) unlinkSync(item.tmpPath);
      } catch {
        // best-effort temp cleanup
      }
    }
    throw error;
  }
}

function readOptionalStagedRegistrations(stagedRegistrationsPath) {
  if (!stagedRegistrationsPath || !existsSync(stagedRegistrationsPath)) return [];
  return JSON.parse(readFileSync(stagedRegistrationsPath, "utf8"));
}

/**
 * Git rollback helper (§3.4.6): restores BOTH the predecessor entry in
 * `app-registrations.json` AND flips `app-registration-approvals.json`
 * (outgoing `active`, successor `superseded`), then checks CI approval parity.
 */
export function prepareGitRollbackState({
  slug,
  outgoingVersionId = null,
  successorVersionId,
  outgoingDigest = null,
  firstActivation = false,
  shellCommit,
  registrationsPath = DEFAULT_REGISTRATIONS_PATH,
  stagedRegistrationsPath = null,
  approvalsPath = DEFAULT_APPROVALS_PATH,
  repoRoot = REPO_ROOT,
  readCommitRegistrations,
  ignoreStaged = false,
}) {
  if (!firstActivation && !readCommitRegistrations && (!shellCommit || !COMMIT_SHA_RE.test(shellCommit))) {
    throw new Error("git_rollback_invalid: shellCommit must be a 40-char lowercase hex SHA");
  }
  const currentRegs = JSON.parse(readFileSync(registrationsPath, "utf8"));
  const regIndex = currentRegs.findIndex((entry) => entry?.specialist?.id === slug);
  if (regIndex === -1) {
    throw new Error(`git_rollback_missing_current: slug "${slug}" not in ${registrationsPath}`);
  }

  let predecessorEntry;
  if (readCommitRegistrations || (shellCommit && COMMIT_SHA_RE.test(shellCommit))) {
    const rawCommitJson = readCommitRegistrations
      ? readCommitRegistrations(shellCommit)
      : execFileSync("git", ["show", `${shellCommit}:apps/shell/src/lib/app-registrations.json`], {
          cwd: repoRoot,
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
        });
    const commitList = JSON.parse(rawCommitJson);
    predecessorEntry = commitList.find((entry) => entry?.specialist?.id === slug);
    if (!predecessorEntry) {
      throw new Error(`git_rollback_missing_entry: slug "${slug}" not found at ${String(shellCommit ?? "predecessor")}`);
    }
  } else if (firstActivation) {
    predecessorEntry = currentRegs[regIndex];
  } else {
    throw new Error("git_rollback_invalid: shellCommit must be a 40-char lowercase hex SHA");
  }

  const predecessorDigest = appRegistrationDigest(AppRegistrationSchema.parse(predecessorEntry));
  if (outgoingDigest && predecessorDigest !== outgoingDigest) {
    throw new Error(
      `git_rollback_digest_mismatch: entry at ${String(shellCommit ?? "predecessor")} hashes to ${predecessorDigest}, expected outgoing ${outgoingDigest}`,
    );
  }

  const nextRegs = [...currentRegs];
  nextRegs[regIndex] = predecessorEntry;

  const approvals = AppRegistrationApprovalsSchema.parse(JSON.parse(readFileSync(approvalsPath, "utf8")));
  const appRecord = approvals.apps.find((a) => a.slug === slug);
  if (!appRecord) {
    throw new Error(`git_rollback_missing_approvals: slug "${slug}" not in ${approvalsPath}`);
  }
  let sawOutgoing = false;
  let sawSuccessor = false;
  let nextVersions;
  if (firstActivation) {
    nextVersions = appRecord.versions.filter((v) => {
      if (v.appVersionId === successorVersionId) {
        sawSuccessor = true;
        return false;
      }
      return true;
    });
    if (nextVersions.length !== 0) {
      throw new Error(
        `git_rollback_first_unexpected_versions: first-activation rollback expects empty versions[] for "${slug}", found ${nextVersions.length} remaining`,
      );
    }
  } else {
    nextVersions = appRecord.versions.map((v) => {
      if (v.appVersionId === outgoingVersionId) {
        sawOutgoing = true;
        return { ...v, state: "active" };
      }
      if (v.appVersionId === successorVersionId) {
        sawSuccessor = true;
        return { ...v, state: "superseded" };
      }
      return v;
    });
    if (!sawOutgoing) {
      throw new Error(`git_rollback_missing_outgoing_version: ${outgoingVersionId} not found in approvals for "${slug}"`);
    }
  }
  const nextApprovals = {
    ...approvals,
    apps: approvals.apps.map((a) => (a.slug === slug ? { ...a, versions: nextVersions } : a)),
  };

  const parsedEntries = nextRegs.map((e) => AppRegistrationSchema.parse(e));
  const rawStaged = !ignoreStaged && stagedRegistrationsPath ? readOptionalStagedRegistrations(stagedRegistrationsPath) : [];
  const parsedStagedEntries = ignoreStaged ? [] : parseStagedAppRegistrations(parsedEntries, rawStaged);
  const glyphIssues = [
    ...parsedEntries.flatMap((e) => appRegistrationGlyphIssues(e)),
    ...parsedStagedEntries.flatMap((e) => appRegistrationGlyphIssues(e)),
  ];
  if (glyphIssues.length > 0) {
    throw new Error(`git_rollback_glyph_invalid: ${glyphIssues.join("; ")}`);
  }
  const problems = checkBundledRegistrations(
    parsedEntries.map((e) => ({
      slug: e.specialist.id,
      appId: e.appId,
      digest: appRegistrationDigest(e),
    })),
    nextApprovals,
    parsedStagedEntries.map((e) => ({
      slug: e.specialist.id,
      appId: e.appId,
      digest: appRegistrationDigest(e),
    })),
    { ignoreStaged },
  );
  if (problems.length > 0) {
    throw new Error(`git_rollback_approval_invalid: ${problems.map((p) => p.message).join("; ")}`);
  }

  writeFileSync(registrationsPath, `${JSON.stringify(nextRegs, null, 2)}\n`, "utf8");
  writeFileSync(approvalsPath, `${JSON.stringify(nextApprovals, null, 2)}\n`, "utf8");

  return {
    slug,
    restored_digest: predecessorDigest,
    outgoing_version_id: outgoingVersionId,
    successor_version_id: sawSuccessor ? successorVersionId : null,
    ...(firstActivation ? { restored_versions_empty: nextVersions.length === 0 } : {}),
    registrations_path: registrationsPath,
    approvals_path: approvalsPath,
  };
}

/**
 * Verify the prepared rollback tree in a disposable temp directory without touching
 * the operator's working tree: restores both `app-registrations.json` and
 * `app-registration-approvals.json`, runs `app-registration.mjs --check` AND
 * `app-registration-approvals.test.ts` against that prepared revert tree (P1-2).
 */
export function verifyRollbackTree({
  plan,
  planSha256,
  shellCommit = null,
  predecessorRegistrationsPath = null,
  registrationsPath = DEFAULT_REGISTRATIONS_PATH,
  stagedRegistrationsPath = DEFAULT_STAGED_REGISTRATIONS_PATH,
  approvalsPath = DEFAULT_APPROVALS_PATH,
  repoRoot = REPO_ROOT,
  env = process.env,
  readCommitRegistrations = null,
  runRegistrationCheck = null,
  runApprovalsTest = null,
}) {
  assertPlanDigestEquality(plan);
  if (plan.staged === true) {
    assertNoAmbientOverrideForStaged("verifyRollbackTree", env);
  }
  const isFirst = plan.kind === "first";
  const slug = plan.app.slug;
  const outgoingDigest = isFirst ? null : plan.outgoing.manifest_digest;
  const skipStagedUnderOverride = plan.staged !== true && hasAppRegistrationsOverride(env);

  // Resolve predecessor registrations JSON
  const resolvePredecessorJson = () => {
    if (readCommitRegistrations) return readCommitRegistrations(shellCommit);
    if (predecessorRegistrationsPath) return readFileSync(predecessorRegistrationsPath, "utf8");
    if (shellCommit && COMMIT_SHA_RE.test(shellCommit)) {
      return execFileSync("git", ["show", `${shellCommit}:apps/shell/src/lib/app-registrations.json`], {
        cwd: repoRoot,
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"],
      });
    }
    const currentRaw = readFileSync(registrationsPath, "utf8");
    if (isFirst) {
      return currentRaw;
    }
    // Try current registrations file first, then HEAD
    try {
      const currentList = JSON.parse(currentRaw);
      const currentEntry = currentList.find((e) => e?.specialist?.id === slug);
      if (currentEntry && appRegistrationDigest(AppRegistrationSchema.parse(currentEntry)) === outgoingDigest) {
        return currentRaw;
      }
    } catch {
      // Fall through to git HEAD
    }
    const headRaw = execFileSync("git", ["show", "HEAD:apps/shell/src/lib/app-registrations.json"], {
      cwd: repoRoot,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    });
    return headRaw;
  };

  const tmpTree = mkdtempSync(join(tmpdir(), "atum-rollback-tree-"));
  try {
    mkdirSync(join(tmpTree, "scripts"), { recursive: true });
    mkdirSync(join(tmpTree, "apps/shell/src"), { recursive: true });

    // Symlink shared read-only directories & dependencies
    for (const rel of ["node_modules", "packages", "docs", "package.json", "tsconfig.base.json", "apps/shell/node_modules"]) {
      const src = resolve(repoRoot, rel);
      const dst = join(tmpTree, rel);
      if (existsSync(src)) {
        mkdirSync(dirname(dst), { recursive: true });
        symlinkSync(src, dst);
      }
    }

    // Copy real source files so relative JSON imports resolve inside tmpTree (never repoRoot)
    cpSync(resolve(repoRoot, "scripts/app-registration.mjs"), join(tmpTree, "scripts/app-registration.mjs"));
    cpSync(resolve(repoRoot, "apps/shell/package.json"), join(tmpTree, "apps/shell/package.json"));
    cpSync(resolve(repoRoot, "apps/shell/tsconfig.json"), join(tmpTree, "apps/shell/tsconfig.json"));
    cpSync(resolve(repoRoot, "apps/shell/vitest.config.ts"), join(tmpTree, "apps/shell/vitest.config.ts"));
    cpSync(resolve(repoRoot, "apps/shell/src/lib"), join(tmpTree, "apps/shell/src/lib"), { recursive: true });

    const tmpRegsPath = join(tmpTree, "apps/shell/src/lib/app-registrations.json");
    const tmpStagedPath = join(tmpTree, "apps/shell/src/lib/app-registrations.staged.json");
    const tmpApprovalsPath = join(tmpTree, "apps/shell/src/lib/app-registration-approvals.json");
    writeFileSync(tmpRegsPath, readFileSync(registrationsPath, "utf8"), "utf8");
    const stagedSourceRaw = !skipStagedUnderOverride && stagedRegistrationsPath && existsSync(stagedRegistrationsPath)
      ? readFileSync(stagedRegistrationsPath, "utf8")
      : "[]\n";
    writeFileSync(tmpStagedPath, stagedSourceRaw, "utf8");
    writeFileSync(tmpApprovalsPath, readFileSync(approvalsPath, "utf8"), "utf8");

    let restoredDigest;
    if (plan.staged === true) {
      // Tighten staged rollback-tree rehearsal (P2 G10): verify exact pre-cleanup staged
      // identity (plan.successor version_id & manifest_digest) before exercising cleanup.
      const preActiveList = JSON.parse(readFileSync(tmpRegsPath, "utf8")).map((e) => AppRegistrationSchema.parse(e));
      const preActiveEntry = preActiveList.find((e) => e.specialist.id === slug);
      if (!preActiveEntry) {
        throw new Error(`rollback_tree_active_missing: slug "${slug}" not in ${tmpRegsPath}`);
      }
      const preActiveDigest = appRegistrationDigest(preActiveEntry);
      if (preActiveDigest !== outgoingDigest) {
        throw new Error(
          `rollback_tree_active_mismatch: pre-cleanup active entry hashes to ${preActiveDigest}, expected outgoing ${outgoingDigest}`,
        );
      }
      const stagedList = JSON.parse(stagedSourceRaw);
      const preStagedEntry = Array.isArray(stagedList) ? stagedList.find((e) => e?.specialist?.id === slug) : null;
      if (!preStagedEntry) {
        throw new Error(
          `rollback_tree_staged_missing: staged rehearsal requires a pre-cleanup staged entry for "${slug}" matching plan successor ${plan.successor.version_id}`,
        );
      }
      const preStagedDigest = appRegistrationDigest(AppRegistrationSchema.parse(preStagedEntry));
      if (preStagedDigest !== plan.successor.manifest_digest) {
        throw new Error(
          `rollback_tree_staged_identity_mismatch: pre-cleanup staged entry hashes to ${preStagedDigest}, expected plan successor ${plan.successor.manifest_digest}`,
        );
      }
      const preApprovals = AppRegistrationApprovalsSchema.parse(JSON.parse(readFileSync(tmpApprovalsPath, "utf8")));
      const preAppApproval = preApprovals.apps.find((a) => a.slug === slug);
      const preActiveApproval = preAppApproval?.versions.find((v) => v.state === "active") ?? null;
      const preStagedApproval = preAppApproval?.versions.find((v) => v.state === "staged") ?? null;
      if (
        !preActiveApproval
        || preActiveApproval.appVersionId !== plan.outgoing.version_id
        || preActiveApproval.digest !== outgoingDigest
      ) {
        throw new Error(
          `rollback_tree_staged_identity_mismatch: pre-cleanup active approval does not match plan outgoing ${plan.outgoing.version_id}`,
        );
      }
      if (
        !preStagedApproval
        || preStagedApproval.appVersionId !== plan.successor.version_id
        || preStagedApproval.digest !== plan.successor.manifest_digest
      ) {
        throw new Error(
          `rollback_tree_staged_identity_mismatch: pre-cleanup staged approval does not match plan successor ${plan.successor.version_id}`,
        );
      }
      const syntheticOutgoingReadback = {
        found: true,
        observed: {
          app: { id: plan.app.id, slug, active_version_id: plan.outgoing.version_id },
          outgoing: { version: { id: plan.outgoing.version_id, manifest_digest: outgoingDigest } },
        },
      };
      unstageRegistration({
        slug,
        plan,
        readback: syntheticOutgoingReadback,
        registrationsPath: tmpRegsPath,
        stagedRegistrationsPath: tmpStagedPath,
        approvalsPath: tmpApprovalsPath,
        markSuperseded: true,
        env,
      });
      const activeList = JSON.parse(readFileSync(tmpRegsPath, "utf8"));
      const activeEntry = activeList.find((e) => e?.specialist?.id === slug);
      if (!activeEntry) {
        throw new Error(`git_rollback_missing_current: slug "${slug}" not in ${tmpRegsPath}`);
      }
      restoredDigest = appRegistrationDigest(AppRegistrationSchema.parse(activeEntry));
      if (restoredDigest !== outgoingDigest) {
        throw new Error(
          `git_rollback_digest_mismatch: active entry hashes to ${restoredDigest}, expected outgoing ${outgoingDigest}`,
        );
      }
    } else if (isFirst) {
      const predRaw = resolvePredecessorJson();
      const revertResult = prepareGitRollbackState({
        slug,
        outgoingVersionId: null,
        successorVersionId: plan.successor.version_id,
        outgoingDigest: null,
        firstActivation: true,
        shellCommit,
        registrationsPath: tmpRegsPath,
        stagedRegistrationsPath: skipStagedUnderOverride ? null : tmpStagedPath,
        approvalsPath: tmpApprovalsPath,
        repoRoot: tmpTree,
        readCommitRegistrations: () => predRaw,
        ignoreStaged: skipStagedUnderOverride,
      });
      restoredDigest = revertResult.restored_digest;
    } else {
      const predRaw = resolvePredecessorJson();
      const revertResult = prepareGitRollbackState({
        slug,
        outgoingVersionId: plan.outgoing.version_id,
        successorVersionId: plan.successor.version_id,
        outgoingDigest,
        shellCommit,
        registrationsPath: tmpRegsPath,
        stagedRegistrationsPath: skipStagedUnderOverride ? null : tmpStagedPath,
        approvalsPath: tmpApprovalsPath,
        repoRoot: tmpTree,
        readCommitRegistrations: () => predRaw,
        ignoreStaged: skipStagedUnderOverride,
      });
      restoredDigest = revertResult.restored_digest;
    }

    const registrationsSha256 = fileSha256Hex(tmpRegsPath);
    const stagedRegistrationsSha256 = fileSha256Hex(tmpStagedPath);
    const approvalsSha256 = fileSha256Hex(tmpApprovalsPath);
    const treeDigest = sha256Hex(
      canonicalJson({
        slug,
        outgoing_version_id: isFirst ? null : plan.outgoing.version_id,
        successor_version_id: plan.successor.version_id,
        restored_digest: restoredDigest,
        ...(isFirst ? { restored_versions_empty: true } : {}),
        registrations_sha256: registrationsSha256,
        ...(plan.staged === true ? { staged_registrations_sha256: stagedRegistrationsSha256 } : {}),
        approvals_sha256: approvalsSha256,
      }),
    );

    // P1 (G5/G10): when verifying an ordinary (non-staged) rollback tree under an
    // active ATUM_APP_REGISTRATIONS_JSON override, tmpStagedPath was intentionally
    // written as [] without reading app-registrations.staged.json. Strip unrelated
    // apps' `state: "staged"` records from the disposable tmpApprovalsPath copy ONLY
    // before invoking the two full-symmetry verification subprocesses, while keeping
    // approvalsSha256/treeDigest bound to the preserved ledger and never mutating
    // committed repository files.
    if (skipStagedUnderOverride) {
      const preservedApprovals = AppRegistrationApprovalsSchema.parse(JSON.parse(readFileSync(tmpApprovalsPath, "utf8")));
      const disposableApprovals = {
        ...preservedApprovals,
        apps: preservedApprovals.apps.map((app) =>
          app.slug === slug
            ? app
            : { ...app, versions: app.versions.filter((v) => v.state !== "staged") },
        ),
      };
      writeFileSync(tmpApprovalsPath, `${JSON.stringify(disposableApprovals, null, 2)}\n`, "utf8");
    }

    const cleanEnv = { ...process.env };
    delete cleanEnv.ATUM_APP_REGISTRATIONS_JSON;

    // Check 1: scripts/app-registration.mjs --check against prepared revert tree
    if (runRegistrationCheck) {
      runRegistrationCheck({ tmpTree, tmpRegsPath, tmpApprovalsPath });
    } else {
      try {
        execFileSync(
          process.execPath,
          [
            "--conditions=react-server",
            "--experimental-strip-types",
            join(tmpTree, "scripts/app-registration.mjs"),
            "--check",
          ],
          { cwd: tmpTree, env: cleanEnv, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
        );
      } catch (error) {
        throw new Error(
          `rollback_tree_registration_check_failed: ${sanitizeSecretText(error?.stderr || error?.message || "check failed")}`,
        );
      }
    }

    // Check 2: app-registration-approvals.test.ts against prepared revert tree
    if (runApprovalsTest) {
      runApprovalsTest({ tmpTree, tmpRegsPath, tmpApprovalsPath });
    } else {
      const vitestBin = join(tmpTree, "apps/shell/node_modules/.bin/vitest");
      if (!existsSync(vitestBin)) {
        throw new Error(`rollback_tree_vitest_missing: ${vitestBin} not found`);
      }
      try {
        execFileSync(
          vitestBin,
          ["run", "src/lib/__tests__/app-registration-approvals.test.ts"],
          {
            cwd: join(tmpTree, "apps/shell"),
            env: cleanEnv,
            encoding: "utf8",
            stdio: ["ignore", "pipe", "pipe"],
          },
        );
      } catch (error) {
        throw new Error(
          `rollback_tree_approvals_test_failed: ${sanitizeSecretText(error?.stderr || error?.stdout || error?.message || "vitest failed")}`,
        );
      }
    }

    return {
      passed: true,
      plan_sha256: planSha256,
      restored_digest: restoredDigest,
      ...(isFirst ? { restored_versions_empty: true } : {}),
      registrations_sha256: registrationsSha256,
      ...(plan.staged === true ? { staged_registrations_sha256: stagedRegistrationsSha256 } : {}),
      approvals_sha256: approvalsSha256,
      tree_digest: treeDigest,
      registration_check_passed: true,
      approvals_test_passed: true,
      checked_at: new Date().toISOString(),
    };
  } finally {
    rmSync(tmpTree, { recursive: true, force: true });
  }
}

/**
 * Validate receipt file existence/format/plan binding and writability BEFORE
 * mutating the database (P1-5).
 */
export function validateReceiptBeforeMutation(receiptPath, planSha256) {
  const dir = dirname(receiptPath);
  mkdirSync(dir, { recursive: true });
  if (existsSync(receiptPath)) {
    let doc;
    try {
      doc = JSON.parse(readFileSync(receiptPath, "utf8"));
    } catch (error) {
      throw new Error(`receipt_invalid: existing receipt at ${receiptPath} is not valid JSON (${error.message})`);
    }
    if (!isPlainObject(doc) || doc.profile !== RECEIPT_PROFILE || !Array.isArray(doc.entries)) {
      throw new Error(`receipt_invalid: existing receipt at ${receiptPath} has unexpected shape`);
    }
    if (doc.plan_sha256 !== planSha256) {
      throw new Error(`receipt_plan_mismatch: existing receipt at ${receiptPath} belongs to a different plan`);
    }
  }
  // Prove directory writability before touching the database
  const probePath = join(dir, `.receipt-write-probe.${process.pid}.${randomUUID()}`);
  try {
    const fd = openSync(probePath, fsConstants.O_CREAT | fsConstants.O_EXCL | fsConstants.O_WRONLY, 0o600);
    closeSync(fd);
    unlinkSync(probePath);
  } catch (error) {
    throw new Error(`receipt_unwritable: cannot write to receipt directory ${dir} (${error?.code ?? error?.message ?? "io_error"})`);
  }
  return true;
}

/**
 * Deterministic per-cycle transition token binding plan digest, operation,
 * from/target version IDs, and cycle index (P1-5).
 */
export function buildTransitionToken({ planSha256, op, fromVersionId, targetVersionId, cycleIndex }) {
  return sha256Hex(
    canonicalJson({
      plan_sha256: planSha256,
      op,
      from_version_id: fromVersionId,
      target_version_id: targetVersionId,
      cycle_index: cycleIndex,
    }),
  );
}

/**
 * Stable DB transition identity derived from the persisted `version_activated`
 * trust event and per-app activation sequence returned by `app-promote-body.sql` (P1-5).
 * Both the original writer (P-1/R-1/P-3) and an overlapping/recovery reader (P-2/R-2)
 * compute the exact same `db_transition_id` for a single DB commit.
 */
export function buildDbTransitionId({
  planSha256,
  appId,
  activeVersionId,
  activationEventId = null,
  activationSeq = null,
}) {
  if (!activationEventId || !Number.isInteger(activationSeq)) {
    return null;
  }
  return sha256Hex(
    canonicalJson({
      plan_sha256: planSha256,
      app_id: appId,
      active_version_id: activeVersionId,
      activation_event_id: activationEventId,
      activation_seq: activationSeq,
    }),
  );
}

/**
 * Compute exact cycle index, recovery status, and unique transition token from
 * existing receipt entries (P1-5). Never confuses a later reapply's lost ack
 * with an earlier cycle's receipt, AND coalesces on `dbTransitionId` so one DB
 * commit is NEVER allocated two cycles even under out-of-order writer/recovery arrival!
 */
export function computeCycleAndRecovery({
  existingEntries,
  planSha256,
  op,
  transition,
  written,
  outgoingVersionId,
  successorVersionId,
  dbTransitionId = null,
}) {
  const entries = Array.isArray(existingEntries) ? existingEntries : [];

  // Reconstruct the last acknowledged state-changing transition from the receipt log.
  let lastConfirmedVersionId = outgoingVersionId;
  let lastCycleIndex = 0;
  let lastCycleToken = null;
  let lastDbTransitionId = null;
  let matchedByDbTransition = null;

  for (const e of entries) {
    if (!e || typeof e !== "object") continue;
    const isCycleOwner = (e.written === true || e.recovered === true) && e.coalesced !== true;
    if (isCycleOwner) {
      const eTarget =
        e.target_version_id !== undefined
          ? e.target_version_id
          : (e.result && Object.hasOwn(e.result, "active_version_id")
              ? e.result.active_version_id
              : (e.op === "promote" || e.op === "activate" ? successorVersionId : outgoingVersionId));
      lastConfirmedVersionId = eTarget;
      lastCycleIndex = Number.isInteger(e.cycle_index) ? e.cycle_index : lastCycleIndex + 1;
      lastCycleToken = typeof e.transition_token === "string" ? e.transition_token : null;
      lastDbTransitionId = typeof e.db_transition_id === "string" ? e.db_transition_id : null;
      if (dbTransitionId && e.db_transition_id === dbTransitionId) {
        matchedByDbTransition = e;
      }
    }
  }

  const isForwardOp = op === "promote" || op === "activate";
  const targetVersionId = isForwardOp ? successorVersionId : outgoingVersionId;
  const expectedFromVersionId = isForwardOp ? outgoingVersionId : successorVersionId;

  // If this exact DB commit (`dbTransitionId`) was already recorded as a cycle (e.g.
  // by an overlapping P-2 recovery or an earlier writer), coalesce onto that cycle
  // rather than allocating a second cycle!
  if (matchedByDbTransition) {
    return {
      recovered: false,
      coalesced: Boolean(written),
      cycle_index: matchedByDbTransition.cycle_index,
      from_version_id: matchedByDbTransition.from_version_id ?? expectedFromVersionId,
      target_version_id: matchedByDbTransition.target_version_id ?? targetVersionId,
      transition_token: null,
      acknowledged_transition_token: matchedByDbTransition.transition_token ?? null,
      db_transition_id: dbTransitionId,
    };
  }

  if (written) {
    const cycleIndex = lastCycleIndex + 1;
    const transitionToken = buildTransitionToken({
      planSha256,
      op,
      fromVersionId: expectedFromVersionId,
      targetVersionId,
      cycleIndex,
    });
    return {
      recovered: false,
      coalesced: false,
      cycle_index: cycleIndex,
      from_version_id: expectedFromVersionId,
      target_version_id: targetVersionId,
      transition_token: transitionToken,
      acknowledged_transition_token: null,
      db_transition_id: dbTransitionId,
    };
  }

  // Verification-only transitions: P-2 (already_promoted), R-2 (already_rolled_back), R-3 (not_applied)
  if (transition === "not_applied") {
    return {
      recovered: false,
      coalesced: false,
      cycle_index: lastCycleIndex,
      from_version_id: outgoingVersionId,
      target_version_id: outgoingVersionId,
      transition_token: null,
      acknowledged_transition_token: lastCycleToken,
      db_transition_id: dbTransitionId,
    };
  }

  // If the DB is at `targetVersionId` but the receipt has NOT acknowledged this DB transition
  // (either lastConfirmedVersionId !== targetVersionId OR a new db_transition_id appeared),
  // the most recent transition to `targetVersionId` lost its ack!
  const dbTransitionChanged = Boolean(dbTransitionId && lastDbTransitionId && dbTransitionId !== lastDbTransitionId);
  // F-5 proves a committed disable even if this machine has no receipt yet.
  // Its target and the initial pin are both null, so pin comparison alone loses that acknowledgement.
  const unrecordedDisable = transition === "already_first_rolled_back" && dbTransitionId && !lastDbTransitionId;
  const recovered = lastConfirmedVersionId !== targetVersionId || dbTransitionChanged || Boolean(unrecordedDisable);
  if (recovered) {
    const cycleIndex = lastCycleIndex + 1;
    const transitionToken = buildTransitionToken({
      planSha256,
      op,
      fromVersionId: lastConfirmedVersionId === targetVersionId ? expectedFromVersionId : lastConfirmedVersionId,
      targetVersionId,
      cycleIndex,
    });
    return {
      recovered: true,
      coalesced: false,
      cycle_index: cycleIndex,
      from_version_id: lastConfirmedVersionId === targetVersionId ? expectedFromVersionId : lastConfirmedVersionId,
      target_version_id: targetVersionId,
      transition_token: transitionToken,
      acknowledged_transition_token: null,
      db_transition_id: dbTransitionId,
    };
  }

  return {
    recovered: false,
    coalesced: false,
    cycle_index: lastCycleIndex,
    from_version_id: targetVersionId,
    target_version_id: targetVersionId,
    transition_token: null,
    acknowledged_transition_token: lastCycleToken,
    db_transition_id: dbTransitionId,
  };
}

function isPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error?.code === "EPERM";
  }
}

function withReceiptFileLock(receiptPath, fn, { timeoutMs = 10_000, staleMs = 30_000 } = {}) {
  const dir = dirname(receiptPath);
  mkdirSync(dir, { recursive: true });
  const lockPath = `${receiptPath}.lock`;
  const deadline = Date.now() + timeoutMs;
  let acquired = false;

  while (!acquired) {
    try {
      const fd = openSync(lockPath, fsConstants.O_CREAT | fsConstants.O_EXCL | fsConstants.O_WRONLY, 0o600);
      try {
        const payload = JSON.stringify({ pid: process.pid, created_at: new Date().toISOString() });
        writeSync(fd, `${payload}\n`, 0, "utf8");
        fsyncSync(fd);
      } finally {
        closeSync(fd);
      }
      acquired = true;
    } catch (error) {
      if (error?.code !== "EEXIST") throw error;
      // Check for stale lock from a dead process
      try {
        const st = statSync(lockPath);
        if (Date.now() - st.mtimeMs > staleMs) {
          let dead = true;
          try {
            const info = JSON.parse(readFileSync(lockPath, "utf8"));
            if (isPidAlive(info?.pid)) dead = false;
          } catch {
            // Unparseable stale lock -> eligible for cleanup
          }
          if (dead) {
            try {
              unlinkSync(lockPath);
            } catch {
              // Another waiter may have already removed it
            }
            continue;
          }
        }
      } catch {
        // Lock disappeared between EEXIST and statSync; retry immediately
        continue;
      }
      if (Date.now() >= deadline) {
        throw new Error(`receipt_lock_timeout: could not acquire exclusive receipt lock ${lockPath}`);
      }
      sleepSync(15);
    }
  }

  try {
    return fn();
  } finally {
    try {
      unlinkSync(lockPath);
    } catch {
      // Ignore cleanup error
    }
  }
}

/**
 * Async exclusive lockfile (`O_CREAT | O_EXCL`) held across the entire
 * `(SQL transition -> postcommit catalog verification -> look -> receipt append)`
 * critical section for a target/plan so overlapping retries cannot interleave (P1-5).
 */
export async function withPromotionLock(receiptPath, asyncFn, { timeoutMs = 30_000, staleMs = 60_000 } = {}) {
  const dir = dirname(receiptPath);
  mkdirSync(dir, { recursive: true });
  const lockPath = `${receiptPath}.lock`;
  const deadline = Date.now() + timeoutMs;
  let acquired = false;

  while (!acquired) {
    try {
      const fd = openSync(lockPath, fsConstants.O_CREAT | fsConstants.O_EXCL | fsConstants.O_WRONLY, 0o600);
      try {
        const payload = JSON.stringify({ pid: process.pid, created_at: new Date().toISOString() });
        writeSync(fd, `${payload}\n`, 0, "utf8");
        fsyncSync(fd);
      } finally {
        closeSync(fd);
      }
      acquired = true;
    } catch (error) {
      if (error?.code !== "EEXIST") throw error;
      try {
        const st = statSync(lockPath);
        if (Date.now() - st.mtimeMs > staleMs) {
          let dead = true;
          try {
            const info = JSON.parse(readFileSync(lockPath, "utf8"));
            if (isPidAlive(info?.pid)) dead = false;
          } catch {
            // Unparseable stale lock -> eligible for cleanup
          }
          if (dead) {
            try {
              unlinkSync(lockPath);
            } catch {
              // Another waiter may have already removed it
            }
            continue;
          }
        }
      } catch {
        continue;
      }
      if (Date.now() >= deadline) {
        throw new Error(`promotion_lock_timeout: could not acquire exclusive promotion lock ${lockPath}`);
      }
      await new Promise((resolveDelay) => setTimeout(resolveDelay, 15));
    }
  }

  try {
    return await asyncFn();
  } finally {
    try {
      unlinkSync(lockPath);
    } catch {
      // Ignore cleanup error
    }
  }
}

function atomicWriteDurableJson(filePath, obj) {
  const dir = dirname(filePath);
  const tmpPath = join(dir, `.receipt.tmp.${process.pid}.${randomUUID()}`);
  const payload = `${JSON.stringify(obj, null, 2)}\n`;
  let fd;
  try {
    fd = openSync(tmpPath, fsConstants.O_CREAT | fsConstants.O_EXCL | fsConstants.O_WRONLY, 0o600);
    writeSync(fd, payload, 0, "utf8");
    fsyncSync(fd);
    closeSync(fd);
    fd = undefined;
    renameSync(tmpPath, filePath);
    try {
      const dirFd = openSync(dir, fsConstants.O_RDONLY);
      try {
        fsyncSync(dirFd);
      } finally {
        closeSync(dirFd);
      }
    } catch {
      // Directory fsync is best-effort on platforms/filesystems that reject it.
    }
  } catch (error) {
    if (fd !== undefined) {
      try {
        closeSync(fd);
      } catch {
        // Ignore
      }
    }
    try {
      if (existsSync(tmpPath)) unlinkSync(tmpPath);
    } catch {
      // Ignore
    }
    throw error;
  }
}

/**
 * Append-only durable receipt writer (§3.1, §3.2, P1-5):
 * serialized with an exclusive lockfile (`O_CREAT | O_EXCL`), atomic temp write,
 * `fsyncSync`, and `renameSync` so concurrent writers lose zero entries.
 */
export function appendReceipt(receiptPath, planSha256, entry, lockOptions = {}) {
  return withReceiptFileLock(
    receiptPath,
    () => {
      let doc;
      if (existsSync(receiptPath)) {
        doc = JSON.parse(readFileSync(receiptPath, "utf8"));
        if (!isPlainObject(doc) || doc.profile !== RECEIPT_PROFILE || !Array.isArray(doc.entries)) {
          throw new Error(`receipt_invalid: existing receipt at ${receiptPath} has unexpected shape`);
        }
        if (doc.plan_sha256 !== planSha256) {
          throw new Error(`receipt_plan_mismatch: existing receipt at ${receiptPath} belongs to a different plan`);
        }
        doc = {
          ...doc,
          entries: [...doc.entries, entry],
        };
      } else {
        doc = {
          profile: RECEIPT_PROFILE,
          plan_sha256: planSha256,
          entries: [entry],
        };
      }
      atomicWriteDurableJson(receiptPath, doc);
      return doc;
    },
    lockOptions,
  );
}

/**
 * Atomically compute cycle/recovery token AND append the receipt entry under one lock (P1-5).
 */
export function recordReceiptAtomically({
  receiptPath,
  planSha256,
  op,
  transition,
  written,
  outgoingVersionId,
  successorVersionId,
  dbTransitionId = null,
  alreadyLocked = false,
  buildEntry,
  lockOptions = {},
}) {
  const run = () => {
    let existingDoc = null;
    if (existsSync(receiptPath)) {
      existingDoc = JSON.parse(readFileSync(receiptPath, "utf8"));
      if (!isPlainObject(existingDoc) || existingDoc.profile !== RECEIPT_PROFILE || !Array.isArray(existingDoc.entries)) {
        throw new Error(`receipt_invalid: existing receipt at ${receiptPath} has unexpected shape`);
      }
      if (existingDoc.plan_sha256 !== planSha256) {
        throw new Error(`receipt_plan_mismatch: existing receipt at ${receiptPath} belongs to a different plan`);
      }
    }
    const existingEntries = existingDoc ? existingDoc.entries : [];
    const cycleInfo = computeCycleAndRecovery({
      existingEntries,
      planSha256,
      op,
      transition,
      written,
      outgoingVersionId,
      successorVersionId,
      dbTransitionId,
    });
    const entry = buildEntry(cycleInfo);
    const nextDoc = {
      profile: RECEIPT_PROFILE,
      plan_sha256: planSha256,
      entries: [...existingEntries, entry],
    };
    atomicWriteDurableJson(receiptPath, nextDoc);
    return { doc: nextDoc, entry, cycleInfo };
  };
  return alreadyLocked ? run() : withReceiptFileLock(receiptPath, run, lockOptions);
}

/**
 * Run `scripts/sql/app-promote-readback.sql` read-only with bound variables and libpq env credentials.
 */
export function runReadback({
  dbUrl,
  appId = "",
  slug = "",
  lifecycleSourceVersionId = "",
  successorVersionId = "",
  draftVersionId = "",
  includeFirstContext = false,
  readbackSqlPath = DEFAULT_SQL_READBACK_PATH,
  execFileSyncImpl = execFileSync,
}) {
  const readbackSql = readFileSync(readbackSqlPath, "utf8");
  const script = [
    "\\o /dev/null",
    "SELECT set_config('app_promotion.app_id', :'app_id', false),",
    "       set_config('app_promotion.slug', :'slug', false),",
    "       set_config('app_promotion.lifecycle_source_version_id', :'lifecycle_source_version_id', false),",
    "       set_config('app_promotion.successor_version_id', :'successor_version_id', false),",
    "       set_config('app_promotion.draft_version_id', :'draft_version_id', false),",
    "       set_config('app_promotion.include_first_context', :'include_first_context', false);",
    "\\o",
    readbackSql,
  ].join("\n");

  let stdout;
  try {
    stdout = runPsql({
      dbUrl,
      args: [
        "-X",
        "-q",
        "-A",
        "-t",
        "-v",
        "ON_ERROR_STOP=1",
        "-v",
        `app_id=${appId}`,
        "-v",
        `slug=${slug}`,
        "-v",
        `lifecycle_source_version_id=${lifecycleSourceVersionId}`,
        "-v",
        `successor_version_id=${successorVersionId}`,
        "-v",
        `draft_version_id=${draftVersionId}`,
        "-v",
        `include_first_context=${includeFirstContext ? "true" : ""}`,
      ],
      input: script,
      execFileSyncImpl,
    });
  } catch (error) {
    throw new Error(`readback_failed: ${error.message}`);
  }

  const trimmed = stdout.trim();
  if (!trimmed) {
    throw new Error("readback_failed: psql returned empty output");
  }
  try {
    return JSON.parse(trimmed);
  } catch (error) {
    throw new Error(`readback_parse_failed: ${error.message}`);
  }
}

/**
 * Execute the bound SQL promotion body via psql in either `rollback` or `commit` mode.
 */
export function runBoundSql({
  dbUrl,
  plan,
  expectTransition,
  mode,
  bodySqlPath = defaultSqlBodyPathForPlan(plan),
  execFileSyncImpl = execFileSync,
  // Registry inputs (Wave B, B5). `planSha256` is the SHA-256 of the unsigned plan file's
  // exact bytes; a caller holding only the parsed plan gets the digest of its JSON text.
  // `registry` carries the operation id and the approval for this transition (see
  // `resolveRegistryExecution`); without it the body records an unsigned rehearsal and
  // the database refuses the COMMIT.
  planSha256 = sha256Hex(JSON.stringify(plan)),
  registry = null,
}) {
  assertPlanDigestEquality(plan);
  const registryVariables = registryExecutionVariables({ planSha256, registry });
  const bodySql = readFileSync(bodySqlPath, "utf8");
  const actualBodySha = sha256Hex(bodySql);
  if (plan.sql_body_sha256 !== actualBodySha) {
    throw new Error(
      `sql_body_sha256_mismatch: plan pins ${plan.sql_body_sha256}, current ${bodySqlPath} hashes to ${actualBodySha}`,
    );
  }
  const renderedSql = renderBoundExecutionSql({ bodySql, mode, registry });
  if (mode === "rollback") {
    verifyRehearsalTextIsRollbackOnly(renderedSql);
  }

  let stdout;
  try {
    stdout = runPsql({
      dbUrl,
      args: [
        "-X",
        "-v",
        "ON_ERROR_STOP=1",
        "-P",
        "pager=off",
        "-P",
        "format=unaligned",
        "-P",
        "footer=off",
        "-v",
        `plan_json=${JSON.stringify(plan)}`,
        "-v",
        `expect_transition=${expectTransition}`,
        ...registryVariables.flatMap((variable) => ["-v", variable]),
      ],
      input: renderedSql,
      execFileSyncImpl,
    });
  } catch (error) {
    throw new Error(`sql_execution_failed: ${error.message}`);
  }

  const lines = stdout
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.length > 0);
  const finalTag = lines.at(-1) ?? null;
  const resultLine = lines.find((line) => line.startsWith("__ATUM_PROMOTE_RESULT__="));
  if (!resultLine) {
    throw new Error(`sql_result_missing: promotion_result marker absent from psql output (final_tag=${String(finalTag)})`);
  }
  const result = JSON.parse(resultLine.slice("__ATUM_PROMOTE_RESULT__=".length));

  return {
    renderedSql,
    finalTag,
    result,
  };
}

/**
 * Extract the Supabase project target from a Postgres DB URL so `--look` imports
 * can NEVER write to a different Supabase project/environment than the pin DB (P1-4).
 */
export function extractSupabaseProjectRefFromDbUrl(dbUrl) {
  const conn = parseDatabaseUrl(dbUrl);
  const host = String(conn.host ?? "").trim().replace(/^\[|\]$/gu, "").toLowerCase();
  const user = String(conn.user ?? "").trim();

  const directMatch = host.match(/^db\.([a-z0-9]{20})\.supabase\.co$/u);
  if (directMatch) {
    return { kind: "supabase_hosted", projectRef: directMatch[1], host };
  }
  if (host.endsWith(".pooler.supabase.com")) {
    const poolerUserMatch = user.match(/^[^.]+\.([a-z0-9]{20})$/u);
    if (poolerUserMatch) {
      return { kind: "supabase_hosted", projectRef: poolerUserMatch[1], host };
    }
  }
  if (isLoopbackHost(host)) {
    return { kind: "loopback", projectRef: null, host };
  }
  return { kind: "unknown_remote", projectRef: null, host };
}

/**
 * Bind the `--look` importer target to the exact same Supabase project / environment
 * as the pin DB URL BEFORE invoking the importer (P1-4).
 */
export function assertLookTargetMatchesDbUrl({
  dbUrl,
  lookProjectRef = null,
  supabaseUrl = null,
}) {
  const dbTarget = extractSupabaseProjectRefFromDbUrl(dbUrl);
  let lookTarget;
  if (supabaseUrl && typeof supabaseUrl === "string") {
    let parsed;
    try {
      parsed = new URL(supabaseUrl);
    } catch {
      throw new Error(`look_target_mismatch: invalid look Supabase URL "${sanitizeSecretText(supabaseUrl)}"`);
    }
    const host = parsed.hostname.toLowerCase();
    const hostedMatch = host.match(/^([a-z0-9]{20})\.supabase\.co$/u);
    if (hostedMatch) {
      lookTarget = { kind: "supabase_hosted", projectRef: hostedMatch[1], host };
    } else if (isLoopbackHost(host)) {
      lookTarget = { kind: "loopback", projectRef: null, host };
    } else {
      lookTarget = { kind: "unknown_remote", projectRef: null, host };
    }
  } else if (lookProjectRef && typeof lookProjectRef === "string") {
    lookTarget = { kind: "supabase_hosted", projectRef: lookProjectRef.trim().toLowerCase(), host: `${lookProjectRef.trim().toLowerCase()}.supabase.co` };
  } else {
    throw new Error("look_target_mismatch: unable to determine look importer target environment");
  }

  if (dbTarget.kind === "supabase_hosted") {
    if (lookTarget.kind !== "supabase_hosted" || lookTarget.projectRef !== dbTarget.projectRef) {
      throw new Error(
        `look_target_mismatch: pin DB targets Supabase project "${dbTarget.projectRef}", refusing look import targeting "${lookTarget.projectRef ?? lookTarget.kind}"`,
      );
    }
    return { dbTarget, lookTarget, projectRef: dbTarget.projectRef };
  }

  if (dbTarget.kind === "loopback") {
    if (lookTarget.kind !== "loopback") {
      throw new Error(
        `look_target_mismatch: pin DB is loopback (${dbTarget.host}), refusing remote look import targeting "${lookTarget.projectRef ?? lookTarget.host}"`,
      );
    }
    return { dbTarget, lookTarget, projectRef: null };
  }

  throw new Error(
    `look_target_mismatch: cannot prove look importer target matches unrecognized remote pin DB host "${dbTarget.host || "(empty)"}"`,
  );
}

/**
 * Read the current live catalog look pack head for an app via `atum.look_pack_for_apps` (P1-4).
 */
export function readLiveLookHead({ dbUrl, appId, execFileSyncImpl = execFileSync }) {
  const script = [
    "SELECT atum.look_pack_for_apps(ARRAY[:'app_id'::uuid])::text;",
  ].join("\n");
  const stdout = runPsql({
    dbUrl,
    args: ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-v", `app_id=${appId}`],
    input: script,
    execFileSyncImpl,
  });
  const trimmed = stdout.trim();
  if (!trimmed) return null;
  const rows = JSON.parse(trimmed);
  if (!Array.isArray(rows)) return null;
  const match = rows.find((r) => r && r.app_id === appId);
  return match?.look ?? null;
}

/**
 * Read BOTH the live published look head (`atum.look_pack_for_apps`) AND any existing
 * `pending_review` look submissions (`atum.look_pack_pending_reviews`) for `appId`
 * from the SAME target database (P1-4).
 */
export function readLookPackDbState({ dbUrl, appId, execFileSyncImpl = execFileSync }) {
  const script = `
    SELECT jsonb_build_object(
      'published', (
        SELECT elem -> 'look'
        FROM jsonb_array_elements(atum.look_pack_for_apps(ARRAY[:'app_id'::uuid])) elem
        WHERE elem ->> 'app_id' = :'app_id'
        LIMIT 1
      ),
      'pending_reviews', COALESCE((
        SELECT jsonb_agg(elem ORDER BY (elem ->> 'version')::integer DESC)
        FROM jsonb_array_elements(atum.look_pack_pending_reviews()) elem
        WHERE elem ->> 'publisher_kind' = 'app'
          AND elem ->> 'app_id' = :'app_id'
      ), '[]'::jsonb)
    )::text;
  `;
  const stdout = runPsql({
    dbUrl,
    args: ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-v", `app_id=${appId}`],
    input: script,
    execFileSyncImpl,
  });
  const trimmed = stdout.trim();
  if (!trimmed) {
    return { published: null, pending_reviews: [] };
  }
  const parsed = JSON.parse(trimmed);
  return {
    published: isPlainObject(parsed?.published) ? parsed.published : null,
    pending_reviews: Array.isArray(parsed?.pending_reviews) ? parsed.pending_reviews : [],
  };
}

function computeExpectedLookHeadDigest(candidatePack, targetHead) {
  if (!candidatePack) return null;
  if (
    candidatePack.profile === "atum.look-pack/1"
    && targetHead
    && typeof targetHead.pack_id === "string"
    && Number.isInteger(targetHead.version)
  ) {
    return lookPackDigest({
      ...candidatePack,
      pack_id: targetHead.pack_id,
      version: targetHead.version,
    });
  }
  return typeof candidatePack.digest === "string" ? candidatePack.digest : null;
}

function findMatchingPendingReview(candidatePack, pendingReviews, appliedPack = null) {
  if (!Array.isArray(pendingReviews)) return null;
  for (const row of pendingReviews) {
    if (!isPlainObject(row)) continue;
    const publishedObj = isPlainObject(row.published) ? row.published : row;
    const packId = row.pack_id ?? publishedObj.pack_id ?? null;
    const version = Number.isInteger(row.version) ? row.version : (Number.isInteger(publishedObj.version) ? publishedObj.version : null);
    const digest = typeof publishedObj.digest === "string" ? publishedObj.digest : (typeof row.digest === "string" ? row.digest : null);
    if (!digest) continue;
    const targetRef = { pack_id: packId, version };
    const expectedDigest = computeExpectedLookHeadDigest(candidatePack, targetRef);
    if (!expectedDigest || digest !== expectedDigest) continue;
    if (appliedPack?.digest && digest !== appliedPack.digest) continue;
    if (appliedPack?.version !== undefined && version !== null && version !== appliedPack.version) continue;
    return { pack_id: packId, version, digest };
  }
  return null;
}

/**
 * Idempotent & verified `--look` handler with same-target binding (P1-4):
 *   1. Refuses immediately if the look importer target does not match the pin DB project/environment.
 *   2. Dry-runs the look pack locally.
 *   3. Reads BOTH published head (`atum.look_pack_for_apps`) AND `pending_review` submissions
 *      (`atum.look_pack_pending_reviews`) from the SAME target DB BEFORE importing:
 *      - Published head matches target digest -> `already_published` (skip import).
 *      - Pending submission matches target digest -> `already_pending_review` (skip import;
 *        DO NOT resubmit another version or re-upload blobs; never claim `published`).
 *   4. Otherwise runs import bound to the SAME target project, then re-reads BOTH published head
 *      and pending reviews from the SAME target DB and reports `published` or `pending_review`
 *      honestly (or `not_applied` on mismatch).
 */
export function applyLookPackIdempotent({
  slug,
  appId,
  packPath,
  dbUrl,
  targetDigest = null,
  lookProjectRef = null,
  supabaseUrl = null,
  repoRoot = REPO_ROOT,
  dryRunLook = null,
  readLookState = null,
  readLookHead = null,
  applyLook = null,
}) {
  try {
    // 1. Same-target binding BEFORE dry-run or import (P1-4)
    const effectiveLookProjectRef =
      lookProjectRef
      ?? (supabaseUrl ? null : (applyLook ? null : DEFAULT_SUPABASE_PROD_PROJECT_REF));
    const effectiveSupabaseUrl =
      supabaseUrl
      ?? (effectiveLookProjectRef === null && applyLook && extractSupabaseProjectRefFromDbUrl(dbUrl).kind === "loopback"
        ? "http://127.0.0.1:54321"
        : null);
    const binding = assertLookTargetMatchesDbUrl({
      dbUrl,
      lookProjectRef: effectiveLookProjectRef,
      supabaseUrl: effectiveSupabaseUrl,
    });
    if (!applyLook && !binding.projectRef) {
      throw new Error(
        "look_target_requires_supabase_project_ref: refusing to invoke production look-pack wrapper for a loopback pin DB without a bound Supabase project ref",
      );
    }

    const digestArgs = targetDigest ? ["--manifest-digest", targetDigest] : [];
    const dryRunOutput = dryRunLook
      ? dryRunLook({ slug, packPath, targetDigest })
      : JSON.parse(
          execFileSync(
            process.execPath,
            [
              "--conditions=react-server",
              "--experimental-strip-types",
              resolve(repoRoot, "scripts/look-pack.mjs"),
              "import",
              "--app",
              slug,
              "--pack",
              packPath,
              ...digestArgs,
            ],
            { cwd: repoRoot, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
          ),
        );
    const candidatePack = dryRunOutput?.pack ?? null;
    if (!candidatePack || typeof candidatePack !== "object") {
      return {
        status: "not_applied",
        state: "dry_run_failed",
        published: false,
        message: "promotion live, look dry-run returned no published pack preview",
        imported: false,
      };
    }

    const getState =
      readLookState
      ?? (readLookHead
        ? () => ({ published: readLookHead(), pending_reviews: [] })
        : () => readLookPackDbState({ dbUrl, appId }));

    const preState = getState() ?? { published: null, pending_reviews: [] };
    const prePublished = preState.published ?? null;
    if (prePublished && typeof prePublished.digest === "string") {
      const expectedPreDigest = computeExpectedLookHeadDigest(candidatePack, prePublished);
      if (expectedPreDigest && prePublished.digest === expectedPreDigest) {
        return {
          status: "already_published",
          state: "published",
          published: true,
          pack: packPath,
          verified_digest: prePublished.digest,
          pack_id: prePublished.pack_id ?? null,
          version: prePublished.version ?? null,
          imported: false,
        };
      }
    }

    const prePendingMatch = findMatchingPendingReview(candidatePack, preState.pending_reviews);
    if (prePendingMatch) {
      return {
        status: "already_pending_review",
        state: "pending_review",
        published: false,
        pack: packPath,
        verified_digest: prePendingMatch.digest,
        pack_id: prePendingMatch.pack_id ?? null,
        version: prePendingMatch.version ?? null,
        imported: false,
        message: "matching look submission is already pending_review (skipped duplicate import)",
      };
    }

    const applyOutput = applyLook
      ? applyLook({ slug, packPath, projectRef: binding.projectRef, targetDigest })
      : JSON.parse(
          execFileSync(
            "bash",
            [
              resolve(repoRoot, "scripts/ops/with-shell-prod-env.sh"),
              "--project-ref",
              binding.projectRef,
              "--",
              process.execPath,
              "--conditions=react-server",
              "--experimental-strip-types",
              resolve(repoRoot, "scripts/look-pack.mjs"),
              "import",
              "--app",
              slug,
              "--pack",
              packPath,
              ...digestArgs,
              "--apply",
            ],
            { cwd: repoRoot, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
          ),
        );
    const appliedPack = applyOutput?.pack ?? null;
    const importerState = applyOutput?.state?.state ?? null;

    const postState = getState() ?? { published: null, pending_reviews: [] };
    const postPublished = postState.published ?? null;
    if (postPublished && typeof postPublished.digest === "string" && importerState !== "pending_review") {
      const expectedPostDigest = computeExpectedLookHeadDigest(candidatePack, postPublished);
      const matchesCandidate = Boolean(expectedPostDigest && postPublished.digest === expectedPostDigest);
      const matchesApplied = !appliedPack?.digest || postPublished.digest === appliedPack.digest;
      if (matchesCandidate && matchesApplied) {
        return {
          status: "published",
          state: "published",
          published: true,
          pack: packPath,
          verified_digest: postPublished.digest,
          pack_id: postPublished.pack_id ?? null,
          version: postPublished.version ?? null,
          imported: true,
        };
      }
    }

    const postPendingMatch = findMatchingPendingReview(candidatePack, postState.pending_reviews, appliedPack);
    if (postPendingMatch) {
      return {
        status: "pending_review",
        state: "pending_review",
        published: false,
        pack: packPath,
        verified_digest: postPendingMatch.digest,
        pack_id: postPendingMatch.pack_id ?? null,
        version: postPendingMatch.version ?? null,
        imported: true,
        message: "look pack submitted and recorded as pending_review (awaiting review; not yet published)",
      };
    }

    return {
      status: "not_applied",
      state: "mismatch",
      published: false,
      message: "promotion live, look state mismatch after import",
      expected_digest: appliedPack?.digest ?? computeExpectedLookHeadDigest(candidatePack, postPublished) ?? null,
      observed_digest: postPublished?.digest ?? null,
      imported: true,
    };
  } catch (error) {
    return {
      status: "not_applied",
      state: "error",
      published: false,
      message: "promotion live, look not applied",
      error: sanitizeSecretText(error?.stderr || error?.message || String(error)),
      imported: false,
    };
  }
}

/**
 * Generic PL/pgSQL seeder for a disposable local PG17 database from `plan.observed` (P1-2).
 * Uses synthetic credentials under the same IDs (never production secrets).
 */
const LOCAL_REHEARSAL_SEED_SQL = `
BEGIN;
SELECT set_config('app_promotion.seed_plan', :'plan_json', true);
DO $seed$
DECLARE
  v_plan jsonb := current_setting('app_promotion.seed_plan', false)::jsonb;
  v_obs jsonb := v_plan -> 'observed';
  v_app jsonb := v_obs -> 'app';
  v_out jsonb := v_obs -> 'outgoing';
  v_out_ver jsonb := v_out -> 'version';
  v_app_id uuid := (v_app ->> 'id')::uuid;
  v_slug text := v_app ->> 'slug';
  v_out_id uuid := (v_out_ver ->> 'id')::uuid;
  v_bot jsonb := v_obs -> 'bot';
  v_lc_src jsonb := v_obs -> 'lifecycle_source';
  v_rec jsonb;
  v_other_id uuid;
  v_other_ver uuid;
  v_other_slug text;
  v_principal_id uuid;
  v_bot_state text;
  v_handle text;
  v_raw_transport text;
BEGIN
  IF current_database() NOT LIKE 'atum_rehearse_%' THEN
    RAISE EXCEPTION 'refused:seed_requires_ephemeral_rehearsal_db: current_database=% is not a rehearsal-owned ephemeral database', current_database();
  END IF;

  -- The cascade reaches the insert-only registry tables (0651), whose triggers refuse any
  -- TRUNCATE. This database is rehearsal-owned and about to be reseeded from the plan, so
  -- the triggers are set aside for this one statement only.
  PERFORM set_config('session_replication_role', 'replica', true);
  TRUNCATE atum.apps, atum_private.roster_policy CASCADE;
  PERFORM set_config('session_replication_role', 'origin', true);

  -- Seed observed.other_apps with synthetic slugs & versions
  FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_obs -> 'other_apps', '[]'::jsonb))
  LOOP
    v_other_id := (v_rec ->> 'id')::uuid;
    v_other_ver := NULLIF(v_rec ->> 'active_version_id', '')::uuid;
    v_other_slug := 'other-' || replace(v_other_id::text, '-', '');
    INSERT INTO atum.apps (id, slug, display_name, verification_tier, status, disabled_reason, launch_policy)
    VALUES (v_other_id, v_other_slug, v_other_slug, 'verified', 'disabled', 'rehearsal_other', 'disabled');
    IF v_other_ver IS NOT NULL THEN
      INSERT INTO atum.app_versions (
        id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
        manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
      ) VALUES (
        v_other_ver, v_other_id, v_other_slug || '-v1+registration.' || repeat('a', 12),
        'remote', 'https://' || v_other_slug || '.example.test', 0,
        repeat('a', 64), repeat('b', 64), 'approved', 'passed', repeat('c', 64)
      );
      UPDATE atum.apps SET status = 'active', active_version_id = v_other_ver WHERE id = v_other_id;
    END IF;
  END LOOP;

  -- Seed target app (initially disabled so all 6 declarations register before first activation)
  INSERT INTO atum.apps (id, slug, display_name, verification_tier, status, disabled_reason, launch_policy)
  VALUES (v_app_id, v_slug, v_slug, v_app ->> 'verification_tier', 'disabled', 'rehearsal_seed', 'disabled');

  -- Seed synthetic credentials under exact observed IDs (zero production secrets)
  FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_obs -> 'credentials', '[]'::jsonb))
  LOOP
    INSERT INTO atum.app_service_credentials (id, app_id, direction, secret_hash, scopes, not_before, revoked_at)
    VALUES (
      (v_rec ->> 'id')::uuid,
      v_app_id,
      v_rec ->> 'direction',
      encode(sha256(convert_to('synthetic-rehearsal-cred:' || (v_rec ->> 'id'), 'UTF8')), 'hex'),
      (SELECT COALESCE(array_agg(s ORDER BY s), '{}'::text[]) FROM jsonb_array_elements_text(v_rec -> 'scopes') s),
      clock_timestamp() - interval '1 hour',
      CASE WHEN COALESCE((v_rec ->> 'usable')::boolean, true) THEN NULL ELSE clock_timestamp() - interval '1 minute' END
    );
  END LOOP;

  -- Seed outgoing version
  INSERT INTO atum.app_versions (
    id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
    manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
  ) VALUES (
    v_out_id,
    v_app_id,
    v_out_ver ->> 'version',
    v_out_ver ->> 'runtime_kind',
    v_out_ver ->> 'runtime_base_url',
    (v_out_ver ->> 'protocol_version')::integer,
    v_out_ver ->> 'manifest_digest',
    v_out_ver ->> 'config_digest',
    v_out_ver ->> 'status',
    v_out_ver ->> 'conformance_status',
    v_out_ver ->> 'conformance_evidence_digest'
  );

  -- Outgoing 6 declarations
  INSERT INTO atum.app_claim_return_uris (app_id, app_version_id, return_uri)
  SELECT v_app_id, v_out_id, u
  FROM jsonb_array_elements_text(COALESCE(v_out -> 'return_uris', '[]'::jsonb)) u;

  IF jsonb_typeof(v_out -> 'lifecycle') = 'object' THEN
    INSERT INTO atum.app_lifecycle_endpoints (
      app_id, app_version_id, issuer, audience, delivery_url, credential_id, accepted_profiles, enabled
    ) VALUES (
      v_app_id,
      v_out_id,
      v_out -> 'lifecycle' ->> 'issuer',
      v_out -> 'lifecycle' ->> 'audience',
      v_out -> 'lifecycle' ->> 'delivery_url',
      (v_out -> 'lifecycle' ->> 'credential_id')::uuid,
      (SELECT COALESCE(array_agg(ap ORDER BY ap), '{}'::text[]) FROM jsonb_array_elements_text(v_out -> 'lifecycle' -> 'accepted_profiles') ap),
      false
    );
  END IF;

  IF jsonb_typeof(v_out -> 'launch') = 'object' THEN
    IF (v_out -> 'launch' ->> 'profile') = 'atum.app-launch/1' THEN
      PERFORM atum.register_app_launch_endpoint(
        v_app_id,
        v_out_id,
        v_out -> 'launch' ->> 'path',
        (SELECT COALESCE(array_agg(r ORDER BY ord), '{}'::text[]) FROM jsonb_array_elements_text(v_out -> 'launch' -> 'session_route_ids') WITH ORDINALITY AS t(r, ord)),
        atum.app_launch_declaration_digest(
          v_app_id,
          v_out_id,
          v_out -> 'launch' ->> 'path',
          (SELECT COALESCE(array_agg(r ORDER BY ord), '{}'::text[]) FROM jsonb_array_elements_text(v_out -> 'launch' -> 'session_route_ids') WITH ORDINALITY AS t(r, ord))
        )
      );
    ELSE
      PERFORM atum.register_bot_panel_launch(
        v_app_id,
        v_out_id,
        v_out -> 'launch' ->> 'path',
        (SELECT COALESCE(array_agg(r ORDER BY ord), '{}'::text[]) FROM jsonb_array_elements_text(v_out -> 'launch' -> 'session_route_ids') WITH ORDINALITY AS t(r, ord)),
        v_out -> 'launch' ->> 'approved_audience',
        COALESCE((v_out -> 'launch' ->> 'embed_host')::boolean, false)
      );
    END IF;
  END IF;

  FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_out -> 'network_origins', '[]'::jsonb))
  LOOP
    PERFORM atum.register_app_version_network_origin(
      v_app_id,
      v_out_id,
      v_rec ->> 'origin',
      (SELECT COALESCE(array_agg(k ORDER BY k), '{}'::text[]) FROM jsonb_array_elements_text(v_rec -> 'kinds') k)
    );
  END LOOP;

  INSERT INTO atum.app_version_action_capabilities (
    app_version_id, app_id, action_kind, action_domain, executor_kind, policy_expires_at
  )
  SELECT
    v_out_id,
    v_app_id,
    item ->> 'action_kind',
    item ->> 'action_domain',
    item ->> 'executor_kind',
    (item ->> 'policy_expires_at')::timestamptz
  FROM jsonb_array_elements(COALESCE(v_out -> 'action_capabilities', '[]'::jsonb)) item;

  IF jsonb_typeof(v_out -> 'panel') = 'object' THEN
    PERFORM atum.register_app_panel(v_app_id, v_out_id, v_out -> 'panel');
  END IF;

  -- Activate outgoing version and restore app status/policy/eligibility
  UPDATE atum.apps
  SET status = v_app ->> 'status', active_version_id = v_out_id
  WHERE id = v_app_id;

  IF COALESCE((v_bot ->> 'launch_eligible')::boolean, false) THEN
    PERFORM atum.configure_app_launch_eligibility(v_app_id, true, 'local rehearsal seed', COALESCE((v_bot ->> 'cohort_gated')::boolean, false));
  END IF;
  IF (v_app ->> 'launch_policy') IS DISTINCT FROM 'disabled' THEN
    PERFORM atum.configure_app_launch_policy(v_app_id, v_app ->> 'launch_policy');
  END IF;

  IF jsonb_typeof(v_out -> 'lifecycle') = 'object' AND COALESCE((v_out -> 'lifecycle' ->> 'enabled')::boolean, false) THEN
    UPDATE atum.app_lifecycle_endpoints SET enabled = true WHERE app_id = v_app_id AND app_version_id = v_out_id;
  END IF;
  IF jsonb_typeof(v_out -> 'launch') = 'object' AND COALESCE((v_out -> 'launch' ->> 'enabled')::boolean, false) THEN
    UPDATE atum.app_launch_endpoints SET enabled = true WHERE app_id = v_app_id AND app_version_id = v_out_id;
  END IF;

  -- Alternate lifecycle_source version if distinct from outgoing
  IF jsonb_typeof(v_lc_src) = 'object' AND (v_lc_src ->> 'version_id')::uuid <> v_out_id THEN
    INSERT INTO atum.app_versions (
      id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
      manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
    ) VALUES (
      (v_lc_src ->> 'version_id')::uuid,
      v_app_id,
      v_slug || '-lcsrc+registration.' || repeat('d', 12),
      v_out_ver ->> 'runtime_kind',
      v_out_ver ->> 'runtime_base_url',
      (v_out_ver ->> 'protocol_version')::integer,
      repeat('d', 64), repeat('e', 64), 'approved', 'passed', repeat('f', 64)
    );
    INSERT INTO atum.app_lifecycle_endpoints (
      app_id, app_version_id, issuer, audience, delivery_url, credential_id, accepted_profiles, enabled
    ) VALUES (
      v_app_id,
      (v_lc_src ->> 'version_id')::uuid,
      v_lc_src -> 'lifecycle' ->> 'issuer',
      v_lc_src -> 'lifecycle' ->> 'audience',
      v_lc_src -> 'lifecycle' ->> 'delivery_url',
      (v_lc_src -> 'lifecycle' ->> 'credential_id')::uuid,
      (SELECT COALESCE(array_agg(ap ORDER BY ap), '{}'::text[]) FROM jsonb_array_elements_text(v_lc_src -> 'lifecycle' -> 'accepted_profiles') ap),
      COALESCE((v_lc_src -> 'lifecycle' ->> 'enabled')::boolean, false)
    );
  END IF;

  -- Seed bot / device / bot_api_apps / roster_policy
  IF COALESCE((v_bot ->> 'exists')::boolean, false) THEN
    v_principal_id := gen_random_uuid();
    INSERT INTO atum.principals (id, kind, state) VALUES (v_principal_id, 'app', 'active');
    v_bot_state := COALESCE(NULLIF(v_bot ->> 'window_bot_state', ''), v_bot ->> 'state');
    v_handle := replace(COALESCE(v_bot ->> 'slug', v_slug), '-', '_') || '_bot';
    INSERT INTO atum_private.app_bots (
      app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name,
      avatar_path, avatar_sha256, direct_profile, group_profile, disclosure_version,
      open_route, purchase_route, state
    ) VALUES (
      v_app_id,
      COALESCE(v_bot ->> 'slug', v_slug),
      v_principal_id,
      CASE WHEN COALESCE((v_bot ->> 'matrix_bound')::boolean, true) THEN 'https://mas.rehearsal.test' ELSE NULL END,
      CASE WHEN COALESCE((v_bot ->> 'matrix_bound')::boolean, true) THEN 'bot_' || COALESCE(v_bot ->> 'slug', v_slug) ELSE NULL END,
      CASE WHEN COALESCE((v_bot ->> 'matrix_bound')::boolean, true) THEN '@' || v_handle || ':rehearsal.test' ELSE NULL END,
      v_handle,
      COALESCE(v_bot ->> 'slug', v_slug),
      '/specialists/' || v_slug || '.png',
      repeat('2', 64),
      'atum.turn-memory/1',
      'atum.turn-room/1',
      COALESCE((v_bot ->> 'disclosure_version')::integer, 1),
      COALESCE(v_bot ->> 'open_route', 'chat'),
      COALESCE(v_bot ->> 'purchase_route', 'chat'),
      v_bot_state
    );
    IF COALESCE((v_bot ->> 'device_generation_present')::boolean, true) THEN
      INSERT INTO atum_private.app_bot_devices (app_id, generation, device_id)
      VALUES (v_app_id, 1, 'REHEARSALDEV1');
    END IF;
  END IF;

  v_raw_transport := COALESCE(v_bot ->> 'raw_bot_api_transport_mode', v_bot ->> 'transport_mode', 'none');
  IF v_raw_transport IN ('bot_api', 'legacy_turn') AND COALESCE((v_bot ->> 'exists')::boolean, false) THEN
    INSERT INTO atum_private.bot_api_apps (app_id, bot_id, transport_mode, access_revoked_at)
    VALUES (
      v_app_id,
      v_app_id,
      v_raw_transport,
      CASE WHEN COALESCE((v_bot ->> 'access_revoked')::boolean, false) THEN clock_timestamp() ELSE NULL END
    );
  END IF;

  FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_bot -> 'roster', '[]'::jsonb))
  LOOP
    INSERT INTO atum_private.roster_policy (
      entry_kind, entry_id, audience, roster_default, roster_order, roster_state, reason, updated_by
    ) VALUES (
      'app',
      v_app_id::text,
      v_rec ->> 'audience',
      (v_rec ->> 'roster_default')::boolean,
      (v_rec ->> 'roster_order')::integer,
      v_rec ->> 'roster_state',
      'local rehearsal seed',
      'app-promote-rehearse'
    );
  END LOOP;
END;
$seed$;
COMMIT;
`;

const LOCAL_FIRST_REHEARSAL_SEED_SQL = `
BEGIN;
SELECT set_config('app_promotion.seed_plan', :'plan_json', true);
DO $seed_first$
DECLARE
  v_plan jsonb := current_setting('app_promotion.seed_plan', false)::jsonb;
  v_obs jsonb := v_plan -> 'observed';
  v_app jsonb := v_plan -> 'app';
  v_draft jsonb := v_plan -> 'source_draft';
  v_prior jsonb := v_plan -> 'prior';
  v_bot jsonb := v_plan -> 'bot';
  v_app_id uuid := (v_app ->> 'id')::uuid;
  v_slug text := v_app ->> 'slug';
  v_rec jsonb;
  v_other_id uuid;
  v_other_ver uuid;
  v_other_slug text;
  v_principal_id uuid;
  v_handle text;
  v_raw_transport text;
BEGIN
  IF current_database() NOT LIKE 'atum_rehearse_%' THEN
    RAISE EXCEPTION 'refused:seed_requires_ephemeral_rehearsal_db: current_database=% is not a rehearsal-owned ephemeral database', current_database();
  END IF;

  -- The cascade reaches the insert-only registry tables (0651), whose triggers refuse any
  -- TRUNCATE. This database is rehearsal-owned and about to be reseeded from the plan, so
  -- the triggers are set aside for this one statement only.
  PERFORM set_config('session_replication_role', 'replica', true);
  TRUNCATE atum.apps, atum_private.roster_policy CASCADE;
  PERFORM set_config('session_replication_role', 'origin', true);

  -- Seed observed.other_apps with synthetic slugs & versions
  FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_obs -> 'other_apps', '[]'::jsonb))
  LOOP
    v_other_id := (v_rec ->> 'id')::uuid;
    v_other_ver := NULLIF(v_rec ->> 'active_version_id', '')::uuid;
    v_other_slug := 'other-' || replace(v_other_id::text, '-', '');
    INSERT INTO atum.apps (id, slug, display_name, verification_tier, status, disabled_reason, launch_policy)
    VALUES (v_other_id, v_other_slug, v_other_slug, 'verified', 'disabled', 'rehearsal_other', 'disabled');
    IF v_other_ver IS NOT NULL THEN
      INSERT INTO atum.app_versions (
        id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
        manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
      ) VALUES (
        v_other_ver, v_other_id, v_other_slug || '-v1+registration.' || repeat('a', 12),
        'remote', 'https://' || v_other_slug || '.example.test', 0,
        repeat('a', 64), repeat('b', 64), 'approved', 'passed', repeat('c', 64)
      );
      UPDATE atum.apps SET status = 'active', active_version_id = v_other_ver WHERE id = v_other_id;
    END IF;
  END LOOP;

  -- Seed target disabled, unpinned app matching plan.prior
  INSERT INTO atum.apps (id, slug, display_name, verification_tier, status, disabled_reason, launch_policy)
  VALUES (
    v_app_id,
    v_slug,
    v_slug,
    v_prior ->> 'verification_tier',
    'disabled',
    'rehearsal_first_seed',
    v_prior ->> 'launch_policy'
  );

  -- Seed source_draft version (exact draft, untested, never approved/retired/activated)
  INSERT INTO atum.app_versions (
    id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
    manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
  ) VALUES (
    (v_draft ->> 'id')::uuid,
    v_app_id,
    v_draft ->> 'version',
    v_draft ->> 'runtime_kind',
    v_draft ->> 'runtime_base_url',
    (v_draft ->> 'protocol_version')::integer,
    v_draft ->> 'manifest_digest',
    v_draft ->> 'config_digest',
    'draft',
    'untested',
    NULL
  );

  -- Seed exact live scoped credentials under synthetic hashes (zero production secrets)
  FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_plan -> 'credentials', '[]'::jsonb))
  LOOP
    INSERT INTO atum.app_service_credentials (id, app_id, direction, secret_hash, scopes, not_before, revoked_at)
    VALUES (
      (v_rec ->> 'id')::uuid,
      v_app_id,
      v_rec ->> 'direction',
      encode(sha256(convert_to('synthetic-first-rehearsal-cred:' || (v_rec ->> 'id'), 'UTF8')), 'hex'),
      (SELECT COALESCE(array_agg(s ORDER BY s), '{}'::text[]) FROM jsonb_array_elements_text(v_rec -> 'scopes') s),
      clock_timestamp() - interval '1 hour',
      NULL
    );
  END LOOP;

  -- Seed paused bot + published unretired current device
  v_principal_id := gen_random_uuid();
  INSERT INTO atum.principals (id, kind, state) VALUES (v_principal_id, 'app', 'active');
  v_handle := replace(COALESCE(v_bot ->> 'slug', v_slug), '-', '_') || '_bot';
  INSERT INTO atum_private.app_bots (
    app_id, slug, principal, issuer, mas_user, matrix_user, handle, display_name,
    avatar_path, avatar_sha256, guest_enabled, direct_profile, group_profile,
    groups_enabled, retrieval_enabled, disclosure_version,
    open_route, purchase_route, state, acceptance_principals
  ) VALUES (
    v_app_id,
    v_bot ->> 'slug',
    v_principal_id,
    v_bot ->> 'issuer',
    'bot_' || (v_bot ->> 'slug'),
    v_bot ->> 'matrix_user',
    v_handle,
    v_slug,
    '/specialists/' || v_slug || '.png',
    repeat('2', 64),
    (v_bot ->> 'guest_enabled')::boolean,
    v_bot ->> 'direct_profile',
    'atum.turn-room/1',
    (v_bot ->> 'groups_enabled')::boolean,
    (v_bot ->> 'retrieval_enabled')::boolean,
    (v_bot ->> 'disclosure_version')::integer,
    v_bot ->> 'open_route',
    v_bot ->> 'purchase_route',
    'paused',
    COALESCE(
      (SELECT array_agg(ap::uuid ORDER BY ap::uuid) FROM jsonb_array_elements_text(COALESCE(v_bot -> 'acceptance_principals', '[]'::jsonb)) ap),
      '{}'::uuid[]
    )
  );

  INSERT INTO atum_private.app_bot_devices (
    app_id, generation, device_id, ed25519, curve25519, published_at, retired_at
  ) VALUES (
    v_app_id,
    1,
    v_bot ->> 'device_id',
    repeat('A', 43),
    repeat('B', 43),
    clock_timestamp() - interval '5 minutes',
    NULL
  );

  v_raw_transport := COALESCE(v_bot ->> 'raw_bot_api_transport_mode', 'none');
  IF v_raw_transport IN ('bot_api', 'legacy_turn') THEN
    INSERT INTO atum_private.bot_api_apps (app_id, bot_id, transport_mode, access_revoked_at)
    VALUES (v_app_id, v_app_id, v_raw_transport, NULL);
  END IF;

  -- Seed prior roster rows
  FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_prior -> 'roster', '[]'::jsonb))
  LOOP
    INSERT INTO atum_private.roster_policy (
      entry_kind, entry_id, audience, roster_default, roster_order, roster_state, reason, updated_by
    ) VALUES (
      'app',
      v_app_id::text,
      v_rec ->> 'audience',
      (v_rec ->> 'roster_default')::boolean,
      (v_rec ->> 'roster_order')::integer,
      v_rec ->> 'roster_state',
      'local first rehearsal seed',
      'app-promote-rehearse'
    );
  END LOOP;
END;
$seed_first$;
COMMIT;
`;

/**
 * Seed a rehearsal-owned ephemeral local PG17 database (`atum_rehearse_*`) directly
 * from `plan` (P0, P1-2, P1b). Refuses any non-loopback or non-ephemeral DB!
 */
export function seedLocalRehearsalDatabase({ dbUrl, plan }) {
  assertPlanDigestEquality(plan);
  const endpoint = normalizeDbEndpoint(dbUrl);
  if (!endpoint.loopback) {
    throw new Error(
      `local_rehearsal_non_loopback: refusing to seed non-loopback host "${endpoint.rawHost || "(empty)"}"`,
    );
  }
  if (!EPHEMERAL_REHEARSAL_DB_RE.test(endpoint.database)) {
    throw new Error(
      `refused:seed_requires_ephemeral_rehearsal_db: refusing to seed non-ephemeral database "${endpoint.database}"`,
    );
  }
  const seedSql = plan.kind === "first" ? LOCAL_FIRST_REHEARSAL_SEED_SQL : LOCAL_REHEARSAL_SEED_SQL;
  runPsql({
    dbUrl,
    args: ["-X", "-q", "-v", "ON_ERROR_STOP=1", "-v", `plan_json=${JSON.stringify(plan)}`],
    input: seedSql,
  });
}

function snapshotFirstRestoredStateSql(dbUrl, appId, versionId) {
  return JSON.parse(
    runPsql({
      dbUrl,
      args: [
        "-X",
        "-q",
        "-A",
        "-t",
        "-v",
        "ON_ERROR_STOP=1",
        "-v",
        `app_id=${appId}`,
        "-v",
        `ver_id=${versionId}`,
      ],
      input: `
        SELECT jsonb_build_object(
          'app', (
            SELECT jsonb_build_object(
              'status', a.status,
              'active_version_id', a.active_version_id,
              'launch_policy', a.launch_policy,
              'verification_tier', a.verification_tier,
              'disabled_at_set', (a.disabled_at IS NOT NULL),
              'disabled_reason_set', (a.disabled_reason IS NOT NULL)
            )
            FROM atum.apps a WHERE a.id = :'app_id'::uuid
          ),
          'eligibility_count', (
            SELECT count(*)::integer FROM atum.app_launch_eligible_apps WHERE app_id = :'app_id'::uuid
          ),
          'cohort_count', (
            SELECT count(*)::integer FROM atum.app_launch_cohort_members WHERE app_id = :'app_id'::uuid
          ),
          'bot_state', (
            SELECT b.state FROM atum_private.app_bots b WHERE b.app_id = :'app_id'::uuid
          ),
          'roster', COALESCE(
            (
              SELECT jsonb_agg(
                jsonb_build_object(
                  'audience', rp.audience,
                  'roster_default', rp.roster_default,
                  'roster_order', rp.roster_order,
                  'roster_state', rp.roster_state
                )
                ORDER BY rp.audience
              )
              FROM atum_private.roster_policy rp
              WHERE rp.entry_kind = 'app' AND rp.entry_id = :'app_id'
            ),
            '[]'::jsonb
          ),
          'enabled_launch_endpoints', (
            SELECT count(*)::integer FROM atum.app_launch_endpoints WHERE app_id = :'app_id'::uuid AND enabled
          ),
          'successor_launch_enabled', (
            SELECT l.enabled FROM atum.app_launch_endpoints l WHERE l.app_id = :'app_id'::uuid AND l.app_version_id = :'ver_id'::uuid LIMIT 1
          ),
          'successor_lifecycle_enabled', (
            SELECT e.enabled FROM atum.app_lifecycle_endpoints e WHERE e.app_id = :'app_id'::uuid AND e.app_version_id = :'ver_id'::uuid LIMIT 1
          ),
          'successor_first_activated_at', (
            SELECT to_char(v.first_activated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
            FROM atum.app_versions v WHERE v.id = :'ver_id'::uuid AND v.app_id = :'app_id'::uuid
          ),
          'activation_event_count', (
            SELECT count(*)::integer FROM atum.app_trust_events
            WHERE app_id = :'app_id'::uuid AND app_version_id = :'ver_id'::uuid AND event_type = 'version_activated'
          ),
          'launch_declaration', atum.app_launch_declaration(:'app_id'::uuid),
          'network_declaration', atum.app_network_declaration(:'app_id'::uuid),
          'panel_declaration', atum.app_panel_declaration(:'app_id'::uuid)
        )::text;
      `,
    }).trim(),
  );
}

function snapshotVersionDeclarationsSql(dbUrl, versionId) {
  return runPsql({
    dbUrl,
    args: ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-v", `ver_id=${versionId}`],
    input: `
      SELECT jsonb_build_object(
        'version', (
          SELECT jsonb_build_object(
            'id', v.id, 'version', v.version, 'manifest_digest', v.manifest_digest,
            'first_activated_at', to_char(v.first_activated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
          )
          FROM atum.app_versions v WHERE v.id = :'ver_id'::uuid
        ),
        'return_uris', (SELECT COALESCE(jsonb_agg(r.return_uri ORDER BY r.return_uri), '[]'::jsonb) FROM atum.app_claim_return_uris r WHERE r.app_version_id = :'ver_id'::uuid),
        'lifecycle', (SELECT jsonb_build_object('issuer', e.issuer, 'audience', e.audience, 'delivery_url', e.delivery_url, 'credential_id', e.credential_id, 'accepted_profiles', e.accepted_profiles, 'enabled', e.enabled) FROM atum.app_lifecycle_endpoints e WHERE e.app_version_id = :'ver_id'::uuid),
        'launch', (SELECT jsonb_build_object('profile', l.launch_profile, 'path', l.path, 'routes', l.session_route_ids, 'audience', l.approved_audience, 'embed', l.embed_host, 'enabled', l.enabled, 'digest', l.declaration_digest) FROM atum.app_launch_endpoints l WHERE l.app_version_id = :'ver_id'::uuid),
        'network', (SELECT COALESCE(jsonb_agg(jsonb_build_object('origin', o.origin, 'kinds', o.kinds) ORDER BY o.origin), '[]'::jsonb) FROM atum.app_version_network_origins o WHERE o.app_version_id = :'ver_id'::uuid),
        'caps', (SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', c.action_kind, 'domain', c.action_domain, 'exec', c.executor_kind, 'exp', c.policy_expires_at) ORDER BY c.action_kind), '[]'::jsonb) FROM atum.app_version_action_capabilities c WHERE c.app_version_id = :'ver_id'::uuid),
        'panel', (SELECT p.panel FROM atum.app_panels p WHERE p.app_version_id = :'ver_id'::uuid)
      )::text;
    `,
  }).trim();
}

function findFreeTcpPort() {
  return new Promise((resolvePort, reject) => {
    const srv = createServer();
    srv.unref();
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      const port = typeof addr === "object" && addr ? addr.port : 0;
      srv.close(() => resolvePort(port));
    });
  });
}

function resolvePg17BinDir() {
  for (const candidate of [
    process.env.PG_BIN,
    process.env.POSTGRES17_BIN,
    "/opt/homebrew/opt/postgresql@17/bin",
    "/usr/local/opt/postgresql@17/bin",
  ]) {
    if (candidate && existsSync(join(candidate, "initdb")) && existsSync(join(candidate, "pg_ctl"))) {
      return candidate;
    }
  }
  return null;
}

/**
 * Run the plan-specific local PG17 sequence seeded from `plan.observed`:
 *   apply (P-1) -> retry (P-2) -> rollback (R-1) -> retry (R-2) -> reapply (P-3)
 * and verify byte-identical successor declarations across reapply (P0, P1-2).
 *
 * ALWAYS executes strictly inside a fresh rehearsal-owned ephemeral database
 * (`atum_rehearse_<random16hex>`):
 *   - Rejects any non-loopback or target-colliding `--local-db-url` / `--local-template-db-url`
 *     BEFORE executing any SQL.
 *   - Clones any loopback template DB via `CREATE DATABASE "atum_rehearse_<rand>" TEMPLATE ...`
 *     so the caller's template DB is NEVER truncated or modified, and drops the ephemeral DB
 *     with `DROP DATABASE IF EXISTS ... WITH (FORCE)` in `finally`.
 *   - Or spawns a disposable PG17 cluster in `mkdtemp`, creates `atum_rehearse_<rand>`,
 *     replays migrations, runs the sequence, and stops/removes the cluster in `finally`.
 */
export async function runPlanSpecificLocalSequence({
  plan,
  planSha256,
  bodySqlPath = defaultSqlBodyPathForPlan(plan),
  localDbUrl = null,
  localTemplateDbUrl = null,
  targetDbUrl = null,
  repoRoot = REPO_ROOT,
  // Registration documents by digest (Wave B, B5): the sequence commits, so each insert
  // binds an approval and each bind needs the bytes its manifest_digest names.
  registryDocuments = null,
}) {
  assertPlanDigestEquality(plan);
  const sequenceDocuments = registryDocuments
    ?? documentsFromRegistrationFiles([DEFAULT_REGISTRATIONS_PATH, DEFAULT_STAGED_REGISTRATIONS_PATH]);
  // Every commit in the sequence is a real promotion transaction: it carries its own
  // operation id and a throwaway approval, resolved the way apply resolves the real one.
  const commitStep = (dbUrl, expectTransition) => runBoundSql({
    dbUrl,
    plan,
    expectTransition,
    mode: "commit",
    bodySqlPath,
    planSha256,
    registry: localRegistryMaterial({
      dbUrl,
      plan,
      planSha256,
      expectTransition,
      bodySqlPath,
      documents: sequenceDocuments,
      runBound: runBoundSql,
    }),
  });
  if (localDbUrl && localTemplateDbUrl && localDbUrl !== localTemplateDbUrl) {
    throw new Error("local_rehearsal_ambiguous_flags: pass at most one of --local-db-url or --local-template-db-url");
  }
  const templateSourceUrl = localTemplateDbUrl ?? localDbUrl;
  if (templateSourceUrl) {
    assertSafeLocalRehearsalDbUrl(templateSourceUrl, targetDbUrl);
  }

  let ephemeralDbUrl = null;
  let tempDbName = null;
  let templateAdminUrl = null;
  let spawnedPgDir = null;
  let spawnedPgBin = null;

  try {
    tempDbName = `atum_rehearse_${randomUUID().replaceAll("-", "").slice(0, 16)}`;

    if (templateSourceUrl) {
      const tpl = new URL(templateSourceUrl);
      const tplEndpoint = normalizeDbEndpoint(templateSourceUrl);
      const tplDbName = tplEndpoint.database;
      const maintenanceDb = tplDbName === "postgres" ? "template1" : "postgres";
      const adminUrl = new URL(templateSourceUrl);
      adminUrl.pathname = `/${maintenanceDb}`;
      templateAdminUrl = adminUrl.toString();
      const escapedTplDb = tplDbName.replaceAll('"', '""');
      runPsql({
        dbUrl: templateAdminUrl,
        args: ["-X", "-q", "-v", "ON_ERROR_STOP=1"],
        input: `CREATE DATABASE "${tempDbName}" TEMPLATE "${escapedTplDb}";`,
      });
      const cloned = new URL(templateSourceUrl);
      cloned.pathname = `/${tempDbName}`;
      ephemeralDbUrl = cloned.toString();
    } else {
      const pgBin = resolvePg17BinDir();
      if (!pgBin) {
        throw new Error(
          "local_pg17_unavailable: PostgreSQL 17 binaries not found (set PG_BIN or pass --local-db-url / --local-template-db-url)",
        );
      }
      spawnedPgBin = pgBin;
      spawnedPgDir = mkdtempSync(join(tmpdir(), "atum-rehearse-pg17-"));
      const dataDir = join(spawnedPgDir, "data");
      const port = await findFreeTcpPort();
      execFileSync(join(pgBin, "initdb"), ["-D", dataDir, "-A", "trust", "--no-locale", "-E", "UTF8", "-U", "postgres"], {
        env: { ...process.env, LC_ALL: "C" },
        stdio: ["ignore", "pipe", "pipe"],
      });
      execFileSync(
        join(pgBin, "pg_ctl"),
        ["-D", dataDir, "-l", join(spawnedPgDir, "start.log"), "-o", `-h 127.0.0.1 -p ${port} -c timezone=UTC`, "-w", "start"],
        { env: { ...process.env, LC_ALL: "C" }, stdio: ["ignore", "pipe", "pipe"] },
      );
      const maintenanceUrl = `postgresql://postgres@127.0.0.1:${port}/postgres`;
      runPsql({
        dbUrl: maintenanceUrl,
        args: ["-X", "-q", "-v", "ON_ERROR_STOP=1"],
        input: `CREATE DATABASE "${tempDbName}";`,
      });
      ephemeralDbUrl = `postgresql://postgres@127.0.0.1:${port}/${tempDbName}`;
      runPsql({
        dbUrl: ephemeralDbUrl,
        args: ["-X", "-q", "-v", "ON_ERROR_STOP=1"],
        input: readFileSync(resolve(repoRoot, "scripts/cloud-native-bootstrap.sql"), "utf8"),
      });
      const migDir = resolve(repoRoot, "supabase/migrations");
      const migFiles = readdirSync(migDir)
        .filter((f) => /^[0-9]{4}_.*\.sql$/u.test(f))
        .sort();
      for (const file of migFiles) {
        let sqlText = readFileSync(join(migDir, file), "utf8");
        if (file === "0013_specialist_turn_dispatch.sql") {
          sqlText = sqlText
            .replace(/^create extension if not exists pg_net .*$/gmu, "")
            .replace(/^create extension if not exists pg_cron;$/gmu, "");
        }
        runPsql({
          dbUrl: ephemeralDbUrl,
          args: ["-X", "-q", "-1", "-v", "ON_ERROR_STOP=1"],
          input: sqlText,
        });
      }
    }

    // Seed rehearsal-owned ephemeral DB from this exact plan
    seedLocalRehearsalDatabase({ dbUrl: ephemeralDbUrl, plan });

    if (plan.kind === "first") {
      // Execute full first-activation sequence (§3.8): F-1 -> F-2 -> F-4 -> F-5 -> F-3
      const f1 = commitStep(ephemeralDbUrl, "first_activate");
      if (f1.result.transition !== "first_activate" || f1.result.written !== true) {
        throw new Error("local_sequence_failed: F-1 first_activate did not commit cleanly");
      }
      const snapAfterF1 = snapshotVersionDeclarationsSql(ephemeralDbUrl, plan.successor.version_id);
      const firstActivatedAt = JSON.parse(snapAfterF1).version?.first_activated_at ?? null;
      if (!firstActivatedAt) {
        throw new Error("local_sequence_failed: F-1 did not stamp first_activated_at");
      }

      const f2 = commitStep(ephemeralDbUrl, "already_first_activated");
      if (f2.result.transition !== "already_first_activated" || f2.result.written !== false) {
        throw new Error("local_sequence_failed: F-2 already_first_activated did not verify cleanly");
      }

      const f4 = commitStep(ephemeralDbUrl, "first_rollback");
      if (f4.result.transition !== "first_rollback" || f4.result.written !== true) {
        throw new Error("local_sequence_failed: F-4 first_rollback did not commit cleanly");
      }

      // Prove restored snapshot row-by-row with activated history intact (§3.8)
      const restoredSnap = snapshotFirstRestoredStateSql(ephemeralDbUrl, plan.app.id, plan.successor.version_id);
      const restoredOk =
        restoredSnap.app?.status === "disabled"
        && restoredSnap.app?.active_version_id === null
        && restoredSnap.app?.launch_policy === "disabled"
        && restoredSnap.app?.verification_tier === plan.restored.verification_tier
        && restoredSnap.app?.disabled_at_set === true
        && restoredSnap.app?.disabled_reason_set === true
        && restoredSnap.eligibility_count === 0
        && restoredSnap.cohort_count === 0
        && restoredSnap.bot_state === "paused"
        && canonicalJson(restoredSnap.roster) === canonicalJson(plan.restored.roster)
        && restoredSnap.enabled_launch_endpoints === 0
        && (plan.expected.launch.state === "absent"
          ? restoredSnap.successor_launch_enabled === null
          : restoredSnap.successor_launch_enabled === false)
        && (plan.expected.lifecycle === null
          ? restoredSnap.successor_lifecycle_enabled === null
          : restoredSnap.successor_lifecycle_enabled === false)
        && restoredSnap.launch_declaration === null
        && restoredSnap.network_declaration === null
        && restoredSnap.panel_declaration === null;
      if (!restoredOk) {
        throw new Error(`local_sequence_failed: F-4 restored snapshot row-by-row check failed: ${JSON.stringify(restoredSnap)}`);
      }
      const retainedHistoryOk =
        restoredSnap.successor_first_activated_at === firstActivatedAt
        && restoredSnap.activation_event_count >= 1;
      if (!retainedHistoryOk) {
        throw new Error("local_sequence_failed: F-4 did not preserve activated version history");
      }

      const f5 = commitStep(ephemeralDbUrl, "already_first_rolled_back");
      if (f5.result.transition !== "already_first_rolled_back" || f5.result.written !== false) {
        throw new Error("local_sequence_failed: F-5 already_first_rolled_back did not verify cleanly");
      }

      const f3 = commitStep(ephemeralDbUrl, "first_reactivate");
      if (f3.result.transition !== "first_reactivate" || f3.result.written !== true) {
        throw new Error("local_sequence_failed: F-3 first_reactivate did not commit cleanly");
      }
      const snapAfterF3 = snapshotVersionDeclarationsSql(ephemeralDbUrl, plan.successor.version_id);
      const reactivateByteIdentical = snapAfterF3 === snapAfterF1;
      if (!reactivateByteIdentical) {
        throw new Error("local_sequence_failed: F-3 reactivate successor declarations or first_activated_at differed from F-1");
      }
      if (plan.expected.lifecycle !== null && f3.result.lifecycle_enabled !== true) {
        throw new Error("local_sequence_failed: F-3 did not re-enable lifecycle endpoint");
      }
      if (plan.expected.launch.state === "enabled" && (f3.result.launch_enabled !== true || !f3.result.launch_declaration)) {
        throw new Error("local_sequence_failed: F-3 did not restore enabled launch endpoint and active projection");
      }

      return {
        passed: true,
        plan_sha256: planSha256,
        sql_body_sha256: plan.sql_body_sha256,
        seeded_from_observed: true,
        ephemeral_database: tempDbName,
        template_untouched: true,
        transitions: [...EXPECTED_FIRST_LOCAL_SEQUENCE_TRANSITIONS],
        restored_snapshot_verified: restoredOk,
        retained_history_verified: retainedHistoryOk,
        reactivate_byte_identical: reactivateByteIdentical,
        executed_at: new Date().toISOString(),
      };
    }

    // Execute full successor sequence: P-1 -> P-2 -> R-1 -> R-2 -> P-3
    const p1 = commitStep(ephemeralDbUrl, "promote_insert");
    if (p1.result.transition !== "promote_insert" || p1.result.written !== true) {
      throw new Error("local_sequence_failed: P-1 promote_insert did not commit cleanly");
    }
    const snapAfterP1 = snapshotVersionDeclarationsSql(ephemeralDbUrl, plan.successor.version_id);

    const p2 = commitStep(ephemeralDbUrl, "already_promoted");
    if (p2.result.transition !== "already_promoted" || p2.result.written !== false) {
      throw new Error("local_sequence_failed: P-2 already_promoted did not verify cleanly");
    }

    const r1 = commitStep(ephemeralDbUrl, "rollback_repin");
    if (r1.result.transition !== "rollback_repin" || r1.result.written !== true) {
      throw new Error("local_sequence_failed: R-1 rollback_repin did not commit cleanly");
    }

    const r2 = commitStep(ephemeralDbUrl, "already_rolled_back");
    if (r2.result.transition !== "already_rolled_back" || r2.result.written !== false) {
      throw new Error("local_sequence_failed: R-2 already_rolled_back did not verify cleanly");
    }

    const p3 = commitStep(ephemeralDbUrl, "promote_repin");
    if (p3.result.transition !== "promote_repin" || p3.result.written !== true) {
      throw new Error("local_sequence_failed: P-3 promote_repin did not commit cleanly");
    }
    const snapAfterP3 = snapshotVersionDeclarationsSql(ephemeralDbUrl, plan.successor.version_id);
    const reapplyByteIdentical = snapAfterP3 === snapAfterP1;
    if (!reapplyByteIdentical) {
      throw new Error("local_sequence_failed: reapply (P-3) successor declarations were not byte-identical to P-1");
    }

    return {
      passed: true,
      plan_sha256: planSha256,
      sql_body_sha256: plan.sql_body_sha256,
      seeded_from_observed: true,
      ephemeral_database: tempDbName,
      template_untouched: true,
      transitions: [...EXPECTED_LOCAL_SEQUENCE_TRANSITIONS],
      reapply_byte_identical: reapplyByteIdentical,
      executed_at: new Date().toISOString(),
    };
  } finally {
    if (tempDbName && templateAdminUrl) {
      try {
        runPsql({
          dbUrl: templateAdminUrl,
          args: ["-X", "-q", "-v", "ON_ERROR_STOP=1"],
          input: `DROP DATABASE IF EXISTS "${tempDbName}" WITH (FORCE);`,
        });
      } catch {
        // Best-effort cleanup
      }
    }
    if (spawnedPgDir && spawnedPgBin) {
      try {
        execFileSync(join(spawnedPgBin, "pg_ctl"), ["-D", join(spawnedPgDir, "data"), "-m", "immediate", "stop"], {
          stdio: "ignore",
        });
      } catch {
        // Ignore stop error
      }
      rmSync(spawnedPgDir, { recursive: true, force: true });
    }
  }
}

function parseCliArgs(argv) {
  const positionals = [];
  const flags = {};
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (!arg.startsWith("--")) {
      positionals.push(arg);
      continue;
    }
    const eqIndex = arg.indexOf("=");
    if (eqIndex !== -1) {
      const key = arg.slice(2, eqIndex);
      flags[key] = arg.slice(eqIndex + 1);
      continue;
    }
    const key = arg.slice(2);
    const next = argv[i + 1];
    const booleanFlags = new Set([
      "pause",
      "provider-unchanged",
      "provider-changed",
      "no-panel",
      "no-lifecycle",
      "embed",
      "no-embed",
      "first",
      "stage",
      "dry-run",
      "no-write-repo",
      "prepare-git-revert",
      "new-operation",
      "json",
      "help",
    ]);
    if (booleanFlags.has(key) || next === undefined || next.startsWith("--")) {
      flags[key] = true;
    } else {
      flags[key] = next;
      i += 1;
    }
  }
  return { positionals, flags };
}

function defaultLabelPrefix(outgoingLabel, slug) {
  if (typeof outgoingLabel === "string" && outgoingLabel.includes("+registration.")) {
    return outgoingLabel.split("+registration.")[0];
  }
  return `${slug}-v1`;
}

function formatDateYyyymmdd(date = new Date()) {
  const yyyy = date.getUTCFullYear();
  const mm = String(date.getUTCMonth() + 1).padStart(2, "0");
  const dd = String(date.getUTCDate()).padStart(2, "0");
  return `${yyyy}${mm}${dd}`;
}

function defaultSiblingPath(planPath, suffix) {
  if (planPath.endsWith(".plan.json")) {
    return `${planPath.slice(0, -".plan.json".length)}.${suffix}.json`;
  }
  return `${planPath}.${suffix}.json`;
}

function toRepoRelativeDocsPath(filePath, repoRoot = REPO_ROOT) {
  const abs = resolve(filePath);
  return relative(repoRoot, abs).replaceAll("\\", "/");
}

function parseCsvList(value) {
  if (!value || value === true) return [];
  return String(value)
    .split(",")
    .map((s) => s.trim())
    .filter((s) => s.length > 0);
}

/**
 * Build a promotion plan object (pure, reusable by CLI and unit tests).
 */
export function buildPromotionPlan({
  slug,
  currentRegistration,
  candidateRegistration,
  readback,
  tag = "update",
  dateYyyymmdd = formatDateYyyymmdd(),
  successorVersionId = randomUUID(),
  launchMode,
  launchState,
  launchPath,
  launchRoutes,
  launchRoutesExplicit = false,
  launchProposedBySubmission = false,
  launchAudience,
  embed,
  panelOverride,
  noPanel = false,
  providerUnchanged = false,
  providerChanged = false,
  configSha,
  evidenceSha,
  evidenceRecord,
  priorUnlinkForward = [],
  priorUnlinkRollback = [],
  priorUnlinkMax = 0,
  windowBotState = null,
  staged = false,
  sqlBodySha256,
}) {
  if (!readback?.found) {
    throw new Error(`app_not_found: app "${slug}" not found in database`);
  }
  const observed = readback.observed;
  if (!observed?.app?.active_version_id || !observed?.outgoing) {
    throw new Error(
      `no_active_version: app "${slug}" has active_version_id=null; ordinary successor plan requires an active version. Run "app-promote plan ${slug} --first" and explicitly supply source_draft, expected (all 6 declarations), grants (verification_tier, launch_policy, eligibility { enabled, cohort_gated, reason }, roster { audience, default, state, order, note }, bot_state, operator), evidence (config_digest, evidence_digest, evidence_record), credentials, bot, prior, and restored.`,
    );
  }
  if (observed.app.id !== candidateRegistration.appId || observed.app.slug !== slug) {
    throw new Error(
      `app_identity_mismatch: DB row (${observed.app.id}/${observed.app.slug}) disagrees with registration (${candidateRegistration.appId}/${slug})`,
    );
  }

  // Provider build flags never default (§3.2)
  if (providerUnchanged === providerChanged) {
    throw new Error(
      "provider_build_required: pass exactly one of --provider-unchanged or --provider-changed --config-sha <hex> --evidence-sha <hex>",
    );
  }
  if (!evidenceRecord || typeof evidenceRecord !== "string"
    || !(DOCS_PATH_RE.test(evidenceRecord) || REGISTRY_EVIDENCE_RE.test(evidenceRecord))) {
    throw new Error(
      "evidence_record_required: --evidence-record must be a repo-relative docs/... path or registry-evidence:<evidence_digest>",
    );
  }

  const outgoingVer = observed.outgoing.version;
  let nextConfigDigest;
  let nextEvidenceDigest;
  if (providerUnchanged) {
    if (configSha || evidenceSha) {
      throw new Error("provider_build_conflict: --config-sha and --evidence-sha cannot be used with --provider-unchanged");
    }
    nextConfigDigest = outgoingVer.config_digest;
    nextEvidenceDigest = outgoingVer.conformance_evidence_digest;
  } else {
    if (!configSha || !SHA256_RE.test(configSha) || !evidenceSha || !SHA256_RE.test(evidenceSha)) {
      throw new Error("provider_build_invalid: --provider-changed requires valid 64-hex --config-sha and --evidence-sha");
    }
    if (configSha === outgoingVer.config_digest || evidenceSha === outgoingVer.conformance_evidence_digest) {
      throw new Error(
        "provider_build_unchanged_digests: --provider-changed requires config_digest and conformance_evidence_digest differing from outgoing",
      );
    }
    nextConfigDigest = configSha;
    nextEvidenceDigest = evidenceSha;
  }
  const registryEvidence = REGISTRY_EVIDENCE_RE.exec(evidenceRecord);
  if (registryEvidence && registryEvidence[1] !== nextEvidenceDigest) {
    throw new Error("refused:evidence_reference_mismatch: the registry-evidence reference must name evidence_digest");
  }

  if (!TAG_RE.test(tag)) {
    throw new Error(`tag_invalid: --tag "${tag}" must match ${TAG_RE}`);
  }
  if (windowBotState !== null && !BOT_STATES.has(windowBotState)) {
    throw new Error(`window_bot_state_invalid: "${String(windowBotState)}" must be one of provisioning|paused|acceptance|active`);
  }

  // Validate candidate registration & glyphs
  const parsedCandidate = AppRegistrationSchema.parse(candidateRegistration);
  const glyphIssues = appRegistrationGlyphIssues(parsedCandidate);
  if (glyphIssues.length > 0) {
    throw new Error(`glyph_invalid: ${glyphIssues.join("; ")}`);
  }
  const candidateDigest = appRegistrationDigest(parsedCandidate);

  // Lifecycle declaration: from lifecycle_source if provided, else carry outgoing
  const rawLifecycle = observed.lifecycle_source?.lifecycle ?? observed.outgoing.lifecycle ?? null;
  const expectedLifecycle = rawLifecycle
    ? {
        issuer: rawLifecycle.issuer,
        audience: rawLifecycle.audience,
        delivery_url: rawLifecycle.delivery_url,
        credential_id: rawLifecycle.credential_id,
        accepted_profiles: [...rawLifecycle.accepted_profiles].sort(),
      }
    : null;

  // Launch declaration (§3.5, P1-4, P2-4)
  const outLaunch = observed.outgoing.launch;
  const purchaseRouteId = observed.bot?.exists ? (observed.bot.purchase_route ?? null) : null;
  let expectedLaunch;
  if (launchMode === "absent") {
    expectedLaunch = {
      state: "absent",
      profile: null,
      path: null,
      session_route_ids: [],
      audience: null,
      embed: null,
    };
  } else if (!launchMode && !outLaunch) {
    expectedLaunch = {
      state: "absent",
      profile: null,
      path: null,
      session_route_ids: [],
      audience: null,
      embed: null,
    };
  } else {
    const profile =
      launchMode === "v1"
        ? "atum.app-launch/1"
        : launchMode === "v2"
          ? "atum.app-launch/2"
          : outLaunch.profile;
    const hasSameProfileOutgoing = Boolean(outLaunch && outLaunch.profile === profile);
    let state;
    if (launchState !== undefined) {
      state = launchState;
    } else if (launchProposedBySubmission) {
      if (!hasSameProfileOutgoing) {
        throw new Error(
          `launch_state_required: importing submission.launch (${profile}) without a matching outgoing ${profile} endpoint requires explicit --launch-state enabled|disabled`,
        );
      }
      state = outLaunch.enabled ? "enabled" : "disabled";
    } else {
      state = outLaunch ? (outLaunch.enabled ? "enabled" : "disabled") : "enabled";
    }
    const path = launchPath ?? outLaunch?.path ?? (profile === "atum.app-launch/2" ? "/atum/launch/panel" : "/atum/launch");
    const routes = launchRoutesExplicit
      ? (Array.isArray(launchRoutes) ? launchRoutes : [])
      : (launchRoutes && launchRoutes.length > 0
          ? launchRoutes
          : defaultSessionRouteIds(parsedCandidate, purchaseRouteId));
    let audience = null;
    let embedVal = null;
    if (profile === "atum.app-launch/2") {
      audience = launchAudience ?? parsedCandidate.surface?.web_origin ?? null;
      if (typeof embed === "boolean") {
        embedVal = embed;
      } else if (launchProposedBySubmission) {
        embedVal = hasSameProfileOutgoing ? Boolean(outLaunch.embed_host) : false;
      } else {
        embedVal = outLaunch?.profile === "atum.app-launch/2" ? Boolean(outLaunch.embed_host) : true;
      }
    }
    expectedLaunch = {
      state,
      profile,
      path,
      session_route_ids: routes,
      audience,
      embed: embedVal,
    };
  }

  // Panel declaration (§3.5)
  let expectedPanel;
  if (noPanel) {
    expectedPanel = null;
  } else if (panelOverride !== undefined) {
    expectedPanel = panelOverride;
  } else {
    expectedPanel = observed.outgoing.panel ?? null;
  }

  // Run all §3.5 validations
  validateDeclarationsForPlan({
    registration: parsedCandidate,
    observed,
    panelStatus: readback.panel_status,
    expectedLaunch,
    expectedPanel,
    noPanel,
  });

  // Provider coverage shape (C5)
  const provider = {
    prior_unlink_max: priorUnlinkMax,
    forward: {
      current_version_id: successorVersionId,
      prior_unlink_version_ids: priorUnlinkForward,
    },
    rollback: {
      current_version_id: outgoingVer.id,
      prior_unlink_version_ids: priorUnlinkRollback,
    },
  };
  validateProviderCoverageShape(provider, outgoingVer.id, successorVersionId);

  const labelPrefix = defaultLabelPrefix(outgoingVer.version, slug);
  const label = `${labelPrefix}+registration.${candidateDigest.slice(0, 12)}+${tag}.${dateYyyymmdd}`;

  const planObserved = {
    ...observed,
    bot: {
      ...observed.bot,
      ...(windowBotState !== null ? { window_bot_state: windowBotState } : {}),
    },
  };

  const plan = {
    profile: PLAN_PROFILE,
    kind: "successor",
    ...(staged ? { staged: true } : {}),
    app: {
      id: observed.app.id,
      slug: observed.app.slug,
    },
    outgoing: {
      version_id: outgoingVer.id,
      manifest_digest: outgoingVer.manifest_digest,
    },
    successor: {
      version_id: successorVersionId,
      manifest_digest: candidateDigest,
      label,
      provider_build: {
        changed: Boolean(providerChanged),
        config_digest: nextConfigDigest,
        evidence_digest: nextEvidenceDigest,
        evidence_record: evidenceRecord,
      },
    },
    observed: planObserved,
    expected: {
      version: {
        id: successorVersionId,
        version: label,
        runtime_kind: outgoingVer.runtime_kind,
        runtime_base_url: outgoingVer.runtime_base_url,
        protocol_version: outgoingVer.protocol_version,
        manifest_digest: candidateDigest,
        config_digest: nextConfigDigest,
        status: "approved",
        conformance_status: "passed",
        conformance_evidence_digest: nextEvidenceDigest,
      },
      return_uris: [...(observed.outgoing.return_uris ?? [])].sort(),
      lifecycle: expectedLifecycle,
      launch: expectedLaunch,
      network_origins: [...(observed.outgoing.network_origins ?? [])]
        .map((o) => ({ origin: o.origin, kinds: [...o.kinds].sort() }))
        .sort((a, b) => a.origin.localeCompare(b.origin)),
      action_capabilities: [...(observed.outgoing.action_capabilities ?? [])].sort((a, b) =>
        a.action_kind.localeCompare(b.action_kind),
      ),
      panel: expectedPanel,
      ...(parsedCandidate.surface?.manage ? { manage: parsedCandidate.surface.manage } : {}),
    },
    provider,
    sql_body_sha256: sqlBodySha256,
  };

  assertPlanDigestEquality(plan, candidateDigest);

  return {
    plan,
    diff: summarizeRegistrationDiff(currentRegistration, parsedCandidate, plan, readback.census),
  };
}

function normalizeRosterRows(rawList, contextLabel) {
  if (!Array.isArray(rawList)) {
    throw new Error(`${contextLabel}: must be an array of roster rows`);
  }
  const seenAudiences = new Set();
  const normalized = rawList.map((item, idx) => {
    if (!isPlainObject(item)) {
      throw new Error(`${contextLabel}[${idx}]: must be an object`);
    }
    if (!ROSTER_AUDIENCES.has(item.audience)) {
      throw new Error(`${contextLabel}[${idx}].audience: must be "internal" or "public"`);
    }
    if (seenAudiences.has(item.audience)) {
      throw new Error(`${contextLabel}: duplicate audience "${item.audience}"`);
    }
    seenAudiences.add(item.audience);
    if (typeof item.roster_default !== "boolean") {
      throw new Error(`${contextLabel}[${idx}].roster_default: must be a boolean`);
    }
    if (!Number.isInteger(item.roster_order) || item.roster_order < 0 || item.roster_order > 2147483647) {
      throw new Error(`${contextLabel}[${idx}].roster_order: must be an integer between 0 and 2147483647`);
    }
    if (!ROSTER_STATES.has(item.roster_state)) {
      throw new Error(`${contextLabel}[${idx}].roster_state: must be "available" or "coming_soon"`);
    }
    return {
      audience: item.audience,
      roster_default: item.roster_default,
      roster_order: item.roster_order,
      roster_state: item.roster_state,
    };
  });
  return normalized.sort((a, b) => a.audience.localeCompare(b.audience));
}

function assertValidHttpsOrLoopbackUrl(rawUrl, fieldName) {
  if (typeof rawUrl !== "string" || rawUrl.trim().length === 0) {
    throw new Error(`first_expected_invalid: ${fieldName} must be a non-empty URL string`);
  }
  let parsed;
  try {
    parsed = new URL(rawUrl);
  } catch {
    throw new Error(`first_expected_invalid: ${fieldName} ("${rawUrl}") is not a valid URL`);
  }
  if (parsed.protocol !== "https:" && !(parsed.protocol === "http:" && isLoopbackHost(parsed.hostname))) {
    throw new Error(`first_expected_invalid: ${fieldName} must use https:// (or loopback http://)`);
  }
  return rawUrl;
}

/**
 * Build a first-activation plan (`kind: "first"`, §3.8, Slice P1b).
 *
 * Every single section (`source_draft`, `expected` all 6 declarations, `grants`,
 * `evidence`, `credentials`, `bot`, `prior`, `restored`) is explicit and strictly
 * validated — ZERO defaults, ZERO copied app literals, and `--provider-unchanged`
 * is strictly forbidden.
 */
export function buildFirstActivationPlan({
  slug,
  currentRegistration,
  candidateRegistration,
  readback,
  sourceDraftId,
  transport,
  open,
  expected,
  grants,
  evidence,
  credentials,
  bot,
  prior,
  restored,
  tag = "first",
  labelPrefix = null,
  dateYyyymmdd = formatDateYyyymmdd(),
  successorVersionId = randomUUID(),
  providerUnchanged = false,
  staged = false,
  sqlBodySha256,
}) {
  if (providerUnchanged) {
    throw new Error(
      "first_provider_unchanged_forbidden: --provider-unchanged is forbidden for first activation (--first); supply fresh config_digest, evidence_digest, and evidence_record",
    );
  }
  if (staged) {
    throw new Error(
      "first_stage_conflict: --stage cannot be combined with --first; first activation has no existing active version",
    );
  }
  if (!readback?.found) {
    throw new Error(`app_not_found: app "${slug}" not found in database`);
  }
  const observed = readback.observed;
  if (observed?.app?.active_version_id !== null) {
    throw new Error(
      `first_requires_null_pin: app "${slug}" requires an explicit null active_version_id, got ${String(observed?.app?.active_version_id)}; use ordinary successor plan for a pinned app`,
    );
  }
  if (observed.app.id !== candidateRegistration.appId || observed.app.slug !== slug) {
    throw new Error(
      `app_identity_mismatch: DB row (${observed.app.id}/${observed.app.slug}) disagrees with registration (${candidateRegistration.appId}/${slug})`,
    );
  }
  if (!TAG_RE.test(tag)) {
    throw new Error(`tag_invalid: --tag "${tag}" must match ${TAG_RE}`);
  }
  if (!UUID_RE.test(String(successorVersionId ?? ""))) {
    throw new Error("successor_id_invalid: successorVersionId must be a valid UUID");
  }
  if (!SHA256_RE.test(String(sqlBodySha256 ?? ""))) {
    throw new Error("sql_body_sha256_invalid: sqlBodySha256 must be a 64-hex SHA-256");
  }

  // Validate candidate registration & glyphs
  const parsedCandidate = AppRegistrationSchema.parse(candidateRegistration);
  const glyphIssues = appRegistrationGlyphIssues(parsedCandidate);
  if (glyphIssues.length > 0) {
    throw new Error(`glyph_invalid: ${glyphIssues.join("; ")}`);
  }
  const candidateDigest = appRegistrationDigest(parsedCandidate);

  const firstContext = readback.first_context;
  if (!isPlainObject(firstContext)) {
    throw new Error("first_readback_missing_context: readback lacks first_context; run readback with draftVersionId / includeFirstContext");
  }

  // 1. Validate source_draft (explicit UUID, matched & checked against live DB)
  if (!UUID_RE.test(String(sourceDraftId ?? ""))) {
    throw new Error("first_source_draft_missing: source_draft id UUID is required (--source-draft <uuid>)");
  }
  if (sourceDraftId === successorVersionId) {
    throw new Error("first_source_draft_invalid: source_draft id must not equal successor version_id");
  }
  const liveDraft = firstContext.draft;
  if (!isPlainObject(liveDraft) || liveDraft.id !== sourceDraftId) {
    throw new Error(`prerequisite_missing: source_draft version ${sourceDraftId} not found in database for app "${slug}"`);
  }
  if (
    liveDraft.runtime_kind !== "remote"
    || typeof liveDraft.runtime_base_url !== "string"
    || liveDraft.runtime_base_url.length === 0
    || liveDraft.protocol_version !== 0
    || liveDraft.status !== "draft"
    || liveDraft.conformance_status !== "untested"
    || liveDraft.conformance_evidence_digest !== null
    || liveDraft.conformance_checked_at_null !== true
    || liveDraft.approved_at_null !== true
    || liveDraft.retired_at_null !== true
    || liveDraft.first_activated_at_null !== true
    || !SHA256_RE.test(String(liveDraft.config_digest ?? ""))
    || (liveDraft.manifest_digest !== null && !SHA256_RE.test(String(liveDraft.manifest_digest)))
  ) {
    throw new Error(
      `first_source_draft_invalid: draft version ${sourceDraftId} is not an untested, remote, protocol-0, never-approved/retired/activated draft`,
    );
  }
  const normalizedSourceDraft = {
    id: liveDraft.id,
    version: liveDraft.version,
    runtime_kind: "remote",
    runtime_base_url: liveDraft.runtime_base_url,
    protocol_version: 0,
    manifest_digest: liveDraft.manifest_digest,
    config_digest: liveDraft.config_digest,
    status: "draft",
    conformance_status: "untested",
    conformance_evidence_digest: null,
    conformance_checked_at_null: true,
    approved_at_null: true,
    retired_at_null: true,
    first_activated_at_null: true,
  };

  // 2. Validate evidence (always fresh; never defaulted or inherited)
  if (!isPlainObject(evidence)) {
    throw new Error("first_evidence_missing: evidence { config_digest, evidence_digest, evidence_record } is required");
  }
  if (!SHA256_RE.test(String(evidence.config_digest ?? ""))) {
    throw new Error("first_evidence_missing: fresh 64-hex evidence.config_digest (--config-sha) is required");
  }
  if (!SHA256_RE.test(String(evidence.evidence_digest ?? ""))) {
    throw new Error("first_evidence_missing: fresh 64-hex evidence.evidence_digest (--evidence-sha) is required");
  }
  if (typeof evidence.evidence_record !== "string"
    || !(DOCS_PATH_RE.test(evidence.evidence_record) || REGISTRY_EVIDENCE_RE.test(evidence.evidence_record))) {
    throw new Error(
      "first_evidence_missing: evidence.evidence_record (--evidence-record) must be a committed repo-relative docs/... path or registry-evidence:<evidence_digest>",
    );
  }
  const firstRegistryEvidence = REGISTRY_EVIDENCE_RE.exec(evidence.evidence_record);
  if (firstRegistryEvidence && firstRegistryEvidence[1] !== evidence.evidence_digest) {
    throw new Error("first_evidence_missing: a registry-evidence reference must name evidence.evidence_digest");
  }
  const normalizedEvidence = {
    config_digest: evidence.config_digest,
    evidence_digest: evidence.evidence_digest,
    evidence_record: evidence.evidence_record,
  };

  if (firstContext.bot_detail?.access_revoked) throw new Error("refused:app_revoked");
  if (transport === "bot_api" || firstContext.bot_detail?.raw_bot_api_transport_mode === "bot_api") {
    if (transport !== "bot_api" || firstContext.bot_detail?.raw_bot_api_transport_mode !== "bot_api") {
      throw new Error("refused:transport_mode");
    }
    validateBotActivation({ grants, open, credentials, expected });
  } else if (transport !== undefined && transport !== "legacy_turn") throw new Error("refused:transport_mode");

  // 3. Validate grants (operator-owned, EVERY field strictly required, ZERO defaults!)
  if (!isPlainObject(grants)) {
    throw new Error("first_grants_missing: operator-owned grants object is required");
  }
  if (typeof grants.verification_tier !== "string" || !VERIFICATION_TIERS.has(grants.verification_tier)) {
    throw new Error(
      "first_grants_missing: grants.verification_tier (--verification-tier unverified|verified|official) is required and never defaulted",
    );
  }
  if (typeof grants.launch_policy !== "string" || !LAUNCH_POLICIES.has(grants.launch_policy)) {
    throw new Error(
      "first_grants_missing: grants.launch_policy (--launch-policy disabled|linked_only|active_member) is required and never defaulted",
    );
  }
  if (!isPlainObject(grants.eligibility)) {
    throw new Error("first_grants_missing: grants.eligibility { enabled, cohort_gated, reason } is required");
  }
  if (typeof grants.eligibility.enabled !== "boolean") {
    throw new Error("first_grants_missing: grants.eligibility.enabled (--eligibility-enabled true|false) must be an explicit boolean");
  }
  if (typeof grants.eligibility.cohort_gated !== "boolean") {
    throw new Error("first_grants_missing: grants.eligibility.cohort_gated (--cohort-gated true|false) must be an explicit boolean");
  }
  if (
    typeof grants.eligibility.reason !== "string"
    || grants.eligibility.reason.trim().length < 1
    || grants.eligibility.reason.length > 200
  ) {
    throw new Error("first_grants_missing: grants.eligibility.reason (--eligibility-reason) must be a non-empty string (1..200 chars)");
  }
  if (grants.eligibility.enabled === false && grants.launch_policy !== "disabled") {
    throw new Error("first_grants_invalid: non-disabled grants.launch_policy requires grants.eligibility.enabled=true");
  }
  if (!isPlainObject(grants.roster)) {
    throw new Error("first_grants_missing: grants.roster { audience, default, state, order, note } is required");
  }
  if (!ROSTER_AUDIENCES.has(grants.roster.audience)) {
    throw new Error("first_grants_missing: grants.roster.audience (--roster-audience internal|public) is required");
  }
  if (typeof grants.roster.default !== "boolean") {
    throw new Error("first_grants_missing: grants.roster.default (--roster-default true|false) must be an explicit boolean");
  }
  if (!ROSTER_STATES.has(grants.roster.state)) {
    throw new Error("first_grants_missing: grants.roster.state (--roster-state available|coming_soon) is required");
  }
  if (!Number.isInteger(grants.roster.order) || grants.roster.order < 0 || grants.roster.order > 2147483647) {
    throw new Error("first_grants_missing: grants.roster.order (--roster-order) must be an integer between 0 and 2147483647");
  }
  if (
    typeof grants.roster.note !== "string"
    || grants.roster.note.trim().length < 1
    || grants.roster.note.length > 200
  ) {
    throw new Error("first_grants_missing: grants.roster.note (--roster-note) must be a non-empty string (1..200 chars)");
  }
  if (typeof grants.bot_state !== "string" || !FIRST_BOT_TARGET_STATES.has(grants.bot_state)) {
    throw new Error("first_grants_missing: grants.bot_state (--bot-state paused|acceptance|active) is required");
  }
  if (
    typeof grants.operator !== "string"
    || !OPERATOR_ID_RE.test(grants.operator)
    || grants.operator.startsWith("migration:")
  ) {
    throw new Error(
      "first_grants_missing: grants.operator (--operator) is required and must match ^[A-Za-z0-9._@:+-]{1,128}$ (not starting with migration:)",
    );
  }
  const normalizedGrants = {
    verification_tier: grants.verification_tier,
    launch_policy: grants.launch_policy,
    eligibility: {
      enabled: grants.eligibility.enabled,
      cohort_gated: grants.eligibility.cohort_gated,
      reason: grants.eligibility.reason,
    },
    roster: {
      audience: grants.roster.audience,
      default: grants.roster.default,
      state: grants.roster.state,
      order: grants.roster.order,
      note: grants.roster.note,
    },
    bot_state: grants.bot_state,
    operator: grants.operator,
  };

  // 4. Validate credentials (exact expected set of live scoped credentials, verified against DB)
  if (!Array.isArray(credentials) || (credentials.length === 0 && transport !== "bot_api")) {
    throw new Error("first_credentials_missing: credentials must be a non-empty array of { id, direction, scopes }");
  }
  const seenCredIds = new Set();
  const normalizedCredentials = credentials.map((c, idx) => {
    if (!isPlainObject(c)) {
      throw new Error(`first_credentials_invalid: credentials[${idx}] must be an object`);
    }
    if (!UUID_RE.test(String(c.id ?? ""))) {
      throw new Error(`first_credentials_invalid: credentials[${idx}].id must be a valid UUID`);
    }
    if (seenCredIds.has(c.id)) {
      throw new Error(`first_credentials_invalid: duplicate credential id ${c.id}`);
    }
    seenCredIds.add(c.id);
    if (!CREDENTIAL_DIRECTIONS.has(c.direction)) {
      throw new Error(`first_credentials_invalid: credentials[${idx}].direction must be platform_to_app or app_to_platform`);
    }
    if (!Array.isArray(c.scopes) || c.scopes.length === 0 || c.scopes.some((s) => typeof s !== "string" || s.length === 0)) {
      throw new Error(`first_credentials_invalid: credentials[${idx}].scopes must be a non-empty string array`);
    }
    return {
      id: c.id,
      direction: c.direction,
      scopes: [...new Set(c.scopes)].sort(),
    };
  }).sort((a, b) => a.id.localeCompare(b.id));

  const liveCreds = Array.isArray(firstContext.live_credentials) ? firstContext.live_credentials : [];
  if (canonicalJson(liveCreds) !== canonicalJson(normalizedCredentials)) {
    throw new Error(
      `prerequisite_missing: live scoped credentials in DB (${liveCreds.length}) do not match plan.credentials (${normalizedCredentials.length})`,
    );
  }

  // 5. Validate bot prerequisites (explicit & verified against live DB)
  if (!isPlainObject(bot)) {
    throw new Error("first_bot_missing: explicit bot specification is required");
  }
  if (bot.slug !== slug) {
    throw new Error(`first_bot_invalid: bot.slug (${String(bot.slug)}) must equal "${slug}"`);
  }
  if (bot.state !== "paused") {
    throw new Error(`first_bot_invalid: pre-activation bot.state must be "paused", got "${String(bot.state)}"`);
  }
  if (typeof bot.guest_enabled !== "boolean") {
    throw new Error("first_bot_missing: bot.guest_enabled must be an explicit boolean");
  }
  if (!DIRECT_PROFILES.has(bot.direct_profile)) {
    throw new Error("first_bot_missing: bot.direct_profile must be atum.turn-memory/1 or atum.turn-memory/2");
  }
  if (bot.guest_enabled !== (bot.direct_profile === "atum.turn-memory/2")) {
    throw new Error("first_bot_invalid: bot.guest_enabled must be true iff bot.direct_profile is atum.turn-memory/2");
  }
  if (typeof bot.groups_enabled !== "boolean" || typeof bot.retrieval_enabled !== "boolean") {
    throw new Error("first_bot_missing: bot.groups_enabled and bot.retrieval_enabled must be explicit booleans");
  }
  assertValidHttpsOrLoopbackUrl(bot.issuer, "bot.issuer");
  if (typeof bot.matrix_user !== "string" || !bot.matrix_user.startsWith("@")) {
    throw new Error("first_bot_missing: bot.matrix_user must be a valid Matrix user ID");
  }
  if (bot.open_route !== "chat") {
    throw new Error('first_bot_missing: bot.open_route must be "chat"');
  }
  if (!PURCHASE_ROUTES.has(bot.purchase_route)) {
    throw new Error("first_bot_missing: bot.purchase_route must be chat, top-up, or purchase");
  }
  if (!Number.isInteger(bot.disclosure_version) || bot.disclosure_version <= 0) {
    throw new Error("first_bot_missing: bot.disclosure_version must be a positive integer");
  }
  if (typeof bot.device_id !== "string" || bot.device_id.trim().length === 0) {
    throw new Error("first_bot_missing: bot.device_id is required");
  }
  if (!Array.isArray(bot.acceptance_principals) || bot.acceptance_principals.some((u) => !UUID_RE.test(String(u)))) {
    throw new Error("first_bot_missing: bot.acceptance_principals must be an explicit array of UUIDs (use [] when none)");
  }
  const normalizedAcceptance = [...new Set(bot.acceptance_principals)].sort();

  const liveBot = firstContext.bot_detail;
  if (!isPlainObject(liveBot) || liveBot.exists !== true) {
    throw new Error(`prerequisite_missing: bot row missing in database for app "${slug}"`);
  }
  if (liveBot.state !== "paused") {
    throw new Error(`prerequisite_missing: bot state in database is "${String(liveBot.state)}", expected "paused"`);
  }
  if (liveBot.device_published !== true) {
    throw new Error(`prerequisite_missing: bot current device "${String(liveBot.device_id)}" is not published`);
  }
  if (liveBot.device_retired === true) {
    throw new Error(`prerequisite_missing: bot current device "${String(liveBot.device_id)}" is retired`);
  }
  if (
    liveBot.slug !== bot.slug
    || liveBot.guest_enabled !== bot.guest_enabled
    || liveBot.direct_profile !== bot.direct_profile
    || liveBot.groups_enabled !== bot.groups_enabled
    || liveBot.retrieval_enabled !== bot.retrieval_enabled
    || liveBot.issuer !== bot.issuer
    || liveBot.mas_user_present !== true
    || liveBot.matrix_user !== bot.matrix_user
    || liveBot.open_route !== bot.open_route
    || liveBot.purchase_route !== bot.purchase_route
    || liveBot.disclosure_version !== bot.disclosure_version
    || liveBot.device_id !== bot.device_id
    || canonicalJson(liveBot.acceptance_principals ?? []) !== canonicalJson(normalizedAcceptance)
  ) {
    throw new Error("prerequisite_missing: live bot configuration in database differs from plan.bot");
  }
  const normalizedBot = {
    slug: bot.slug,
    state: "paused",
    guest_enabled: bot.guest_enabled,
    direct_profile: bot.direct_profile,
    groups_enabled: bot.groups_enabled,
    retrieval_enabled: bot.retrieval_enabled,
    issuer: bot.issuer,
    matrix_user: bot.matrix_user,
    open_route: bot.open_route,
    purchase_route: bot.purchase_route,
    disclosure_version: bot.disclosure_version,
    device_id: bot.device_id,
    acceptance_principals: normalizedAcceptance,
    raw_bot_api_transport_mode: liveBot.raw_bot_api_transport_mode ?? "none",
  };

  // 6. Validate expected 6 declarations (EVERY declaration explicit, ZERO inheritance)
  if (!isPlainObject(expected)) {
    throw new Error("first_expected_missing: expected declarations object (all 6 declarations) is required");
  }
  if (!Array.isArray(expected.return_uris)) {
    throw new Error("first_expected_missing: expected.return_uris must be an explicit array of return URIs");
  }
  const normalizedReturnUris = [...new Set(
    expected.return_uris.map((u, idx) => assertValidHttpsOrLoopbackUrl(u, `expected.return_uris[${idx}]`)),
  )].sort();

  if (expected.lifecycle === undefined) {
    throw new Error("first_expected_missing: expected.lifecycle is required (object or explicit null via --no-lifecycle)");
  }
  let normalizedLifecycle = null;
  if (expected.lifecycle !== null) {
    if (!isPlainObject(expected.lifecycle)) {
      throw new Error("first_expected_invalid: expected.lifecycle must be an object or null");
    }
    assertValidHttpsOrLoopbackUrl(expected.lifecycle.issuer, "expected.lifecycle.issuer");
    assertValidHttpsOrLoopbackUrl(expected.lifecycle.audience, "expected.lifecycle.audience");
    assertValidHttpsOrLoopbackUrl(expected.lifecycle.delivery_url, "expected.lifecycle.delivery_url");
    if (!UUID_RE.test(String(expected.lifecycle.credential_id ?? ""))) {
      throw new Error("first_expected_invalid: expected.lifecycle.credential_id must be a valid UUID");
    }
    if (
      !Array.isArray(expected.lifecycle.accepted_profiles)
      || expected.lifecycle.accepted_profiles.length === 0
      || expected.lifecycle.accepted_profiles.some(
        (p) => p !== "atum.app-lifecycle/1" && p !== "atum.app-lifecycle/2",
      )
    ) {
      throw new Error("first_expected_invalid: expected.lifecycle.accepted_profiles must list atum.app-lifecycle/1 and/or atum.app-lifecycle/2");
    }
    const lcCred = normalizedCredentials.find((c) => c.id === expected.lifecycle.credential_id);
    if (!lcCred || lcCred.direction !== "platform_to_app" || !lcCred.scopes.includes("lifecycle.deliver")) {
      throw new Error(
        `prerequisite_missing: expected.lifecycle.credential_id (${expected.lifecycle.credential_id}) must be a live platform_to_app lifecycle.deliver credential in plan.credentials`,
      );
    }
    normalizedLifecycle = {
      issuer: expected.lifecycle.issuer,
      audience: expected.lifecycle.audience,
      delivery_url: expected.lifecycle.delivery_url,
      credential_id: expected.lifecycle.credential_id,
      accepted_profiles: [...new Set(expected.lifecycle.accepted_profiles)].sort(),
    };
  }

  if (!isPlainObject(expected.launch) || !["absent", "disabled", "enabled"].includes(expected.launch.state)) {
    throw new Error("first_expected_missing: expected.launch { state: absent|disabled|enabled, ... } is required");
  }
  let normalizedLaunch;
  if (expected.launch.state === "absent") {
    normalizedLaunch = {
      state: "absent",
      profile: null,
      path: null,
      session_route_ids: [],
      audience: null,
      embed: null,
    };
  } else {
    const profile = expected.launch.profile;
    if (profile !== "atum.app-launch/1" && profile !== "atum.app-launch/2") {
      throw new Error("first_expected_missing: expected.launch.profile must be atum.app-launch/1 or atum.app-launch/2");
    }
    if (typeof expected.launch.path !== "string" || !expected.launch.path.startsWith("/")) {
      throw new Error("first_expected_missing: expected.launch.path must be a non-empty path starting with /");
    }
    if (!Array.isArray(expected.launch.session_route_ids) || expected.launch.session_route_ids.length === 0) {
      throw new Error("first_expected_missing: expected.launch.session_route_ids must be an explicit non-empty array");
    }
    let audience = null;
    let embedVal = null;
    if (profile === "atum.app-launch/2") {
      if (typeof expected.launch.audience !== "string") {
        throw new Error("first_expected_missing: v2 expected.launch.audience is required");
      }
      if (typeof expected.launch.embed !== "boolean") {
        throw new Error("first_expected_missing: v2 expected.launch.embed must be an explicit boolean (--embed or --no-embed)");
      }
      audience = expected.launch.audience;
      embedVal = expected.launch.embed;
    }
    normalizedLaunch = {
      state: expected.launch.state,
      profile,
      path: expected.launch.path,
      session_route_ids: [...expected.launch.session_route_ids],
      audience,
      embed: embedVal,
    };
  }

  if (!Array.isArray(expected.network_origins)) {
    throw new Error("first_expected_missing: expected.network_origins must be an explicit array (use [] when none)");
  }
  const normalizedNetworkOrigins = expected.network_origins
    .map((o, idx) => {
      if (!isPlainObject(o)) {
        throw new Error(`first_expected_invalid: expected.network_origins[${idx}] must be an object`);
      }
      assertValidHttpsOrLoopbackUrl(o.origin, `expected.network_origins[${idx}].origin`);
      if (!Array.isArray(o.kinds) || o.kinds.length === 0 || o.kinds.some((k) => typeof k !== "string" || k.length === 0)) {
        throw new Error(`first_expected_invalid: expected.network_origins[${idx}].kinds must be a non-empty string array`);
      }
      return { origin: o.origin, kinds: [...new Set(o.kinds)].sort() };
    })
    .sort((a, b) => a.origin.localeCompare(b.origin));

  if (!Array.isArray(expected.action_capabilities)) {
    throw new Error("first_expected_missing: expected.action_capabilities must be an explicit array (use [] when none)");
  }
  const normalizedActionCaps = expected.action_capabilities
    .map((cap, idx) => {
      if (
        !isPlainObject(cap)
        || typeof cap.action_kind !== "string" || cap.action_kind.length === 0
        || typeof cap.action_domain !== "string" || cap.action_domain.length === 0
        || typeof cap.executor_kind !== "string" || cap.executor_kind.length === 0
        || typeof cap.policy_expires_at !== "string" || !Number.isFinite(Date.parse(cap.policy_expires_at))
      ) {
        throw new Error(`first_expected_invalid: expected.action_capabilities[${idx}] is malformed`);
      }
      return {
        action_kind: cap.action_kind,
        action_domain: cap.action_domain,
        executor_kind: cap.executor_kind,
        policy_expires_at: cap.policy_expires_at,
      };
    })
    .sort((a, b) => a.action_kind.localeCompare(b.action_kind));

  if (expected.panel === undefined) {
    throw new Error("first_expected_missing: expected.panel is required (panel object via --panel <file> or explicit null via --no-panel)");
  }
  const normalizedPanel = expected.panel === null ? null : expected.panel;
  if (normalizedPanel !== null && !isPlainObject(normalizedPanel)) {
    throw new Error("first_expected_invalid: expected.panel must be an object or null");
  }

  // Run §3.5 declaration validation (panel desktop + iOS reviewed projections, launch, manage)
  validateDeclarationsForPlan({
    registration: parsedCandidate,
    observed,
    panelStatus: readback.panel_status,
    expectedLaunch: normalizedLaunch,
    expectedPanel: normalizedPanel,
    noPanel: normalizedPanel === null,
  });

  // 7. Validate prior pre-activation snapshot (explicit & verified against live DB)
  if (!isPlainObject(prior)) {
    throw new Error("first_prior_missing: explicit prior pre-activation snapshot is required");
  }
  if (prior.status !== "disabled" || prior.active_version_id !== null) {
    throw new Error('first_prior_invalid: prior.status must be "disabled" and prior.active_version_id must be null');
  }
  if (!LAUNCH_POLICIES.has(prior.launch_policy)) {
    throw new Error("first_prior_missing: prior.launch_policy is required");
  }
  if (!VERIFICATION_TIERS.has(prior.verification_tier)) {
    throw new Error("first_prior_missing: prior.verification_tier is required");
  }
  if (prior.eligibility_exists !== false || prior.cohort_member_count !== 0) {
    throw new Error("first_prior_invalid: prior must assert eligibility_exists=false and cohort_member_count=0");
  }
  const normalizedPriorRoster = normalizeRosterRows(prior.roster, "first_prior_missing: prior.roster");

  if (
    observed.app.status !== "disabled"
    || observed.app.launch_policy !== prior.launch_policy
    || observed.app.verification_tier !== prior.verification_tier
  ) {
    throw new Error("context_drift: live app row disagrees with plan.prior");
  }
  if (
    typeof firstContext.eligibility?.exists !== "boolean"
    || !Number.isInteger(firstContext.eligibility.cohort_member_count)
    || firstContext.eligibility.cohort_member_count < 0
    || !Array.isArray(firstContext.roster)
    || !Array.isArray(observed.other_apps)
  ) {
    throw new Error("first_readback_missing_context: expected explicit eligibility, cohort count, roster and other app pins");
  }
  if (firstContext.eligibility.cohort_member_count > 0) {
    throw new Error(`prerequisite_missing: launch cohort members already present for app "${slug}"`);
  }
  if (firstContext.eligibility?.exists === true) {
    throw new Error(`prerequisite_missing: launch eligibility row already present for app "${slug}"`);
  }
  if (canonicalJson(firstContext.roster) !== canonicalJson(normalizedPriorRoster)) {
    throw new Error("prerequisite_missing: live roster policy differs from plan.prior.roster");
  }
  const normalizedPrior = {
    status: "disabled",
    active_version_id: null,
    launch_policy: prior.launch_policy,
    verification_tier: prior.verification_tier,
    roster: normalizedPriorRoster,
    eligibility_exists: false,
    cohort_member_count: 0,
  };

  // 8. Validate restored post-F-4 snapshot (explicit, normalized policy=disabled, prior tier & roster)
  if (!isPlainObject(restored)) {
    throw new Error("first_restored_missing: explicit restored post-F-4 snapshot is required");
  }
  if (
    restored.status !== "disabled"
    || restored.active_version_id !== null
    || restored.launch_policy !== "disabled"
    || restored.verification_tier !== normalizedPrior.verification_tier
    || restored.bot_state !== "paused"
    || restored.eligibility_exists !== false
    || restored.cohort_member_count !== 0
    || restored.launch_endpoints_enabled !== false
    || restored.lifecycle_endpoint_enabled !== false
  ) {
    throw new Error(
      "first_restored_invalid: restored snapshot must explicitly assert status=disabled, active_version_id=null, launch_policy=disabled, verification_tier=prior.verification_tier, bot_state=paused, eligibility_exists=false, cohort_member_count=0, launch_endpoints_enabled=false, lifecycle_endpoint_enabled=false",
    );
  }
  const normalizedRestoredRoster = normalizeRosterRows(restored.roster, "first_restored_missing: restored.roster");
  if (canonicalJson(normalizedRestoredRoster) !== canonicalJson(normalizedPriorRoster)) {
    throw new Error("first_restored_invalid: restored.roster must match prior.roster");
  }
  if (
    typeof restored.rollback_reason !== "string"
    || restored.rollback_reason.trim().length < 1
    || restored.rollback_reason.length > 200
  ) {
    throw new Error("first_restored_missing: restored.rollback_reason (1..200 chars) is required");
  }
  if (
    typeof restored.roster_note !== "string"
    || restored.roster_note.trim().length < 1
    || restored.roster_note.length > 200
  ) {
    throw new Error("first_restored_missing: restored.roster_note (1..200 chars) is required");
  }
  const normalizedRestored = {
    status: "disabled",
    active_version_id: null,
    launch_policy: "disabled",
    verification_tier: normalizedPrior.verification_tier,
    roster: normalizedRestoredRoster,
    bot_state: "paused",
    eligibility_exists: false,
    cohort_member_count: 0,
    launch_endpoints_enabled: false,
    lifecycle_endpoint_enabled: false,
    rollback_reason: restored.rollback_reason,
    roster_note: restored.roster_note,
  };

  const prefix = typeof labelPrefix === "string" && labelPrefix.trim().length > 0 ? labelPrefix.trim() : `${slug}-v1`;
  const label = `${prefix}+registration.${candidateDigest.slice(0, 12)}+${tag}.${dateYyyymmdd}`;

  const plan = {
    profile: PLAN_PROFILE,
    kind: "first",
    app: {
      id: observed.app.id,
      slug: observed.app.slug,
    },
    successor: {
      version_id: successorVersionId,
      manifest_digest: candidateDigest,
      label,
    },
    source_draft: normalizedSourceDraft,
    expected: {
      version: {
        id: successorVersionId,
        version: label,
        runtime_kind: "remote",
        runtime_base_url: normalizedSourceDraft.runtime_base_url,
        protocol_version: 0,
        manifest_digest: candidateDigest,
        config_digest: normalizedEvidence.config_digest,
        status: "approved",
        conformance_status: "passed",
        conformance_evidence_digest: normalizedEvidence.evidence_digest,
      },
      return_uris: normalizedReturnUris,
      lifecycle: normalizedLifecycle,
      launch: normalizedLaunch,
      network_origins: normalizedNetworkOrigins,
      action_capabilities: normalizedActionCaps,
      panel: normalizedPanel,
      ...(parsedCandidate.surface?.manage ? { manage: parsedCandidate.surface.manage } : {}),
    },
    ...(transport === "bot_api" ? { transport, open } : {}),
    grants: normalizedGrants,
    evidence: normalizedEvidence,
    credentials: normalizedCredentials,
    bot: normalizedBot,
    prior: normalizedPrior,
    restored: normalizedRestored,
    observed: {
      app: observed.app,
      other_apps: observed.other_apps,
    },
    sql_body_sha256: sqlBodySha256,
  };

  assertPlanDigestEquality(plan, candidateDigest);

  return {
    plan,
    diff: {
      kind: "first",
      slug: plan.app.slug,
      source_draft_id: plan.source_draft.id,
      successor_version_id: plan.successor.version_id,
      successor_digest: plan.successor.manifest_digest,
      successor_label: plan.successor.label,
      grants: plan.grants,
      launch: plan.expected.launch,
      panel_pages: plan.expected.panel?.pages?.map((p) => p.route_id) ?? [],
      ios_non_commerce_route_ids: parsedCandidate.surface?.ios_non_commerce_route_ids ?? [],
      about: parsedCandidate.presentation?.about ?? null,
      manage: parsedCandidate.surface?.manage ?? null,
      credentials_count: plan.credentials.length,
      census: readback.census ?? null,
    },
  };
}

function summarizeRegistrationDiff(previousReg, nextReg, plan, census) {
  const prevRoutes = new Set([
    ...(previousReg.surface?.panel_menu ?? []).map((r) => r.id),
    ...(previousReg.surface?.composer_actions ?? []).map((r) => r.id),
  ]);
  const nextRoutes = new Set([
    ...(nextReg.surface?.panel_menu ?? []).map((r) => r.id),
    ...(nextReg.surface?.composer_actions ?? []).map((r) => r.id),
  ]);
  return {
    slug: plan.app.slug,
    outgoing_version_id: plan.outgoing.version_id,
    outgoing_digest: plan.outgoing.manifest_digest,
    successor_version_id: plan.successor.version_id,
    successor_digest: plan.successor.manifest_digest,
    successor_label: plan.successor.label,
    routes_added: [...nextRoutes].filter((id) => !prevRoutes.has(id)),
    routes_removed: [...prevRoutes].filter((id) => !nextRoutes.has(id)),
    launch: plan.expected.launch,
    panel_pages: plan.expected.panel?.pages?.map((p) => p.route_id) ?? [],
    ios_non_commerce_route_ids: nextReg.surface?.ios_non_commerce_route_ids ?? [],
    about: nextReg.presentation?.about ?? null,
    manage: nextReg.surface?.manage ?? null,
    provider: plan.provider,
    census: census ?? null,
  };
}

/**
 * Update approvals file.
 * - Non-staged (P1): old active -> superseded, append new active.
 * - Staged (P3, Guardrails G3/G4/G10): keep active intact, append new `state: "staged"`.
 */
export function updateApprovalsForPlan({
  slug,
  appId,
  outgoingVersionId = null,
  successorVersionId,
  successorDigest,
  successorLabel,
  planRecordPath,
  registrations,
  staged = false,
  firstActivation = false,
  stagedRegistrations = [],
  approvalsPath = DEFAULT_APPROVALS_PATH,
  ignoreStaged = false,
}) {
  const approvals = AppRegistrationApprovalsSchema.parse(JSON.parse(readFileSync(approvalsPath, "utf8")));
  const appRecord = approvals.apps.find((a) => a.slug === slug);
  if (!appRecord) {
    throw new Error(`approvals_missing_app: "${slug}" not found in ${approvalsPath}`);
  }
  if (appRecord.appId !== appId) {
    throw new Error(`approvals_app_id_mismatch: "${slug}" appId mismatch`);
  }
  if (appRecord.versions.some((v) => v.state === "staged")) {
    throw new Error(
      `staged_already_present: "${slug}" already has a staged version in ${approvalsPath}; run "app-promote unstage ${slug}" or "app-promote finalize ${slug}" first`,
    );
  }
  let nextVersions;
  if (firstActivation) {
    if (staged) {
      throw new Error("first_stage_conflict: first activation cannot write a staged approval");
    }
    if (appRecord.versions.some((v) => v.state === "active")) {
      throw new Error(
        `first_approval_already_active: "${slug}" already has an active version in ${approvalsPath}; use ordinary successor plan`,
      );
    }
    nextVersions = [
      ...appRecord.versions,
      {
        appVersionId: successorVersionId,
        digest: successorDigest,
        label: successorLabel,
        state: "active",
        record: planRecordPath,
      },
    ];
  } else if (staged) {
    const activeVersion = appRecord.versions.find((v) => v.state === "active");
    if (!activeVersion || activeVersion.appVersionId !== outgoingVersionId) {
      throw new Error(
        `staged_without_active_version: "${slug}" active approval does not match outgoing ${outgoingVersionId}`,
      );
    }
    nextVersions = [
      ...appRecord.versions,
      {
        appVersionId: successorVersionId,
        digest: successorDigest,
        label: successorLabel,
        state: "staged",
        record: planRecordPath,
      },
    ];
  } else {
    nextVersions = appRecord.versions.map((v) =>
      v.appVersionId === outgoingVersionId || v.state === "active" ? { ...v, state: "superseded" } : v,
    );
    nextVersions.push({
      appVersionId: successorVersionId,
      digest: successorDigest,
      label: successorLabel,
      state: "active",
      record: planRecordPath,
    });
  }
  const nextApprovals = {
    ...approvals,
    apps: approvals.apps.map((a) => (a.slug === slug ? { ...a, versions: nextVersions } : a)),
  };

  const completeValidation = validateCompleteBundledRegistrations({
    rawActive: registrations,
    rawStaged: stagedRegistrations,
    approvals: nextApprovals,
    ignoreStaged: !staged && ignoreStaged,
  });
  if (completeValidation.activeIssues.length > 0) {
    throw new Error(`approvals_check_failed: ${completeValidation.activeIssues.join("; ")}`);
  }
  if (completeValidation.stagedIssues.length > 0) {
    throw new Error(
      `approvals_check_failed: ${completeValidation.stagedIssues.map((i) => `[${i.code}] ${i.message}`).join("; ")}`,
    );
  }
  if (completeValidation.glyphIssues.length > 0) {
    throw new Error(`approvals_glyph_invalid: ${completeValidation.glyphIssues.join("; ")}`);
  }
  if (completeValidation.approvalProblems.length > 0) {
    throw new Error(`approvals_check_failed: ${completeValidation.approvalProblems.map((p) => p.message).join("; ")}`);
  }
  return nextApprovals;
}

/**
 * Guardrail G10 cleanup: remove a staged entry for `slug` from `app-registrations.staged.json`
 * and remove (or mark `superseded`, after a production SQL rollback) its `state: "staged"`
 * approval record while keeping the active entry & active approval intact.
 *
 * P1-6: refuses to delete any staged entry unless live DB pin evidence (`readback`) confirms
 * the database is pinned to the outgoing active version (NOT the staged successor) and matches
 * the promotion `plan`. Dry-run supports preview without DB evidence while still validating any
 * provided plan/readback.
 */
export function unstageRegistration({
  slug,
  plan = null,
  readback = null,
  registrationsPath = DEFAULT_REGISTRATIONS_PATH,
  stagedRegistrationsPath = DEFAULT_STAGED_REGISTRATIONS_PATH,
  approvalsPath = DEFAULT_APPROVALS_PATH,
  markSuperseded = false,
  dryRun = false,
  env = process.env,
}) {
  // P1-3 (G5): refuse before touching app-registrations.staged.json when override is defined.
  assertNoAmbientOverrideForStaged("unstage", env);

  const activeEntries = JSON.parse(readFileSync(registrationsPath, "utf8")).map((e) => AppRegistrationSchema.parse(e));
  const activeEntry = activeEntries.find((e) => e.specialist.id === slug);
  if (!activeEntry) {
    throw new Error(`unknown_app: slug "${slug}" not found in ${registrationsPath}`);
  }
  const activeDigest = appRegistrationDigest(activeEntry);
  const rawStaged = readOptionalStagedRegistrations(stagedRegistrationsPath);
  if (!Array.isArray(rawStaged)) {
    throw new Error(`staged_invalid: ${stagedRegistrationsPath} must be a JSON array`);
  }
  const stagedIndex = rawStaged.findIndex((e) => e?.specialist?.id === slug);
  const approvals = AppRegistrationApprovalsSchema.parse(JSON.parse(readFileSync(approvalsPath, "utf8")));
  const appRecord = approvals.apps.find((a) => a.slug === slug);
  if (!appRecord) {
    throw new Error(`approvals_missing_app: "${slug}" not found in ${approvalsPath}`);
  }
  const activeApproval = appRecord.versions.find((v) => v.state === "active") ?? null;
  const stagedApproval = appRecord.versions.find((v) => v.state === "staged") ?? null;
  if (stagedIndex === -1 && !stagedApproval) {
    throw new Error(`staged_not_found: slug "${slug}" has no staged entry or staged approval record`);
  }

  const removedStaged = stagedIndex >= 0 ? rawStaged[stagedIndex] : null;
  const unstagedDigest = removedStaged ? appRegistrationDigest(AppRegistrationSchema.parse(removedStaged)) : (stagedApproval?.digest ?? null);

  // P1-6: plan binding & live DB pin verification before deleting any Shell entry.
  if (!dryRun && !plan) {
    throw new Error("unstage_plan_required: pass --plan <plan.json> to bind unstage cleanup to the staged promotion plan");
  }
  if (plan) {
    assertPlanDigestEquality(plan);
    if (plan.staged !== true) {
      throw new Error(`unstage_plan_invalid: plan for "${slug}" is not a staged plan (staged: true required)`);
    }
    if (plan.app?.slug !== slug || plan.app?.id !== activeEntry.appId) {
      throw new Error(`unstage_plan_mismatch: plan targets ${String(plan.app?.slug)} (${String(plan.app?.id)}), expected ${slug} (${activeEntry.appId})`);
    }
    if (!activeApproval || plan.outgoing?.version_id !== activeApproval.appVersionId || plan.outgoing?.manifest_digest !== activeDigest) {
      throw new Error(
        `unstage_plan_mismatch: plan outgoing (${String(plan.outgoing?.version_id)} / ${String(plan.outgoing?.manifest_digest)}) does not match active (${String(activeApproval?.appVersionId)} / ${activeDigest})`,
      );
    }
    if (stagedApproval && (plan.successor?.version_id !== stagedApproval.appVersionId || plan.successor?.manifest_digest !== stagedApproval.digest)) {
      throw new Error(
        `unstage_plan_mismatch: plan successor (${String(plan.successor?.version_id)} / ${String(plan.successor?.manifest_digest)}) does not match staged approval (${stagedApproval.appVersionId} / ${stagedApproval.digest})`,
      );
    }
    if (unstagedDigest && plan.successor?.manifest_digest !== unstagedDigest) {
      throw new Error(
        `unstage_plan_mismatch: staged entry digest ${unstagedDigest} does not match plan successor ${String(plan.successor?.manifest_digest)}`,
      );
    }
  }

  if (!dryRun && !readback) {
    throw new Error(
      "unstage_db_evidence_required: pass --readback-json <file> or --db-url <url> to verify the database is pinned to the outgoing version before removing the staged entry",
    );
  }
  let evidenceVerified = false;
  if (readback) {
    if (!readback.found || readback.observed?.app?.id !== activeEntry.appId) {
      throw new Error(`unstage_db_evidence_invalid: readback does not match app "${slug}" (${activeEntry.appId})`);
    }
    const dbActiveVersionId = readback.observed?.app?.active_version_id ?? null;
    const dbActiveDigest = readback.observed?.outgoing?.version?.manifest_digest ?? null;
    if (
      (stagedApproval && dbActiveVersionId === stagedApproval.appVersionId)
      || (unstagedDigest && dbActiveDigest === unstagedDigest)
    ) {
      throw new Error(
        `unstage_db_pin_on_staged: refusing to unstage "${slug}" because the database currently selects the staged version (${String(dbActiveVersionId)}); roll back SQL to outgoing (${String(activeApproval?.appVersionId)}) first`,
      );
    }
    if (!activeApproval || dbActiveVersionId !== activeApproval.appVersionId || dbActiveDigest !== activeDigest) {
      throw new Error(
        `unstage_db_pin_not_outgoing: refusing to unstage "${slug}" because DB active pin (${String(dbActiveVersionId)} / ${String(dbActiveDigest)}) does not match outgoing active (${String(activeApproval?.appVersionId)} / ${activeDigest})`,
      );
    }
    evidenceVerified = Boolean(plan);
  }

  const nextRawStaged = rawStaged.filter((e) => e?.specialist?.id !== slug);
  const nextVersions = markSuperseded
    ? appRecord.versions.map((v) => (v.state === "staged" ? { ...v, state: "superseded" } : v))
    : appRecord.versions.filter((v) => v.state !== "staged");
  const nextApprovals = {
    ...approvals,
    apps: approvals.apps.map((a) => (a.slug === slug ? { ...a, versions: nextVersions } : a)),
  };

  const validation = validateCompleteBundledRegistrations({
    rawActive: activeEntries,
    rawStaged: nextRawStaged,
    approvals: nextApprovals,
  });
  if (validation.stagedIssues.length > 0) {
    throw new Error(`unstage_staged_invalid: ${validation.stagedIssues.map((i) => `[${i.code}] ${i.message}`).join("; ")}`);
  }
  if (validation.glyphIssues.length > 0) {
    throw new Error(`unstage_glyph_invalid: ${validation.glyphIssues.join("; ")}`);
  }
  if (validation.approvalProblems.length > 0) {
    throw new Error(`unstage_approval_invalid: ${validation.approvalProblems.map((p) => p.message).join("; ")}`);
  }

  if (!dryRun) {
    writeFilesAtomically([
      { path: stagedRegistrationsPath, content: `${JSON.stringify(nextRawStaged, null, 2)}\n` },
      { path: approvalsPath, content: `${JSON.stringify(nextApprovals, null, 2)}\n` },
    ]);
  }

  return {
    slug,
    unstaged_version_id: stagedApproval?.appVersionId ?? null,
    unstaged_digest: unstagedDigest,
    approval_action: markSuperseded ? "superseded" : "removed",
    remaining_staged_count: nextRawStaged.length,
    evidence_verified: evidenceVerified,
    staged_registrations_path: stagedRegistrationsPath,
    approvals_path: approvalsPath,
  };
}

/**
 * Guardrail G10 finalize cleanup: promote the staged entry for `slug` into
 * `app-registrations.json` (preserving private `agentSources` per Guardrail G8),
 * remove it from `app-registrations.staged.json`, mark outgoing `superseded` and
 * staged `active` in `app-registration-approvals.json`, and run full validation.
 *
 * P1-6: refuses to delete the outgoing Shell entry unless live DB pin evidence (`readback`)
 * confirms the database ALREADY selects the staged successor (`version_id` & `manifest_digest`),
 * matches the promotion `plan`, and carries explicit rollback-window closure confirmation.
 */
export function finalizeStagedRegistration({
  slug,
  plan = null,
  readback = null,
  rollbackWindowClosed = null,
  confirmFinalize = null,
  registrationsPath = DEFAULT_REGISTRATIONS_PATH,
  stagedRegistrationsPath = DEFAULT_STAGED_REGISTRATIONS_PATH,
  approvalsPath = DEFAULT_APPROVALS_PATH,
  dryRun = false,
  env = process.env,
}) {
  // P1-3 (G5): refuse before touching app-registrations.staged.json when override is defined.
  assertNoAmbientOverrideForStaged("finalize", env);

  const rawActive = JSON.parse(readFileSync(registrationsPath, "utf8"));
  const activeEntries = rawActive.map((e) => AppRegistrationSchema.parse(e));
  const activeIndex = activeEntries.findIndex((e) => e.specialist.id === slug);
  if (activeIndex === -1) {
    throw new Error(`unknown_app: slug "${slug}" not found in ${registrationsPath}`);
  }
  const activeEntry = activeEntries[activeIndex];
  const activeDigest = appRegistrationDigest(activeEntry);
  const rawStaged = readOptionalStagedRegistrations(stagedRegistrationsPath);
  const parsedStaged = parseStagedAppRegistrations(activeEntries, rawStaged);
  const stagedEntry = parsedStaged.find((e) => e.specialist.id === slug);
  if (!stagedEntry) {
    throw new Error(`staged_not_found: slug "${slug}" has no staged entry in ${stagedRegistrationsPath}`);
  }

  const approvals = AppRegistrationApprovalsSchema.parse(JSON.parse(readFileSync(approvalsPath, "utf8")));
  const appRecord = approvals.apps.find((a) => a.slug === slug);
  if (!appRecord) {
    throw new Error(`approvals_missing_app: "${slug}" not found in ${approvalsPath}`);
  }
  const activeApproval = appRecord.versions.find((v) => v.state === "active") ?? null;
  const stagedApproval = appRecord.versions.find((v) => v.state === "staged") ?? null;
  if (!activeApproval || !stagedApproval) {
    throw new Error(
      `finalize_approvals_missing: "${slug}" requires both an active and a staged approval record before finalizing`,
    );
  }
  const stagedDigest = appRegistrationDigest(stagedEntry);
  if (stagedApproval.digest !== stagedDigest) {
    throw new Error(
      `finalize_digest_mismatch: staged entry hashes to ${stagedDigest}, staged approval carries ${stagedApproval.digest}`,
    );
  }

  // P1-6: plan binding, rollback-window closure confirmation, and live DB pin verification.
  if (!dryRun && !plan) {
    throw new Error("finalize_plan_required: pass --plan <plan.json> to bind finalize cleanup to the staged promotion plan");
  }
  if (plan) {
    assertPlanDigestEquality(plan);
    if (plan.staged !== true) {
      throw new Error(`finalize_plan_invalid: plan for "${slug}" is not a staged plan (staged: true required)`);
    }
    if (plan.app?.slug !== slug || plan.app?.id !== activeEntry.appId) {
      throw new Error(`finalize_plan_mismatch: plan targets ${String(plan.app?.slug)} (${String(plan.app?.id)}), expected ${slug} (${activeEntry.appId})`);
    }
    if (plan.outgoing?.version_id !== activeApproval.appVersionId || plan.outgoing?.manifest_digest !== activeDigest) {
      throw new Error(
        `finalize_plan_mismatch: plan outgoing (${String(plan.outgoing?.version_id)} / ${String(plan.outgoing?.manifest_digest)}) does not match active (${activeApproval.appVersionId} / ${activeDigest})`,
      );
    }
    if (plan.successor?.version_id !== stagedApproval.appVersionId || plan.successor?.manifest_digest !== stagedDigest) {
      throw new Error(
        `finalize_plan_mismatch: plan successor (${String(plan.successor?.version_id)} / ${String(plan.successor?.manifest_digest)}) does not match staged (${stagedApproval.appVersionId} / ${stagedDigest})`,
      );
    }
  }

  const expectedConfirm = `${slug}@${stagedDigest.slice(0, 12)}`;
  const hasValidWindowNote = typeof rollbackWindowClosed === "string" && rollbackWindowClosed.trim().length > 0;
  if (rollbackWindowClosed !== null && rollbackWindowClosed !== undefined && !hasValidWindowNote) {
    throw new Error("finalize_window_not_closed: --rollback-window-closed must be a non-empty confirmation note");
  }
  if (confirmFinalize !== null && confirmFinalize !== undefined && confirmFinalize !== expectedConfirm) {
    throw new Error(`finalize_confirm_mismatch: pass --confirm-finalize ${expectedConfirm}`);
  }
  const hasValidConfirm = confirmFinalize === expectedConfirm;
  if (!dryRun && !hasValidWindowNote && !hasValidConfirm) {
    throw new Error(
      `finalize_window_not_closed: pass --rollback-window-closed "<note>" or --confirm-finalize ${expectedConfirm} to confirm the SQL-only rollback window is closed`,
    );
  }

  if (!dryRun && !readback) {
    throw new Error(
      "finalize_db_evidence_required: pass --readback-json <file> or --db-url <url> to verify the database already pins the staged successor before removing the outgoing entry",
    );
  }
  let evidenceVerified = false;
  if (readback) {
    if (!readback.found || readback.observed?.app?.id !== activeEntry.appId) {
      throw new Error(`finalize_db_evidence_invalid: readback does not match app "${slug}" (${activeEntry.appId})`);
    }
    const dbActiveVersionId = readback.observed?.app?.active_version_id ?? null;
    const dbActiveDigest = readback.observed?.outgoing?.version?.manifest_digest ?? null;
    if (dbActiveVersionId === activeApproval.appVersionId || dbActiveDigest === activeDigest) {
      throw new Error(
        `finalize_db_pin_on_outgoing: refusing to finalize "${slug}" while the database still pins outgoing version (${String(dbActiveVersionId)}); apply SQL cutover to staged successor (${stagedApproval.appVersionId}) first`,
      );
    }
    if (dbActiveVersionId !== stagedApproval.appVersionId || dbActiveDigest !== stagedDigest) {
      throw new Error(
        `finalize_db_pin_not_successor: refusing to finalize "${slug}" because DB active pin (${String(dbActiveVersionId)} / ${String(dbActiveDigest)}) does not match staged successor (${stagedApproval.appVersionId} / ${stagedDigest})`,
      );
    }
    evidenceVerified = Boolean(plan) && (hasValidWindowNote || hasValidConfirm);
  }

  // Guardrail G8: preserve private `agentSources` from the active entry when promoting staged into active.
  const promotedEntry =
    activeEntry.agentSources !== undefined
      ? { ...stagedEntry, agentSources: activeEntry.agentSources }
      : stagedEntry;
  const nextRawActive = [...rawActive];
  nextRawActive[activeIndex] = promotedEntry;
  const nextRawStaged = rawStaged.filter((e) => e?.specialist?.id !== slug);

  const nextVersions = appRecord.versions.map((v) => {
    if (v.state === "active") return { ...v, state: "superseded" };
    if (v.state === "staged") return { ...v, state: "active" };
    return v;
  });
  const nextApprovals = {
    ...approvals,
    apps: approvals.apps.map((a) => (a.slug === slug ? { ...a, versions: nextVersions } : a)),
  };

  const validation = validateCompleteBundledRegistrations({
    rawActive: nextRawActive,
    rawStaged: nextRawStaged,
    approvals: nextApprovals,
  });
  if (validation.activeIssues.length > 0) {
    throw new Error(`finalize_active_invalid: ${validation.activeIssues.join("; ")}`);
  }
  if (validation.stagedIssues.length > 0) {
    throw new Error(`finalize_staged_invalid: ${validation.stagedIssues.map((i) => `[${i.code}] ${i.message}`).join("; ")}`);
  }
  if (validation.glyphIssues.length > 0) {
    throw new Error(`finalize_glyph_invalid: ${validation.glyphIssues.join("; ")}`);
  }
  if (validation.approvalProblems.length > 0) {
    throw new Error(`finalize_approval_invalid: ${validation.approvalProblems.map((p) => p.message).join("; ")}`);
  }

  if (!dryRun) {
    writeFilesAtomically([
      { path: registrationsPath, content: `${JSON.stringify(nextRawActive, null, 2)}\n` },
      { path: stagedRegistrationsPath, content: `${JSON.stringify(nextRawStaged, null, 2)}\n` },
      { path: approvalsPath, content: `${JSON.stringify(nextApprovals, null, 2)}\n` },
    ]);
  }

  return {
    slug,
    promoted_version_id: stagedApproval.appVersionId,
    promoted_digest: stagedDigest,
    superseded_version_id: activeApproval.appVersionId,
    superseded_digest: activeApproval.digest,
    preserved_agent_sources: activeEntry.agentSources !== undefined,
    remaining_staged_count: nextRawStaged.length,
    evidence_verified: evidenceVerified,
    ...(hasValidWindowNote ? { rollback_window_closed: rollbackWindowClosed.trim() } : {}),
    registrations_path: registrationsPath,
    staged_registrations_path: stagedRegistrationsPath,
    approvals_path: approvalsPath,
  };
}

function parseStrictBooleanOption(value, flagName) {
  // parseCliArgs returns boolean true for a flag with no value.
  if (value === "true") return true;
  if (value === "false") return false;
  throw new Error(`invalid_boolean_option: ${flagName} must be "true" or "false"`);
}

function parseStrictIntOption(value, flagName) {
  if (typeof value === "number" && Number.isInteger(value)) return value;
  if (typeof value === "string" && /^\d+$/u.test(value.trim())) {
    const n = Number(value.trim());
    if (Number.isSafeInteger(n)) return n;
  }
  throw new Error(`invalid_integer_option: ${flagName} must be a non-negative integer`);
}

function cmdPlan(positionals, flags) {
  const firstMode = flags.first === true;
  const stageMode = flags.stage === true;
  if (firstMode && stageMode) {
    throw new Error("first_stage_conflict: --stage cannot be combined with --first; first activation has no existing active version");
  }
  if (firstMode && flags["provider-unchanged"] === true) {
    throw new Error(
      "first_provider_unchanged_forbidden: --provider-unchanged is forbidden for first activation (--first); supply fresh --config-sha, --evidence-sha, and --evidence-record",
    );
  }
  if (flags.surface !== undefined && flags.submission !== undefined) {
    throw new Error("submission_surface_conflict: cannot pass both --surface and --submission");
  }
  const slug = positionals[0];
  if (!slug) {
    throw new Error("usage: app-promote plan <slug> [--first --first-config <file> ...] [--document <manifest_digest>] [options]");
  }

  const registrationsPath = flags["registrations-file"] ? resolve(flags["registrations-file"]) : DEFAULT_REGISTRATIONS_PATH;
  const stagedRegistrationsPath = flags["staged-registrations-file"]
    ? resolve(flags["staged-registrations-file"])
    : DEFAULT_STAGED_REGISTRATIONS_PATH;
  const approvalsPath = flags["approvals-file"] ? resolve(flags["approvals-file"]) : DEFAULT_APPROVALS_PATH;
  const bodySqlPath = flags["sql-body"]
    ? resolve(flags["sql-body"])
    : (firstMode ? DEFAULT_FIRST_SQL_BODY_PATH : DEFAULT_SQL_BODY_PATH);
  const readbackSqlPath = flags["sql-readback"] ? resolve(flags["sql-readback"]) : DEFAULT_SQL_READBACK_PATH;

  // P1-3 (G5): refuse plan --stage before touching app-registrations.staged.json when override is defined;
  // for non-staged plan under override, never read app-registrations.staged.json.
  if (stageMode) {
    assertNoAmbientOverrideForStaged("plan --stage");
  }
  const overrideActive = hasAppRegistrationsOverride();

  let firstConfig = null;
  if (firstMode && flags["first-config"] !== undefined) {
    if (typeof flags["first-config"] !== "string" || flags["first-config"].trim().length === 0) {
      throw new Error("first_config_invalid: --first-config requires a JSON file path");
    }
    const parsedConfig = JSON.parse(readFileSync(resolve(flags["first-config"]), "utf8"));
    if (!isPlainObject(parsedConfig)) {
      throw new Error("first_config_invalid: --first-config file must contain a JSON object");
    }
    firstConfig = parsedConfig;
  }

  const rawRegs = JSON.parse(readFileSync(registrationsPath, "utf8"));
  const entries = rawRegs.map((e) => AppRegistrationSchema.parse(e));
  const currentIndex = entries.findIndex((e) => e.specialist.id === slug);
  // An app with no bundled entry is planned from the registry's stored documents (Wave B,
  // B5): the staged source draft's for a first activation, the pinned version's and
  // `--document <manifest_digest>` for a successor. No repository file is read for it or
  // written for it.
  const registryPlan = currentIndex === -1
    ? resolveRegistryPlanRegistrations({
        slug,
        registrationsPath,
        dbUrl: flags["readback-json"] ? null : (flags["db-url"] ?? process.env.DATABASE_URL ?? null),
        firstMode,
        stageMode,
        sourceDraftId: typeof flags["source-draft"] === "string"
          ? flags["source-draft"]
          : (firstConfig?.source_draft_id ?? firstConfig?.source_draft?.id ?? null),
        documentDigest: typeof flags.document === "string" ? flags.document : null,
      })
    : null;
  if (currentIndex !== -1 && flags.document !== undefined) {
    throw new Error(`document_flag_invalid: --document names a stored registry document and "${slug}" has a bundled entry`);
  }
  const currentRegistration = registryPlan ? registryPlan.current : entries[currentIndex];
  const existingRawStaged = overrideActive ? [] : readOptionalStagedRegistrations(stagedRegistrationsPath);
  if (!Array.isArray(existingRawStaged)) {
    throw new Error(`staged_invalid: ${stagedRegistrationsPath} must be a JSON array`);
  }

  const resolvedEvidenceRecord =
    typeof flags["evidence-record"] === "string"
      ? flags["evidence-record"]
      : (firstMode ? firstConfig?.evidence?.evidence_record : undefined);
  const resolvedEvidenceSha =
    Object.hasOwn(flags, "evidence-sha")
      ? flags["evidence-sha"]
      : (firstMode ? (firstConfig?.evidence?.evidence_digest ?? null) : null);
  const resolvedEvidenceShaProvided =
    Object.hasOwn(flags, "evidence-sha") || (firstMode && firstConfig?.evidence?.evidence_digest !== undefined);

  let candidateRegistration = registryPlan ? registryPlan.candidate : currentRegistration;
  let verifiedSubmission = null;
  let submissionMerged = null;
  let nextRawStaged = existingRawStaged;
  if (flags.surface !== undefined) {
    if (typeof flags.surface !== "string" || flags.surface.trim().length === 0) {
      throw new Error("surface_invalid: --surface requires a file path");
    }
    const rawSurface = JSON.parse(readFileSync(resolve(flags.surface), "utf8"));
    const adapted = mergeLegacySurfaceAdapter(currentRegistration, rawSurface);
    candidateRegistration = adapted.registration;
  } else if (flags.submission !== undefined) {
    verifiedSubmission = loadAndVerifySubmissionBundle(flags.submission);
    submissionMerged = mergeSubmissionIntoRegistration(currentRegistration, verifiedSubmission);
    candidateRegistration = submissionMerged.registration;
    assertSubmissionEvidenceBoundary({
      verifiedBundle: verifiedSubmission,
      evidenceRecord: typeof resolvedEvidenceRecord === "string" ? resolvedEvidenceRecord : undefined,
      evidenceSha: resolvedEvidenceSha,
      evidenceShaProvided: resolvedEvidenceShaProvided,
      providerUnchanged: !firstMode && flags["provider-unchanged"] === true,
      providerChanged: firstMode || flags["provider-changed"] === true,
      repoRoot: REPO_ROOT,
    });
  } else if (stageMode) {
    const existingForSlug = existingRawStaged.find((e) => e?.specialist?.id === slug);
    if (!existingForSlug) {
      throw new Error(
        `staged_candidate_missing: --stage without --surface or --submission requires a candidate entry for "${slug}" in ${stagedRegistrationsPath}`,
      );
    }
    candidateRegistration = existingForSlug;
  }

  if (stageMode) {
    if ((flags.surface !== undefined || flags.submission !== undefined)
      && existingRawStaged.some((e) => e?.specialist?.id === slug)) {
      throw new Error(
        `staged_already_present: slug "${slug}" already has a staged entry in ${stagedRegistrationsPath}; run "app-promote unstage ${slug}" or "app-promote finalize ${slug}" first`,
      );
    }
    // Guardrail G8: strip private agentSources when deriving staged entry from --surface/--submission;
    // hand-authored entries in app-registrations.staged.json that include agentSources are refused below.
    if (flags.surface !== undefined || flags.submission !== undefined) {
      const { agentSources: _omitAgentSources, ...stagedWithoutAgentSources } = candidateRegistration;
      candidateRegistration = stagedWithoutAgentSources;
      nextRawStaged = [...existingRawStaged, candidateRegistration];
    } else {
      nextRawStaged = existingRawStaged;
    }
    // Enforce Guardrails G2, G3, G8, and G9 before reading DB or writing any file.
    parseStagedAppRegistrations(entries, nextRawStaged);
    candidateRegistration = AppRegistrationSchema.parse(candidateRegistration);
  }

  const firstSourceDraftId = firstMode
    ? (typeof flags["source-draft"] === "string"
        ? flags["source-draft"]
        : (firstConfig?.source_draft_id ?? firstConfig?.source_draft?.id ?? undefined))
    : undefined;

  let readback;
  if (flags["readback-json"]) {
    readback = JSON.parse(readFileSync(resolve(flags["readback-json"]), "utf8"));
  } else {
    const dbUrl = flags["db-url"] ?? process.env.DATABASE_URL;
    readback = runReadback({
      dbUrl,
      appId: currentRegistration.appId,
      slug,
      lifecycleSourceVersionId: flags["lifecycle-from"] ?? "",
      draftVersionId: firstMode && typeof firstSourceDraftId === "string" ? firstSourceDraftId : "",
      includeFirstContext: firstMode,
      readbackSqlPath,
    });
  }

  if (!firstMode && verifiedSubmission && flags["provider-unchanged"] === true) {
    assertOutgoingEvidenceNotFromBundle(
      verifiedSubmission,
      readback?.observed?.outgoing?.version?.conformance_evidence_digest ?? null,
    );
  }

  if (flags.embed === true && flags["no-embed"] === true) {
    throw new Error("launch_embed_conflict: cannot pass both --embed and --no-embed");
  }
  if (flags.launch === true) {
    throw new Error("launch_invalid: --launch requires a value (v1|v2|absent)");
  }
  if (flags["launch-state"] === true) {
    throw new Error("launch_invalid: --launch-state requires a value (enabled|disabled)");
  }

  const dateYyyymmdd = typeof flags.date === "string" ? flags.date : formatDateYyyymmdd();
  const sqlBodySha256 = fileSha256Hex(bodySqlPath);
  const tag = typeof flags.tag === "string" ? flags.tag : (firstMode ? "first" : "update");

  let plan;
  let diff;
  if (firstMode) {
    const cfgExpected = isPlainObject(firstConfig?.expected) ? firstConfig.expected : {};
    const cfgGrants = isPlainObject(firstConfig?.grants) ? firstConfig.grants : {};
    const cfgElig = isPlainObject(cfgGrants.eligibility) ? cfgGrants.eligibility : {};
    const cfgRoster = isPlainObject(cfgGrants.roster) ? cfgGrants.roster : {};
    const cfgEvidence = isPlainObject(firstConfig?.evidence) ? firstConfig.evidence : {};

    const firstReturnUris = Object.hasOwn(flags, "return-uris")
      ? parseCsvList(flags["return-uris"])
      : cfgExpected.return_uris;
    const firstLifecycle =
      flags["no-lifecycle"] === true
        ? null
        : typeof flags.lifecycle === "string"
          ? JSON.parse(readFileSync(resolve(flags.lifecycle), "utf8"))
          : cfgExpected.lifecycle;
    const firstNetworkOrigins =
      typeof flags["network-origins"] === "string"
        ? JSON.parse(readFileSync(resolve(flags["network-origins"]), "utf8"))
        : cfgExpected.network_origins;
    const firstActionCaps =
      typeof flags["action-capabilities"] === "string"
        ? JSON.parse(readFileSync(resolve(flags["action-capabilities"]), "utf8"))
        : cfgExpected.action_capabilities;
    const firstPanel =
      flags["no-panel"] === true
        ? null
        : typeof flags.panel === "string"
          ? JSON.parse(readFileSync(resolve(flags.panel), "utf8"))
          : (submissionMerged?.panel ?? cfgExpected.panel);

    const cfgLaunch = isPlainObject(cfgExpected.launch) ? { ...cfgExpected.launch } : {};
    const submissionLaunch = submissionMerged?.launch ?? null;
    if (typeof flags.launch === "string") {
      if (flags.launch === "absent") {
        cfgLaunch.state = "absent";
      } else if (flags.launch === "v1") {
        cfgLaunch.profile = "atum.app-launch/1";
      } else if (flags.launch === "v2") {
        cfgLaunch.profile = "atum.app-launch/2";
      } else {
        throw new Error(`launch_invalid: unsupported --launch "${flags.launch}" (expected v1|v2|absent)`);
      }
    } else if (submissionLaunch && cfgLaunch.profile === undefined && cfgLaunch.state !== "absent") {
      cfgLaunch.profile = submissionLaunch.profile;
    }
    if (typeof flags["launch-state"] === "string") {
      cfgLaunch.state = flags["launch-state"];
    }
    if (typeof flags["launch-path"] === "string") {
      cfgLaunch.path = flags["launch-path"];
    } else if (submissionLaunch && cfgLaunch.path === undefined && cfgLaunch.state !== "absent") {
      cfgLaunch.path = submissionLaunch.path;
    }
    if (Object.hasOwn(flags, "launch-routes")) {
      cfgLaunch.session_route_ids = parseCsvList(flags["launch-routes"]);
    } else if (submissionLaunch && cfgLaunch.session_route_ids === undefined && cfgLaunch.state !== "absent") {
      cfgLaunch.session_route_ids = submissionLaunch.session_route_ids;
    }
    if (typeof flags["launch-audience"] === "string") {
      cfgLaunch.audience = flags["launch-audience"];
    }
    if (flags.embed === true) {
      cfgLaunch.embed = true;
    } else if (flags["no-embed"] === true) {
      cfgLaunch.embed = false;
    }

    const firstExpected = {
      return_uris: firstReturnUris,
      lifecycle: firstLifecycle,
      launch: Object.keys(cfgLaunch).length > 0 ? cfgLaunch : undefined,
      network_origins: firstNetworkOrigins,
      action_capabilities: firstActionCaps,
      panel: firstPanel,
    };

    const firstGrants = {
      verification_tier:
        typeof flags["verification-tier"] === "string" ? flags["verification-tier"] : cfgGrants.verification_tier,
      launch_policy:
        typeof flags["launch-policy"] === "string" ? flags["launch-policy"] : cfgGrants.launch_policy,
      eligibility: {
        enabled: Object.hasOwn(flags, "eligibility-enabled")
          ? parseStrictBooleanOption(flags["eligibility-enabled"], "--eligibility-enabled")
          : cfgElig.enabled,
        cohort_gated: Object.hasOwn(flags, "cohort-gated")
          ? parseStrictBooleanOption(flags["cohort-gated"], "--cohort-gated")
          : cfgElig.cohort_gated,
        reason: typeof flags["eligibility-reason"] === "string" ? flags["eligibility-reason"] : cfgElig.reason,
      },
      roster: {
        audience: typeof flags["roster-audience"] === "string" ? flags["roster-audience"] : cfgRoster.audience,
        default: Object.hasOwn(flags, "roster-default")
          ? parseStrictBooleanOption(flags["roster-default"], "--roster-default")
          : cfgRoster.default,
        state: typeof flags["roster-state"] === "string" ? flags["roster-state"] : cfgRoster.state,
        order: Object.hasOwn(flags, "roster-order")
          ? parseStrictIntOption(flags["roster-order"], "--roster-order")
          : cfgRoster.order,
        note: typeof flags["roster-note"] === "string" ? flags["roster-note"] : cfgRoster.note,
      },
      bot_state: typeof flags["bot-state"] === "string" ? flags["bot-state"] : cfgGrants.bot_state,
      operator: typeof flags.operator === "string" ? flags.operator : cfgGrants.operator,
    };

    const firstEvidence = {
      config_digest: typeof flags["config-sha"] === "string" ? flags["config-sha"] : cfgEvidence.config_digest,
      evidence_digest: typeof flags["evidence-sha"] === "string" ? flags["evidence-sha"] : cfgEvidence.evidence_digest,
      evidence_record: typeof flags["evidence-record"] === "string" ? flags["evidence-record"] : cfgEvidence.evidence_record,
    };

    const firstCredentials =
      typeof flags.credentials === "string"
        ? JSON.parse(readFileSync(resolve(flags.credentials), "utf8"))
        : firstConfig?.credentials;
    const firstBot =
      typeof flags["bot-spec"] === "string"
        ? JSON.parse(readFileSync(resolve(flags["bot-spec"]), "utf8"))
        : firstConfig?.bot;
    const firstPrior = isPlainObject(firstConfig?.prior)
      ? {
          ...firstConfig.prior,
          ...(typeof flags["prior-launch-policy"] === "string" ? { launch_policy: flags["prior-launch-policy"] } : {}),
          ...(typeof flags["prior-verification-tier"] === "string" ? { verification_tier: flags["prior-verification-tier"] } : {}),
          ...(typeof flags["prior-roster"] === "string"
            ? { roster: JSON.parse(readFileSync(resolve(flags["prior-roster"]), "utf8")) }
            : {}),
        }
      : undefined;
    const firstRestored = isPlainObject(firstConfig?.restored)
      ? {
          ...firstConfig.restored,
          ...(typeof flags["rollback-reason"] === "string" ? { rollback_reason: flags["rollback-reason"] } : {}),
          ...(typeof flags["restored-roster-note"] === "string" ? { roster_note: flags["restored-roster-note"] } : {}),
        }
      : undefined;

    ({ plan, diff } = buildFirstActivationPlan({
      slug,
      currentRegistration,
      candidateRegistration,
      readback,
      sourceDraftId: firstSourceDraftId,
      expected: firstExpected,
      transport: firstConfig?.transport,
      open: firstConfig?.open,
      grants: firstGrants,
      evidence: firstEvidence,
      credentials: firstCredentials,
      bot: firstBot,
      prior: firstPrior,
      restored: firstRestored,
      tag,
      labelPrefix: typeof flags["label-prefix"] === "string" ? flags["label-prefix"] : null,
      dateYyyymmdd,
      successorVersionId: typeof flags["successor-id"] === "string" ? flags["successor-id"] : randomUUID(),
      providerUnchanged: flags["provider-unchanged"] === true,
      staged: stageMode,
      sqlBodySha256,
    }));
  } else {
    let panelOverride;
    if (flags.panel) {
      panelOverride = JSON.parse(readFileSync(resolve(flags.panel), "utf8"));
    } else if (submissionMerged?.panel && flags["no-panel"] !== true) {
      panelOverride = submissionMerged.panel;
    }
    const submissionLaunch = submissionMerged?.launch ?? null;
    const hasExplicitLaunchFlag = typeof flags.launch === "string";
    const effectiveLaunchMode = hasExplicitLaunchFlag
      ? flags.launch
      : submissionLaunch
        ? (submissionLaunch.profile === "atum.app-launch/1" ? "v1" : "v2")
        : undefined;
    const launchProposedBySubmission = Boolean(submissionLaunch && effectiveLaunchMode !== "absent");
    const effectiveLaunchPath =
      typeof flags["launch-path"] === "string"
        ? flags["launch-path"]
        : (submissionLaunch?.path ?? undefined);
    const hasExplicitLaunchRoutesFlag = Object.hasOwn(flags, "launch-routes");
    const explicitLaunchRoutes = hasExplicitLaunchRoutesFlag ? parseCsvList(flags["launch-routes"]) : null;
    const launchRoutesExplicit =
      hasExplicitLaunchRoutesFlag || (submissionLaunch !== null && effectiveLaunchMode !== "absent");
    const effectiveLaunchRoutes = hasExplicitLaunchRoutesFlag
      ? explicitLaunchRoutes
      : (submissionLaunch ? submissionLaunch.session_route_ids : []);

    const embed = flags.embed === true ? true : flags["no-embed"] === true ? false : undefined;
    const priorMaxRaw = flags["prior-unlink-max"];
    const priorUnlinkMax = priorMaxRaw === undefined ? 0 : Number(priorMaxRaw);

    ({ plan, diff } = buildPromotionPlan({
      slug,
      currentRegistration,
      candidateRegistration,
      readback,
      tag,
      dateYyyymmdd,
      successorVersionId: typeof flags["successor-id"] === "string" ? flags["successor-id"] : randomUUID(),
      launchMode: effectiveLaunchMode,
      launchState: typeof flags["launch-state"] === "string" ? flags["launch-state"] : undefined,
      launchPath: effectiveLaunchPath,
      launchRoutes: effectiveLaunchRoutes,
      launchRoutesExplicit,
      launchProposedBySubmission,
      launchAudience: typeof flags["launch-audience"] === "string" ? flags["launch-audience"] : undefined,
      embed,
      panelOverride,
      noPanel: flags["no-panel"] === true,
      providerUnchanged: flags["provider-unchanged"] === true,
      providerChanged: flags["provider-changed"] === true,
      configSha: typeof flags["config-sha"] === "string" ? flags["config-sha"] : undefined,
      evidenceSha: typeof flags["evidence-sha"] === "string" ? flags["evidence-sha"] : undefined,
      evidenceRecord: typeof flags["evidence-record"] === "string" ? flags["evidence-record"] : undefined,
      priorUnlinkForward: parseCsvList(flags["prior-unlink-forward"]),
      priorUnlinkRollback: parseCsvList(flags["prior-unlink-rollback"]),
      priorUnlinkMax,
      windowBotState: typeof flags["window-bot-state"] === "string" ? flags["window-bot-state"] : null,
      staged: stageMode,
      sqlBodySha256,
    }));
  }

  const planPath = flags.out
    ? resolve(flags.out)
    : resolve(DEFAULT_PROMOTIONS_DIR, `${slug}-${tag}-${dateYyyymmdd}.plan.json`);
  if (existsSync(planPath)) {
    throw new Error(`plan_exists_immutable: refusing to overwrite existing immutable plan at ${planPath}`);
  }

  // A registry-evidence reference must resolve to this app's retained record before any
  // file is written (Wave B, B5). A plan built from a saved readback is checked at rehearse.
  const planDbUrl = flags["readback-json"] ? null : (flags["db-url"] ?? process.env.DATABASE_URL ?? null);
  const planEvidenceCheck = planDbUrl && !flags["dry-run"]
    ? assertRegistryEvidenceReference({ dbUrl: planDbUrl, plan })
    : null;

  // P2 G10: prepare and validate EVERY output in memory before writing ANY file so a
  // validation error never strands an immutable plan file or leaves a half-updated tree.
  const planContent = `${JSON.stringify(plan, null, 2)}\n`;
  if (!flags["dry-run"]) {
    const filesToWrite = [{ path: planPath, content: planContent }];
    if (!flags["no-write-repo"] && !registryPlan) {
      const planRecordPath = toRepoRelativeDocsPath(planPath, REPO_ROOT);
      const evidenceRecordFallback = firstMode
        ? plan.evidence.evidence_record
        : plan.successor.provider_build.evidence_record;
      const recordForApprovals = DOCS_PATH_RE.test(planRecordPath)
        ? planRecordPath
        : evidenceRecordFallback;
      if (stageMode) {
        const nextApprovals = updateApprovalsForPlan({
          slug,
          appId: plan.app.id,
          outgoingVersionId: plan.outgoing.version_id,
          successorVersionId: plan.successor.version_id,
          successorDigest: plan.successor.manifest_digest,
          successorLabel: plan.successor.label,
          planRecordPath: recordForApprovals,
          registrations: entries,
          staged: true,
          stagedRegistrations: nextRawStaged,
          approvalsPath,
        });
        filesToWrite.push(
          { path: stagedRegistrationsPath, content: `${JSON.stringify(nextRawStaged, null, 2)}\n` },
          { path: approvalsPath, content: `${JSON.stringify(nextApprovals, null, 2)}\n` },
        );
      } else {
        const nextRawRegs = [...rawRegs];
        nextRawRegs[currentIndex] = candidateRegistration;
        const nextParsedRegs = nextRawRegs.map((e) => AppRegistrationSchema.parse(e));
        const nextApprovals = updateApprovalsForPlan({
          slug,
          appId: plan.app.id,
          outgoingVersionId: firstMode ? null : plan.outgoing.version_id,
          successorVersionId: plan.successor.version_id,
          successorDigest: plan.successor.manifest_digest,
          successorLabel: plan.successor.label,
          planRecordPath: recordForApprovals,
          registrations: nextParsedRegs,
          staged: false,
          firstActivation: firstMode,
          stagedRegistrations: existingRawStaged,
          approvalsPath,
          ignoreStaged: overrideActive,
        });
        if (flags.surface || flags.submission) {
          filesToWrite.push({ path: registrationsPath, content: `${JSON.stringify(nextRawRegs, null, 2)}\n` });
        }
        filesToWrite.push({ path: approvalsPath, content: `${JSON.stringify(nextApprovals, null, 2)}\n` });
      }
    }
    writeFilesAtomically(filesToWrite);
  }

  // The registry keeps the plan's metadata beside its other records (Wave B, B5). A plan
  // built from a saved readback has no database here; `rehearse` records it instead, and
  // a failure is reported in full because the plan file is immutable once written.
  let registryPlanRecord = { recorded: false, reason: flags["dry-run"] ? "dry_run" : "no_database" };
  if (!flags["dry-run"] && planDbUrl) {
    try {
      registryPlanRecord = {
        recorded: true,
        ...ensurePlanRecord({
          dbUrl: planDbUrl,
          plan,
          planSha256: sha256Hex(planContent),
          label: operatorLabelFrom(flags),
        }),
      };
    } catch (error) {
      registryPlanRecord = { recorded: false, reason: "failed", error: sanitizeSecretText(error.message, [planDbUrl]) };
    }
  }

  console.log(
    JSON.stringify(
      {
        ok: true,
        plan_path: planPath,
        plan_sha256: sha256Hex(`${JSON.stringify(plan, null, 2)}\n`),
        registry_plan_record: registryPlanRecord,
        ...(registryPlan ? { registry_documents: registryPlan.documents } : {}),
        ...(planEvidenceCheck ? { evidence_reference: planEvidenceCheck } : {}),
        diff,
        ...(verifiedSubmission
          ? {
              submission: {
                profile: APP_SUBMISSION_PROFILE,
                submission_digest: verifiedSubmission.submissionDigest,
                report_sha256: verifiedSubmission.reportFileSha256,
                app_revision: verifiedSubmission.report.app_revision,
                look_asset_count: verifiedSubmission.lookAssets.length,
              },
            }
          : {}),
      },
      null,
      2,
    ),
  );
}

/** A stored registration document as a parsed entry. Its bytes must hash to the digest that names it. */
function registrationFromRegistry({ dbUrl, digest, appId, what, registrationsPath }) {
  const stored = readRegistryDocument({ dbUrl, digest });
  if (!stored || typeof stored.document !== "string" || stored.app_id !== appId) {
    throw new Error(`registry_document_missing: ${what} (${digest}) is not a stored document of this app; run "app-promote document put" or "stage"`);
  }
  const { entry: registration, document } = admitRegistrationDocument({
    raw: JSON.parse(stored.document), bundledRegistrationsPath: registrationsPath,
  });
  if (document !== stored.document || appRegistrationDigest(registration) !== digest || registration.appId !== appId) {
    throw new Error(`registry_document_digest_mismatch: ${what} does not parse back to ${digest}`);
  }
  return registration;
}

/**
 * The registrations `plan` works from when the slug has no bundled entry: read from the
 * registry by content address, never from a repository file.
 */
function resolveRegistryPlanRegistrations({ slug, registrationsPath, dbUrl, firstMode, stageMode, sourceDraftId, documentDigest }) {
  const app = dbUrl ? readRegistryAppBySlug({ dbUrl, slug }) : null;
  if (!app) {
    throw new Error(`unknown_app: slug "${slug}" not found in ${registrationsPath}${dbUrl ? " or in the registry" : ""}`);
  }
  if (stageMode) {
    throw new Error("registry_plan_stage_unsupported: --stage is the bundled side-by-side flow; an app with no bundled entry is staged with app-promote stage");
  }
  if (firstMode) {
    if (documentDigest !== null) {
      throw new Error("document_flag_invalid: a first activation is planned from its source draft's document; --document is for a successor");
    }
    if (typeof sourceDraftId !== "string") {
      throw new Error("first_source_draft_missing: a first activation with no bundled entry names its staged source draft (--source-draft or first-config source_draft_id)");
    }
    const draft = readRegistryVersion({ dbUrl, versionId: sourceDraftId });
    if (!draft?.version || draft.version.app_id !== app.id || draft.version.status !== "draft") {
      throw new Error(`first_source_draft_missing: ${sourceDraftId} is not a draft of "${slug}"; run app-promote stage first`);
    }
    const registration = registrationFromRegistry({
      dbUrl, registrationsPath, digest: draft.version.manifest_digest, appId: app.id, what: "the source draft's document",
    });
    return { current: registration, candidate: registration, documents: { candidate: draft.version.manifest_digest } };
  }
  if (!app.active_version_id) {
    throw new Error(`no_active_version: app "${slug}" has no pinned version; plan its first activation with --first`);
  }
  const pinned = readRegistryVersion({ dbUrl, versionId: app.active_version_id });
  const current = registrationFromRegistry({
    dbUrl, registrationsPath, digest: pinned.version.manifest_digest, appId: app.id, what: "the pinned version's document",
  });
  const candidate = documentDigest === null
    ? current
    : registrationFromRegistry({ dbUrl, registrationsPath, digest: documentDigest, appId: app.id, what: "--document" });
  return {
    current,
    candidate,
    documents: { current: pinned.version.manifest_digest, candidate: documentDigest ?? pinned.version.manifest_digest },
  };
}

/** The registry flags `rehearse`, `apply` and `rollback` share (Wave B, B5). */
function registryCliContext(planPath, flags) {
  if (flags.approval !== undefined && (typeof flags.approval !== "string" || !flags.approval)) {
    throw new Error("approval_required: --approval needs a sidecar file");
  }
  const explicitApproval = typeof flags.approval === "string" ? resolve(flags.approval) : null;
  const siblingApproval = defaultApprovalPath(planPath);
  return {
    approvalPath: explicitApproval ?? (existsSync(siblingApproval) ? siblingApproval : null),
    trustPath: typeof flags.trust === "string" ? resolve(flags.trust) : null,
    journalPath: typeof flags.journal === "string" ? resolve(flags.journal) : defaultSiblingPath(planPath, "operations"),
    operatorLabel: operatorLabelFrom(flags),
    explicitOperationId: typeof flags.operation === "string" ? flags.operation : null,
    newOperation: flags["new-operation"] === true,
  };
}

/** A digest with no bundled or staged entry is served from the registry alone. */
function hasBundledEntry(digest, registrationsPath, stagedRegistrationsPath) {
  return Object.hasOwn(documentsFromRegistrationFiles([registrationsPath, stagedRegistrationsPath]), digest);
}

/** What the signed rollback pass inserted is what the statement approves. */
function assertBoundDeclarations(registry, execResult) {
  if (registry?.material !== "bind") return;
  const held = declarationsDigest(execResult.result.registry?.declarations);
  if (held !== registry.declarationsDigest) {
    throw new Error(
      "approval_refused:registry_statement_mismatch:tuple_mismatch:declarations_digest: the statement does not approve the declarations this plan inserts",
    );
  }
}

async function cmdRehearse(positionals, flags) {
  const planPath = positionals[0] ? resolve(positionals[0]) : null;
  if (!planPath) {
    throw new Error(
      "usage: app-promote rehearse <plan.json> [--op promote|activate|rollback] [--db-url <url>] [--local-db-url <url> | --local-template-db-url <url>] [--rollback-shell-commit <sha>] [--out <rehearsal.json>]",
    );
  }
  const dbUrl = flags["db-url"] ?? process.env.DATABASE_URL;
  const readbackSqlPath = flags["sql-readback"] ? resolve(flags["sql-readback"]) : DEFAULT_SQL_READBACK_PATH;
  const registrationsPath = flags["registrations-file"] ? resolve(flags["registrations-file"]) : DEFAULT_REGISTRATIONS_PATH;
  const stagedRegistrationsPath = flags["staged-registrations-file"]
    ? resolve(flags["staged-registrations-file"])
    : DEFAULT_STAGED_REGISTRATIONS_PATH;
  const approvalsPath = flags["approvals-file"] ? resolve(flags["approvals-file"]) : DEFAULT_APPROVALS_PATH;

  const { plan, planSha256 } = readUnsignedPlan(planPath);
  assertPlanDigestEquality(plan);
  const isFirst = plan.kind === "first";
  const rawOp = typeof flags.op === "string" ? flags.op : (isFirst ? "activate" : "promote");
  if (!isFirst && rawOp === "activate") {
    throw new Error('invalid_op: --op activate is only valid for kind=first plans; use --op promote for successor plans');
  }
  const op = isFirst && rawOp === "promote" ? "activate" : rawOp;
  const bodySqlPath = flags["sql-body"] ? resolve(flags["sql-body"]) : defaultSqlBodyPathForPlan(plan);
  if (plan.staged === true) {
    assertNoAmbientOverrideForStaged("rehearse (staged)");
  }
  const bodySha256 = fileSha256Hex(bodySqlPath);
  if (plan.sql_body_sha256 !== bodySha256) {
    throw new Error(`sql_body_sha256_mismatch: plan pins ${plan.sql_body_sha256}, current body is ${bodySha256}`);
  }

  // P0: Validate local rehearsal DB arguments BEFORE executing ANY SQL!
  const localDbUrl = typeof flags["local-db-url"] === "string" ? flags["local-db-url"] : null;
  const localTemplateDbUrl = typeof flags["local-template-db-url"] === "string" ? flags["local-template-db-url"] : null;
  if (localDbUrl && localTemplateDbUrl && localDbUrl !== localTemplateDbUrl) {
    throw new Error("local_rehearsal_ambiguous_flags: pass at most one of --local-db-url or --local-template-db-url");
  }
  if (localDbUrl) {
    assertSafeLocalRehearsalDbUrl(localDbUrl, dbUrl);
  }
  if (localTemplateDbUrl) {
    assertSafeLocalRehearsalDbUrl(localTemplateDbUrl, dbUrl);
  }

  const registryContext = registryCliContext(planPath, flags);

  // Verify an explicit sidecar before any SQL, including when rehearsing a rollback.
  // Rollbacks themselves authorize only the target's current stored generation.
  const supplied = registryContext.approvalPath && (op !== "rollback" || flags.approval)
    ? { sidecar: readSidecar(registryContext.approvalPath), trust: loadTrustConfig({ path: registryContext.trustPath }).config }
    : null;
  if (supplied) verifyPlanSidecar({ plan, planSha256, ...supplied });

  const preReadback = runReadback({
    dbUrl,
    appId: plan.app.id,
    slug: plan.app.slug,
    lifecycleSourceVersionId: isFirst ? "" : (plan.observed?.lifecycle_source?.version_id ?? ""),
    successorVersionId: plan.successor.version_id,
    draftVersionId: isFirst ? plan.source_draft.id : "",
    includeFirstContext: isFirst,
    readbackSqlPath,
  });
  if (!preReadback.found) {
    throw new Error(`app_not_found: app ${plan.app.id} (${plan.app.slug}) not found`);
  }

  const classification = isFirst
    ? classifyFirstActivationTransition(
        op,
        preReadback.observed.app.active_version_id,
        plan.successor.version_id,
        preReadback.successor_state,
      )
    : classifyTransition(
        op,
        preReadback.observed.app.active_version_id,
        plan.outgoing.version_id,
        plan.successor.version_id,
        preReadback.successor_state,
      );
  if (!classification.isWrite) {
    throw new Error(
      `rehearse_not_write_transition: current state classifies as verification-only "${classification.transition}"; rehearsal is only for write transitions`,
    );
  }

  // With a sidecar this is the signed rehearsal: the signature is verified here, before
  // the transaction, and the body binds it and rolls back. Without one the body records
  // an unsigned rehearsal, which runs every other step and can never be committed.
  const rehearsalRegistry = registryContext.approvalPath
    ? resolveRegistryExecution({
        dbUrl,
        plan,
        planSha256,
        transition: classification.transition,
        operationId: randomUUID(),
        operatorLabel: registryContext.operatorLabel,
        sidecar: supplied?.sidecar ?? null,
        trust: supplied?.trust ?? (classification.transition === "first_rollback"
          ? null
          : loadTrustConfig({ path: registryContext.trustPath }).config),
      })
    : null;

  // No registry writes until a supplied approval has passed local verification.
  const evidenceReference = assertRegistryEvidenceReference({ dbUrl, plan });
  const planRecord = ensurePlanRecord({ dbUrl, plan, planSha256, label: registryContext.operatorLabel });

  // (a) Target DB rehearsal inside BEGIN ... ROLLBACK with 4 rollback proofs
  const execResult = runBoundSql({
    dbUrl,
    plan,
    expectTransition: classification.transition,
    mode: "rollback",
    bodySqlPath,
    planSha256,
    registry: await withApplyRecheck(rehearsalRegistry),
  });
  assertBoundDeclarations(rehearsalRegistry, execResult);
  const proofA = verifyRehearsalTextIsRollbackOnly(execResult.renderedSql);
  if (execResult.finalTag !== "ROLLBACK") {
    throw new Error(`rehearsal_proof_failed: final command tag was "${String(execResult.finalTag)}", expected "ROLLBACK"`);
  }
  const postReadback = runReadback({
    dbUrl,
    appId: plan.app.id,
    slug: plan.app.slug,
    lifecycleSourceVersionId: isFirst ? "" : (plan.observed?.lifecycle_source?.version_id ?? ""),
    successorVersionId: plan.successor.version_id,
    draftVersionId: isFirst ? plan.source_draft.id : "",
    includeFirstContext: isFirst,
    readbackSqlPath,
  });
  const fingerprintEqual =
    canonicalJson(postReadback.fingerprint) === canonicalJson(preReadback.fingerprint);
  if (!fingerprintEqual) {
    throw new Error("rehearsal_proof_failed: post-rehearsal fingerprint on new connection differs from pre-rehearsal fingerprint");
  }
  const isInsertTransition =
    classification.transition === "promote_insert" || classification.transition === "first_activate";
  const successorAbsentOnInsert = isInsertTransition
    ? postReadback.successor_state?.row_state === "absent"
    : null;
  if (isInsertTransition && successorAbsentOnInsert !== true) {
    throw new Error(`rehearsal_proof_failed: successor row was not absent after ${classification.transition} rehearsal rollback`);
  }

  // (b) Plan-specific local PG17 sequence seeded from plan inside a fresh ephemeral DB (P0, P1-2, P1b)
  const registryDocuments = collectPlanDocuments({ dbUrl, plan, registrationPaths: [registrationsPath, stagedRegistrationsPath] });
  const localSequence = await runPlanSpecificLocalSequence({
    plan,
    planSha256,
    bodySqlPath,
    localDbUrl,
    localTemplateDbUrl,
    targetDbUrl: dbUrl,
    registryDocuments,
  });

  // (c) Prepared rollback-tree verification (app-registration.mjs --check + approvals test) (P1-2, P1b).
  // A successor with no bundled or staged entry changes no repository file, so there is
  // no tree to roll back; the rehearsal says so and apply requires readiness instead.
  const registryOnly = !hasBundledEntry(plan.successor.manifest_digest, registrationsPath, stagedRegistrationsPath);
  const rollbackTreeCheck = registryOnly
    ? { passed: true, registry_only: true, plan_sha256: planSha256 }
    : verifyRollbackTree({
        plan,
        planSha256,
        shellCommit: typeof flags["rollback-shell-commit"] === "string"
          ? flags["rollback-shell-commit"]
          : (typeof flags["shell-commit"] === "string" ? flags["shell-commit"] : null),
        predecessorRegistrationsPath: typeof flags["predecessor-registrations"] === "string"
          ? resolve(flags["predecessor-registrations"])
          : null,
        registrationsPath,
        stagedRegistrationsPath,
        approvalsPath,
      });

  // What `sign` needs and cannot compute offline: the generation the next approval must
  // carry and the approval it supersedes. Read here, where the executor is connected.
  const successorRead = readRegistryVersion({ dbUrl, versionId: plan.successor.version_id });
  const outgoingRead = isFirst ? null : readRegistryVersion({ dbUrl, versionId: plan.outgoing.version_id });
  const rehearsalRecord = appendRehearsalRecord({
    dbUrl,
    plan,
    planSha256,
    label: registryContext.operatorLabel,
    transition: classification.transition,
    signed: rehearsalRegistry !== null,
    statementSha256: execResult.result.registry?.statement_sha256 ?? null,
  });

  const rehearsal = {
    profile: REHEARSAL_PROFILE,
    plan_kind: plan.kind,
    plan_path: isAbsolute(planPath) ? relative(REPO_ROOT, planPath) : planPath,
    plan_sha256: planSha256,
    sql_body_sha256: bodySha256,
    op,
    transition: classification.transition,
    rehearsed_at: new Date().toISOString(),
    pre_state_fingerprint: preReadback.fingerprint,
    production_result: execResult.result,
    rollback_proof: {
      rendered_ends_in_rollback_no_commit: proofA,
      final_command_tag: execResult.finalTag,
      fresh_connection_fingerprint_equal: fingerprintEqual,
      successor_absent_on_insert: successorAbsentOnInsert,
    },
    local_sequence: localSequence,
    rollback_tree_check: rollbackTreeCheck,
    registry: {
      signed: rehearsalRegistry !== null,
      approval_key_id: rehearsalRegistry?.keyId ?? null,
      successor_document: registryDocuments[plan.successor.manifest_digest],
      next_generation: readNextGeneration({ dbUrl, appId: plan.app.id }),
      successor_approval_id: successorRead?.approval?.approval_id ?? null,
      // A rollback re-pins the outgoing version and requires its current approval.
      outgoing_approval_current: isFirst
        ? null
        : Boolean(outgoingRead?.approval) && !outgoingRead.approval.withdrawal,
      evidence_reference: evidenceReference,
      plan_record_id: planRecord.id,
      rehearsal_record_id: rehearsalRecord.id,
    },
  };

  const outPath = flags.out ? resolve(flags.out) : defaultSiblingPath(planPath, "rehearsal");
  mkdirSync(dirname(outPath), { recursive: true });
  writeFileSync(outPath, `${JSON.stringify(rehearsal, null, 2)}\n`, "utf8");
  console.log(JSON.stringify({ ok: true, rehearsal_path: outPath, rehearsal }, null, 2));
}

async function cmdApplyOrRollback(op, positionals, flags) {
  const planPath = positionals[0] ? resolve(positionals[0]) : null;
  if (!planPath) {
    throw new Error(
      `usage: app-promote ${op === "rollback" ? "rollback" : op === "activate" ? "activate" : "apply"} <plan.json> --confirm <slug>@<digest12> --shell-commit <sha> --shell-deployment <dpl_id> --deployment-record <file> --catalog-url <url> [--db-url <url>]`,
    );
  }
  const dbUrl = flags["db-url"] ?? process.env.DATABASE_URL;
  const readbackSqlPath = flags["sql-readback"] ? resolve(flags["sql-readback"]) : DEFAULT_SQL_READBACK_PATH;
  const rehearsalPath = flags.rehearsal ? resolve(flags.rehearsal) : defaultSiblingPath(planPath, "rehearsal");
  const receiptPath = flags.receipt ? resolve(flags.receipt) : defaultSiblingPath(planPath, "receipt");
  const registrationsPath = flags["registrations-file"] ? resolve(flags["registrations-file"]) : DEFAULT_REGISTRATIONS_PATH;
  const stagedRegistrationsPath = flags["staged-registrations-file"]
    ? resolve(flags["staged-registrations-file"])
    : DEFAULT_STAGED_REGISTRATIONS_PATH;
  const registryContext = registryCliContext(planPath, flags);

  const { plan, planSha256 } = readUnsignedPlan(planPath);
  assertPlanDigestEquality(plan);
  const isFirst = plan.kind === "first";
  if (!isFirst && op === "activate") {
    throw new Error('invalid_op: "activate" is only valid for kind=first plans; use "apply" for successor plans');
  }
  const effectiveOp = isFirst && op === "promote" ? "activate" : op;
  const bodySqlPath = flags["sql-body"] ? resolve(flags["sql-body"]) : defaultSqlBodyPathForPlan(plan);
  if (plan.staged === true) {
    assertNoAmbientOverrideForStaged(effectiveOp === "promote" ? "apply (staged)" : "rollback (staged)");
  }
  const bodySha256 = fileSha256Hex(bodySqlPath);
  if (plan.sql_body_sha256 !== bodySha256) {
    throw new Error(`sql_body_sha256_mismatch: plan pins ${plan.sql_body_sha256}, current body is ${bodySha256}`);
  }

  // P0: Validate local rehearsal DB arguments BEFORE executing ANY SQL!
  const localDbUrl = typeof flags["local-db-url"] === "string" ? flags["local-db-url"] : null;
  const localTemplateDbUrl = typeof flags["local-template-db-url"] === "string" ? flags["local-template-db-url"] : null;
  if (localDbUrl && localTemplateDbUrl && localDbUrl !== localTemplateDbUrl) {
    throw new Error("local_rehearsal_ambiguous_flags: pass at most one of --local-db-url or --local-template-db-url");
  }
  if (localDbUrl) {
    assertSafeLocalRehearsalDbUrl(localDbUrl, dbUrl);
  }
  if (localTemplateDbUrl) {
    assertSafeLocalRehearsalDbUrl(localTemplateDbUrl, dbUrl);
  }

  const targetDigest = isFirst
    ? plan.successor.manifest_digest
    : (effectiveOp === "promote" ? plan.successor.manifest_digest : plan.outgoing.manifest_digest);
  const targetVersionId = isFirst
    ? (effectiveOp === "activate" ? plan.successor.version_id : null)
    : (effectiveOp === "promote" ? plan.successor.version_id : plan.outgoing.version_id);
  const expectedConfirm = `${plan.app.slug}@${targetDigest.slice(0, 12)}`;
  if (flags.confirm !== expectedConfirm) {
    throw new Error(`confirm_mismatch: pass --confirm ${expectedConfirm}`);
  }

  // Optional Git rollback preparation (§3.4.6 / §3.8)
  if (effectiveOp === "rollback" && flags["prepare-git-revert"] === true) {
    const overrideActive = hasAppRegistrationsOverride();
    const stagedPath = flags["staged-registrations-file"]
      ? resolve(flags["staged-registrations-file"])
      : DEFAULT_STAGED_REGISTRATIONS_PATH;
    const revertResult = prepareGitRollbackState({
      slug: plan.app.slug,
      outgoingVersionId: isFirst ? null : plan.outgoing.version_id,
      successorVersionId: plan.successor.version_id,
      outgoingDigest: isFirst ? null : plan.outgoing.manifest_digest,
      firstActivation: isFirst,
      shellCommit: flags["shell-commit"],
      registrationsPath: flags["registrations-file"] ? resolve(flags["registrations-file"]) : DEFAULT_REGISTRATIONS_PATH,
      stagedRegistrationsPath: overrideActive ? null : stagedPath,
      approvalsPath: flags["approvals-file"] ? resolve(flags["approvals-file"]) : DEFAULT_APPROVALS_PATH,
      ignoreStaged: overrideActive,
    });
    console.log(JSON.stringify({ ok: true, git_revert: revertResult }, null, 2));
    return;
  }

  const expectedDomain = typeof flags["shell-domain"] === "string" ? flags["shell-domain"] : DEFAULT_SHELL_DOMAIN;
  const catalogUrl = typeof flags["catalog-url"] === "string" ? flags["catalog-url"] : (process.env.ATUM_CATALOG_URL || null);
  const catalogAuthEnv = typeof flags["catalog-auth-env"] === "string" ? flags["catalog-auth-env"] : "ATUM_CATALOG_AUTH_TOKEN";
  const catalogAuthToken = process.env[catalogAuthEnv] ?? null;

  // Serialize the entire transition + verification + durable receipt append under an
  // exclusive per-plan/target lock so overlapping retries cannot interleave (P1-5).
  const outcome = await withPromotionLock(receiptPath, async () => {
    if (readRegistryAppBySlug({ dbUrl, slug: plan.app.slug })?.revoked) throw new Error("refused:app_revoked");
    const prepared = prepareRegistryOperation({
      dbUrl,
      plan,
      planSha256,
      verb: effectiveOp === "rollback" ? "rollback" : "apply",
      journalPath: registryContext.journalPath,
      newOperation: registryContext.newOperation,
      explicitOperationId: registryContext.explicitOperationId,
      resolve: false,
    });
    if (prepared.recorded) {
      // A lost acknowledgement is a receipt lookup, even after key rotation. Never
      // run the body, re-publish a look, probe the catalog or append a local receipt.
      const app = readRegistryAppBySlug({ dbUrl, slug: plan.app.slug });
      if (prepared.superseded || app?.id !== plan.app.id || app.active_version_id !== targetVersionId) {
        throw new Error(`refused:operation_reused: operation ${prepared.operationId} already committed a different act or the pin moved on; use --new-operation for a new act`);
      }
      return { prepared, overallOk: true, liveVerified: null };
    }
    validateReceiptBeforeMutation(receiptPath, planSha256);
    const readback = runReadback({
      dbUrl,
      appId: plan.app.id,
      slug: plan.app.slug,
      lifecycleSourceVersionId: isFirst ? "" : (plan.observed?.lifecycle_source?.version_id ?? ""),
      successorVersionId: plan.successor.version_id,
      draftVersionId: isFirst ? plan.source_draft.id : "",
      includeFirstContext: isFirst,
      readbackSqlPath,
    });
    if (!readback.found) {
      throw new Error(`app_not_found: app ${plan.app.id} (${plan.app.slug}) not found`);
    }

    const classification = isFirst
      ? classifyFirstActivationTransition(
          effectiveOp,
          readback.observed.app.active_version_id,
          plan.successor.version_id,
          readback.successor_state,
        )
      : classifyTransition(
          effectiveOp,
          readback.observed.app.active_version_id,
          plan.outgoing.version_id,
          plan.successor.version_id,
          readback.successor_state,
        );

    let shellProof = null;
    let registry = null;
    if (classification.isWrite) {
      if (!existsSync(rehearsalPath)) {
        throw new Error(`rehearsal_missing: no rehearsal receipt at ${rehearsalPath}; run rehearse first`);
      }
      const rehearsal = JSON.parse(readFileSync(rehearsalPath, "utf8"));
      const registryOnly = !hasBundledEntry(plan.successor.manifest_digest, registrationsPath, stagedRegistrationsPath);
      validateRehearsalReceipt({
        rehearsal,
        planSha256,
        bodySha256,
        op: effectiveOp,
        transition: classification.transition,
        preStateFingerprint: readback.fingerprint,
        outgoingDigest: isFirst ? null : plan.outgoing.manifest_digest,
        planKind: plan.kind,
        registryOnly,
      });

      // The approval is verified here, locally, before the promotion transaction opens.
      const needsSidecar = classification.transition !== "rollback_repin" && classification.transition !== "first_rollback";
      if (!needsSidecar && flags.approval) {
        verifyPlanSidecar({
          plan, planSha256, sidecar: readSidecar(registryContext.approvalPath),
          trust: loadTrustConfig({ path: registryContext.trustPath }).config,
        });
      }
      registry = resolveRegistryExecution({
        dbUrl,
        plan,
        planSha256,
        transition: classification.transition,
        operationId: prepared.operationId,
        operatorLabel: registryContext.operatorLabel,
        sidecar: needsSidecar && registryContext.approvalPath ? readSidecar(registryContext.approvalPath) : null,
        trust: classification.transition === "first_rollback"
          ? null
          : loadTrustConfig({ path: registryContext.trustPath }).config,
        expectedDeclarationsDigest: rehearsal.production_result?.registry?.declarations
          ? declarationsDigest(rehearsal.production_result.registry.declarations)
          : null,
      });

      assertRegistryEvidenceReference({ dbUrl, plan });
      // F-4 has no predecessor digest. Verify the deployed successor before clearing the pin.
      const stagedMode = plan.staged === true;
      // A registry-only target is served only by a deployment in enforce that trusts this
      // approval's key for the same environment and project. Clearing the pin of a
      // registry-only app (F-4) leaves nothing to serve, so it waits on neither proof.
      const registryServed = !hasBundledEntry(targetDigest, registrationsPath, stagedRegistrationsPath);
      if (classification.transition !== "first_rollback") {
        const entry = registrationFromRegistry({ dbUrl, registrationsPath, digest: targetDigest, appId: plan.app.id, what: "the target document" });
        requirePublishedIcon({ dbUrl, entry });
      }
      shellProof = registryServed && classification.transition === "first_rollback"
        ? { registry_only: true, readiness: "not_required" }
        : registryServed
        ? await requireRegistryReadiness({
            url: readinessUrlFor({
              url: typeof flags["readiness-url"] === "string" ? flags["readiness-url"] : null,
              shellDomain: expectedDomain,
            }),
            authValue: process.env[typeof flags["readiness-auth-env"] === "string"
              ? flags["readiness-auth-env"]
              : "ATUM_REGISTRY_READINESS_AUTH"] ?? null,
            authHeader: typeof flags["readiness-auth-header"] === "string" ? flags["readiness-auth-header"] : "cookie",
            expected: registry.keyId
              ? { keyId: registry.keyId, environment: registry.environment, project: registry.project }
              : {},
          })
        : await verifyDeployedShellProof({
        slug: plan.app.slug,
        targetDigest,
        stagedMode,
        activeDigest: stagedMode ? plan.outgoing.manifest_digest : null,
        stagedDigest: stagedMode ? plan.successor.manifest_digest : null,
        activeVersionId: stagedMode ? plan.outgoing.version_id : null,
        stagedVersionId: stagedMode ? plan.successor.version_id : null,
        shellCommit: flags["shell-commit"],
        shellDeployment: flags["shell-deployment"],
        deploymentRecordPath: flags["deployment-record"] ? resolve(flags["deployment-record"]) : null,
        expectedProjectId: typeof flags["vercel-project-id"] === "string"
          ? flags["vercel-project-id"]
          : (process.env.ATUM_VERCEL_PROJECT_ID || DEFAULT_VERCEL_PROJECT_ID),
        expectedProjectSlug: typeof flags["vercel-project-slug"] === "string"
          ? flags["vercel-project-slug"]
          : (process.env.ATUM_VERCEL_PROJECT_SLUG || null),
        expectedOrgId: typeof flags["vercel-org-id"] === "string"
          ? flags["vercel-org-id"]
          : (process.env.ATUM_VERCEL_ORG_ID || DEFAULT_VERCEL_ORG_ID),
        expectedDomain,
      });

      // P1-3: Require authenticated postcommit catalog probe configuration & origin binding BEFORE committing SQL!
      validatePostcommitCatalogConfig({
        catalogUrl,
        catalogAuthToken,
        catalogAuthEnv,
        expectedDomain,
        requireProbe: true,
      });

      // The signed rollback pass: the body runs with the approval, binds or requires it,
      // and rolls back. Only a pass that held is followed by the commit.
      const signedPass = runBoundSql({
        dbUrl,
        plan,
        expectTransition: classification.transition,
        mode: "rollback",
        bodySqlPath,
        planSha256,
        registry: await withApplyRecheck(registry),
      });
      if (signedPass.finalTag !== "ROLLBACK" || signedPass.result.registry?.signed !== true) {
        throw new Error("signed_rehearsal_failed: the signed rollback pass did not run the approval step");
      }
      assertBoundDeclarations(registry, signedPass);
    } else if (catalogUrl) {
      // P1-3: Even on verification-only transitions, bind any provided --catalog-url to expectedDomain!
      validatePostcommitCatalogConfig({
        catalogUrl,
        catalogAuthToken,
        catalogAuthEnv,
        expectedDomain,
        requireProbe: false,
      });
    }

    const execResult = runBoundSql({
      dbUrl,
      plan,
      expectTransition: classification.transition,
      mode: "commit",
      bodySqlPath,
      planSha256,
      registry: await withApplyRecheck(registry),
    });
    if (registry) {
      markOperationCommitted({
        journalPath: registryContext.journalPath,
        planSha256,
        operationId: prepared.operationId,
        receiptId: execResult.result.registry?.receipt_id ?? null,
      });
    }

    const dbTransitionId = buildDbTransitionId({
      planSha256,
      appId: plan.app.id,
      activeVersionId: execResult.result.active_version_id,
      activationEventId: execResult.result.trust_event_id ?? execResult.result.activation_event_id ?? null,
      activationSeq: execResult.result.trust_event_seq ?? execResult.result.activation_seq ?? null,
    });

    // Postcommit live Shell authenticated catalog verification (P1-3 Check 4 / P1b F-4 omission check)
    const postcommitCatalog = isFirst && effectiveOp === "rollback"
      ? await verifyPostcommitCatalogOmitted({
          slug: plan.app.slug,
          appId: plan.app.id,
          expectedDomain,
          catalogUrl,
          catalogAuthToken,
          catalogAuthEnv,
        })
      : await verifyPostcommitCatalog({
          slug: plan.app.slug,
          appId: plan.app.id,
          expectedVersionId: targetVersionId,
          expectedDigest: targetDigest,
          expectedDomain,
          catalogUrl,
          catalogAuthToken,
          catalogAuthEnv,
        });

    // Idempotent, pending-aware & target-bound `--look` (P1-4)
    let lookStatus = null;
    if ((effectiveOp === "promote" || effectiveOp === "activate") && flags.look) {
      lookStatus = applyLookPackIdempotent({
        slug: plan.app.slug,
        appId: plan.app.id,
        packPath: resolve(flags.look),
        dbUrl,
        targetDigest: plan.successor.manifest_digest,
        lookProjectRef: typeof flags["supabase-project-ref"] === "string"
          ? flags["supabase-project-ref"]
          : DEFAULT_SUPABASE_PROD_PROJECT_REF,
        supabaseUrl: typeof flags["look-supabase-url"] === "string" ? flags["look-supabase-url"] : null,
        repoRoot: REPO_ROOT,
      });
    }

    const liveVerified = postcommitCatalog.verified === true;
    const lookOk = lookStatus?.status !== "not_applied";
    const overallOk = liveVerified && lookOk;

    const { entry: receiptEntry } = recordReceiptAtomically({
      receiptPath,
      planSha256,
      op: effectiveOp,
      transition: execResult.result.transition,
      written: execResult.result.written,
      outgoingVersionId: isFirst ? null : plan.outgoing.version_id,
      successorVersionId: plan.successor.version_id,
      dbTransitionId,
      alreadyLocked: true,
      buildEntry: (cycleInfo) => ({
        recorded_at: new Date().toISOString(),
        op: effectiveOp,
        transition: execResult.result.transition,
        written: execResult.result.written,
        recovered: cycleInfo.recovered,
        ...(cycleInfo.coalesced ? { coalesced: true } : {}),
        cycle_index: cycleInfo.cycle_index,
        from_version_id: cycleInfo.from_version_id,
        target_version_id: cycleInfo.target_version_id,
        transition_token: cycleInfo.transition_token,
        ...(cycleInfo.acknowledged_transition_token
          ? { acknowledged_transition_token: cycleInfo.acknowledged_transition_token }
          : {}),
        ...(cycleInfo.db_transition_id ? { db_transition_id: cycleInfo.db_transition_id } : {}),
        sql_body_sha256: bodySha256,
        final_command_tag: execResult.finalTag,
        shell_proof: shellProof,
        postcommit_catalog: postcommitCatalog,
        live_verified: liveVerified,
        result: execResult.result,
        ...(lookStatus ? { look: lookStatus } : {}),
      }),
    });

    return { overallOk, liveVerified, receiptEntry, prepared };
  });

  console.log(
    JSON.stringify(
      {
        ok: outcome.overallOk,
        live_verified: outcome.liveVerified,
        receipt_path: outcome.prepared.recorded ? null : receiptPath,
        operation_id: outcome.prepared.operationId,
        ...(outcome.prepared.recorded ? { registry_receipt: outcome.prepared.recorded } : {}),
        entry: outcome.receiptEntry,
      },
      null,
      2,
    ),
  );
  if (!outcome.overallOk) {
    process.exitCode = 1;
  }
}

function loadCleanupPlanAndReadback(slug, registrationsPath, flags, dryRun) {
  let plan = null;
  if (flags.plan) {
    plan = JSON.parse(readFileSync(resolve(flags.plan), "utf8"));
  }
  let readback = null;
  if (flags["readback-json"]) {
    readback = JSON.parse(readFileSync(resolve(flags["readback-json"]), "utf8"));
  } else {
    const dbUrl = flags["db-url"] ?? (!dryRun ? process.env.DATABASE_URL : null) ?? null;
    if (dbUrl) {
      const entries = JSON.parse(readFileSync(registrationsPath, "utf8")).map((e) => AppRegistrationSchema.parse(e));
      const activeEntry = entries.find((e) => e.specialist.id === slug);
      if (!activeEntry) {
        throw new Error(`unknown_app: slug "${slug}" not found in ${registrationsPath}`);
      }
      const readbackSqlPath = flags["sql-readback"] ? resolve(flags["sql-readback"]) : DEFAULT_SQL_READBACK_PATH;
      readback = runReadback({
        dbUrl,
        appId: activeEntry.appId,
        slug,
        readbackSqlPath,
      });
    }
  }
  return { plan, readback };
}

function cmdUnstage(positionals, flags) {
  assertNoAmbientOverrideForStaged("unstage");
  const slug = positionals[0];
  if (!slug) {
    throw new Error(
      "usage: app-promote unstage <slug> --plan <plan.json> (--readback-json <file> | --db-url <url>) [--mark-superseded | --finalize] [--dry-run]",
    );
  }
  if (flags["mark-superseded"] === true && flags.finalize === true) {
    throw new Error("unstage_conflict: cannot pass both --mark-superseded and --finalize");
  }
  if (flags.finalize === true) {
    cmdFinalize(positionals, flags);
    return;
  }
  const registrationsPath = flags["registrations-file"] ? resolve(flags["registrations-file"]) : DEFAULT_REGISTRATIONS_PATH;
  const stagedRegistrationsPath = flags["staged-registrations-file"]
    ? resolve(flags["staged-registrations-file"])
    : DEFAULT_STAGED_REGISTRATIONS_PATH;
  const approvalsPath = flags["approvals-file"] ? resolve(flags["approvals-file"]) : DEFAULT_APPROVALS_PATH;
  const dryRun = flags["dry-run"] === true;
  const { plan, readback } = loadCleanupPlanAndReadback(slug, registrationsPath, flags, dryRun);

  const result = unstageRegistration({
    slug,
    plan,
    readback,
    registrationsPath,
    stagedRegistrationsPath,
    approvalsPath,
    markSuperseded: flags["mark-superseded"] === true,
    dryRun,
  });
  console.log(JSON.stringify({ ok: true, action: "unstage", dry_run: dryRun, ...result }, null, 2));
}

function cmdFinalize(positionals, flags) {
  assertNoAmbientOverrideForStaged("finalize");
  const slug = positionals[0];
  if (!slug) {
    throw new Error(
      "usage: app-promote finalize <slug> --plan <plan.json> (--readback-json <file> | --db-url <url>) (--rollback-window-closed <note> | --confirm-finalize <slug>@<digest12>) [--dry-run]",
    );
  }
  const registrationsPath = flags["registrations-file"] ? resolve(flags["registrations-file"]) : DEFAULT_REGISTRATIONS_PATH;
  const stagedRegistrationsPath = flags["staged-registrations-file"]
    ? resolve(flags["staged-registrations-file"])
    : DEFAULT_STAGED_REGISTRATIONS_PATH;
  const approvalsPath = flags["approvals-file"] ? resolve(flags["approvals-file"]) : DEFAULT_APPROVALS_PATH;
  const dryRun = flags["dry-run"] === true;
  const { plan, readback } = loadCleanupPlanAndReadback(slug, registrationsPath, flags, dryRun);

  const result = finalizeStagedRegistration({
    slug,
    plan,
    readback,
    rollbackWindowClosed: typeof flags["rollback-window-closed"] === "string" ? flags["rollback-window-closed"] : null,
    confirmFinalize: typeof flags["confirm-finalize"] === "string" ? flags["confirm-finalize"] : null,
    registrationsPath,
    stagedRegistrationsPath,
    approvalsPath,
    dryRun,
  });
  console.log(JSON.stringify({ ok: true, action: "finalize", dry_run: dryRun, ...result }, null, 2));
}

function cmdStatus(positionals, flags) {
  const requestedSlug = positionals[0] ?? null;
  const registrationsPath = flags["registrations-file"] ? resolve(flags["registrations-file"]) : DEFAULT_REGISTRATIONS_PATH;
  const stagedRegistrationsPath = flags["staged-registrations-file"]
    ? resolve(flags["staged-registrations-file"])
    : DEFAULT_STAGED_REGISTRATIONS_PATH;
  const approvalsPath = flags["approvals-file"] ? resolve(flags["approvals-file"]) : DEFAULT_APPROVALS_PATH;
  const readbackSqlPath = flags["sql-readback"] ? resolve(flags["sql-readback"]) : DEFAULT_SQL_READBACK_PATH;
  const dbUrl = flags["db-url"] ?? process.env.DATABASE_URL ?? null;
  const readbackJsonPath = flags["readback-json"] ? resolve(flags["readback-json"]) : null;
  const overrideActive = hasAppRegistrationsOverride();

  const rawActive = JSON.parse(readFileSync(registrationsPath, "utf8"));
  const entries = rawActive.map((e) => AppRegistrationSchema.parse(e));
  // Guardrail G5: when ATUM_APP_REGISTRATIONS_JSON is defined, do NOT read app-registrations.staged.json.
  const rawStaged = overrideActive ? [] : readOptionalStagedRegistrations(stagedRegistrationsPath);
  const approvals = AppRegistrationApprovalsSchema.parse(JSON.parse(readFileSync(approvalsPath, "utf8")));
  const validation = validateCompleteBundledRegistrations({
    rawActive: entries,
    rawStaged,
    approvals,
    ignoreStaged: overrideActive,
  });
  const { stagedEntries, stagedIssues, approvalProblems: problems } = validation;
  const stagedBySlug = new Map(stagedEntries.map((e) => [e.specialist.id, e]));

  const selected = requestedSlug ? entries.filter((e) => e.specialist.id === requestedSlug) : entries;
  if (requestedSlug && selected.length === 0) {
    // An app with no bundled entry lives in the registry alone (Wave B, B5).
    const registryApp = dbUrl && !readbackJsonPath ? readRegistryAppBySlug({ dbUrl, slug: requestedSlug }) : null;
    if (!registryApp) {
      throw new Error(`unknown_app: slug "${requestedSlug}" not found in ${registrationsPath}`);
    }
    console.log(JSON.stringify([{
      slug: registryApp.slug,
      app_id: registryApp.id,
      bundled: false,
      app_status: registryApp.status,
      active_version_id: registryApp.active_version_id,
      registry: readRegistryStatus({
        dbUrl,
        appId: registryApp.id,
        trust: typeof flags.trust === "string" ? loadTrustConfig({ path: resolve(flags.trust) }).config : null,
      }),
    }], null, 2));
    return;
  }

  const report = [];
  for (const entry of selected) {
    const slug = entry.specialist.id;
    const bundledDigest = appRegistrationDigest(entry);
    const stagedEntry = stagedBySlug.get(slug) ?? null;
    const stagedDigest = stagedEntry ? appRegistrationDigest(stagedEntry) : null;
    const appApproval = approvals.apps.find((a) => a.slug === slug);
    const activeApproval = appApproval?.versions.find((v) => v.state === "active") ?? null;
    const stagedApproval = overrideActive ? null : (appApproval?.versions.find((v) => v.state === "staged") ?? null);
    const ownProblems = [
      ...problems.filter((p) => p.slug === slug || p.slug === "*"),
      ...stagedIssues.filter((i) => i.slug === slug || i.slug === "*"),
    ];
    const glyphIssues = [
      ...appRegistrationGlyphIssues(entry),
      ...(stagedEntry ? appRegistrationGlyphIssues(stagedEntry).map((i) => `[staged] ${i}`) : []),
    ];

    let db = null;
    if (readbackJsonPath || dbUrl) {
      const rb = readbackJsonPath
        ? JSON.parse(readFileSync(readbackJsonPath, "utf8"))
        : runReadback({ dbUrl, appId: entry.appId, slug, readbackSqlPath });
      if (rb.found && (!readbackJsonPath || rb.observed?.app?.slug === slug)) {
        const dbDigest = rb.observed.outgoing?.version?.manifest_digest ?? null;
        const dbPinMatches =
          dbDigest !== null && bundledDigest === dbDigest
            ? "active"
            : dbDigest !== null && stagedDigest !== null && stagedDigest === dbDigest
              ? "staged"
              : "none";
        const matchingApproval =
          dbPinMatches === "active"
            ? activeApproval
            : dbPinMatches === "staged"
              ? stagedApproval
              : null;
        db = {
          active_version_id: rb.observed.app.active_version_id,
          active_version_label: rb.observed.outgoing?.version?.version ?? null,
          active_manifest_digest: dbDigest,
          app_status: rb.observed.app.status,
          launch_policy: rb.observed.app.launch_policy,
          bot_state: rb.observed.bot?.state ?? null,
          bot_catalog_eligible: rb.observed.bot?.catalog_eligible ?? false,
          bot_transport_mode: rb.observed.bot?.catalog_transport_mode ?? rb.observed.bot?.transport_mode ?? "none",
          panel_status: rb.panel_status,
          census: rb.census,
          selected_entry: dbPinMatches,
          db_pin_matches: dbPinMatches,
          three_way_in_sync:
            dbDigest !== null
            && dbPinMatches !== "none"
            && matchingApproval !== null
            && matchingApproval.digest === dbDigest
            && matchingApproval.appVersionId === rb.observed.app.active_version_id,
          // The registry's own view: stored documents, approvals and records (Wave B, B5).
          ...(readbackJsonPath ? {} : { registry: readRegistryStatus({ dbUrl, appId: entry.appId }) }),
        };
      } else if (!readbackJsonPath) {
        db = { found: false };
      }
    }

    report.push({
      slug,
      app_id: entry.appId,
      bundled_digest: bundledDigest,
      approved_version_id: activeApproval?.appVersionId ?? null,
      approved_digest: activeApproval?.digest ?? null,
      ...(overrideActive ? { override_active: true, staged_ignored: true } : {}),
      ...(stagedEntry || stagedApproval
        ? {
            staged_digest: stagedDigest,
            staged_version_id: stagedApproval?.appVersionId ?? null,
            staged_approved_digest: stagedApproval?.digest ?? null,
          }
        : {}),
      approval_ok: ownProblems.length === 0 && glyphIssues.length === 0,
      approval_problems: ownProblems.map((p) => p.message),
      glyph_issues: glyphIssues,
      ...(db ? { db } : {}),
    });
  }

  // Preserve global/orphan slug issues instead of silently dropping them from the status output (P2 G10).
  const knownSlugs = new Set(entries.map((e) => e.specialist.id));
  const orphanSlugs = new Set([
    ...problems.map((p) => p.slug),
    ...stagedIssues.map((i) => i.slug),
  ].filter((s) => s !== "*" && !knownSlugs.has(s)));
  if (!requestedSlug) {
    for (const orphanSlug of orphanSlugs) {
      const orphanProblems = [
        ...problems.filter((p) => p.slug === orphanSlug),
        ...stagedIssues.filter((i) => i.slug === orphanSlug),
      ];
      report.push({
        slug: orphanSlug,
        orphan: true,
        approval_ok: false,
        approval_problems: orphanProblems.map((p) => p.message),
        glyph_issues: [],
      });
    }
  }

  console.log(JSON.stringify(report, null, 2));
}

async function cmdLifecycleCredential(positionals, flags) {
  await runLifecycleCredentialCli({
    positionals,
    flags,
    runPsqlImpl: runPsql,
    sanitizeSecretText,
  });
}

async function main() {
  const [subcommand, ...rest] = process.argv.slice(2);
  if (!subcommand || subcommand === "--help" || subcommand === "-h") {
    console.log(
      [
        "Usage: pnpm app:promote <plan|rehearse|apply|activate|promote|rollback|unstage|finalize|status|lifecycle-credential|claim-credential|open|pause|resume|revoke|reserve|document|stage|attest-bundle|attest-evidence|evidence|sign|publish-assets|resign|withdraw|keys|legacy-tuples|mode-check> ...",
        "",
        "Subcommands:",
        "  plan     <slug> [--first --first-config <file> | --stage] [--surface <file> | --submission <dir>] [--tag <word>] [--launch v1|v2|absent] ...",
        "  rehearse <plan.json> [--op promote|activate|rollback] [--approval <sidecar> --trust <file>] [--db-url <url>] [--local-db-url <url>|--local-template-db-url <url>]",
        "  apply    <plan.json> --confirm <slug>@<digest12> --shell-commit <sha> --shell-deployment <dpl_id> --deployment-record <file> --catalog-url <url> [--look <pack.json>]",
        "  activate <plan.json> --confirm <slug>@<digest12> --shell-commit <sha> --shell-deployment <dpl_id> --deployment-record <file> --catalog-url <url> [--look <pack.json>]",
        "  promote  <plan.json> --confirm <slug>@<digest12> --shell-commit <sha> --shell-deployment <dpl_id> --deployment-record <file> --catalog-url <url> [--look <pack.json>]",
        "  rollback <plan.json> --confirm <slug>@<digest12> --shell-commit <sha> --shell-deployment <dpl_id> --deployment-record <file> --catalog-url <url> [--prepare-git-revert]",
        "  unstage  <slug> --plan <plan.json> (--readback-json <file> | --db-url <url>) [--mark-superseded | --finalize] [--dry-run]",
        "  finalize <slug> --plan <plan.json> (--readback-json <file> | --db-url <url>) (--rollback-window-closed <note> | --confirm-finalize <slug>@<digest12>) [--dry-run]",
        "  status   [slug] [--db-url <url>]",
        "  lifecycle-credential create <slug> [--db-url <url>] [--env <env>] [--region <region>] [--kms-key-id <id>] [--expires-at <iso>] [--operator-label <label>] [--json]",
        "  lifecycle-credential revoke <credential-id> [--db-url <url>] [--env <env>] [--region <region>] [--operator-label <label>] [--json]",
        "",
        "Registry (migration 0651). apply, activate and rollback also take --approval <sidecar> --trust <file> [--new-operation] [--operation <uuid>] [--operator-label <label>]:",
        "  reserve        <slug> --app-id <uuid> --display-name <name>",
        "  document       put <slug> --registration-file <file> | get <digest>",
        "  stage          <slug> --registration-file <file> --draft-id <uuid> --version <label> --runtime-base-url <url> --config-sha <hex> [--icon <file>] [--staging-dir <dir>]",
        "  stage          --submission <uuid> --operator-fields <file> [--draft-id <uuid>] [--version <draft-label>]",
        "  attest-bundle  --submission <uuid> [--out <new-directory>]",
        "  attest-evidence ingest --submission <uuid> --run-id <github-run-id>",
        "  sign           <plan.json> --origin submission --submission <uuid> --operator-fields <file> [--confirm-review-digest <12-hex>] plus the signing flags below",
        "  evidence       put <slug> --app-id <uuid> --record-file <file>",
        "  sign           <plan.json> --key-file <pem> --key-id <id> --signer <label> --environment <env> --project <name> | --version <uuid> --origin legacy_backfill|operator --db-url <url>",
        "  publish-assets <slug> --app-id <uuid> [--icon-file <operator png>] --approval <sidecar> [--trust <file>]",
        "  resign         [<plan.json>] --approval <sidecar> --trust <file> [--legacy-tuples <file>]",
        "  open <slug> --plan <first-plan.json> | pause <slug> | resume <slug>",
        "  claim-credential create <slug> | claim-credential revoke <slug> --credential-id <uuid>",
        "  withdraw <approval_id> --reason <text> [--pause | --repin <successor-plan.json> --trust <file>]",
        "  revoke <slug> --confirm <slug> --accept-undelivered-lifecycle <n> [--operation <uuid>]",
        "  keys           generate --key-id <id> --out <private key file> | audit [--retiring <key_id>]",
        "  legacy-tuples  --project <name> (--not-after <utc second> [--out <file>] | --check <file>)",
        "  mode-check     [--target off|shadow|enforce] [--readiness-url <url>] [--key-id <id>] [--trust <file>]",
      ].join("\n"),
    );
    return;
  }

  const { positionals, flags } = parseCliArgs(rest);
  switch (subcommand) {
    case "plan":
      cmdPlan(positionals, flags);
      break;
    case "rehearse":
      await cmdRehearse(positionals, flags);
      break;
    case "apply":
    case "promote":
      await cmdApplyOrRollback("promote", positionals, flags);
      break;
    case "activate":
      await cmdApplyOrRollback("activate", positionals, flags);
      break;
    case "rollback":
      await cmdApplyOrRollback("rollback", positionals, flags);
      break;
    case "unstage":
      cmdUnstage(positionals, flags);
      break;
    case "finalize":
      cmdFinalize(positionals, flags);
      break;
    case "status":
      cmdStatus(positionals, flags);
      break;
    case "lifecycle-credential":
      await cmdLifecycleCredential(positionals, flags);
      break;
    default:
      if (REGISTRY_SUBCOMMANDS.includes(subcommand)) {
        await runRegistryCli(subcommand, positionals, flags, {
          registrationsPath: flags["registrations-file"] ? resolve(flags["registrations-file"]) : DEFAULT_REGISTRATIONS_PATH,
          shellDomain: DEFAULT_SHELL_DOMAIN,
          siblingPath: defaultSiblingPath,
        });
        break;
      }
      throw new Error(`unknown_subcommand: "${subcommand}" (expected plan|rehearse|apply|activate|promote|rollback|unstage|finalize|status|lifecycle-credential|${REGISTRY_SUBCOMMANDS.join("|")})`);
  }
}

const invokedPath = process.argv[1] ? resolve(process.argv[1]) : "";
const selfPath = fileURLToPath(import.meta.url);
if (invokedPath === selfPath) {
  main().catch((error) => {
    const raw = error instanceof Error ? error.message : String(error);
    console.error(`app-promote error: ${sanitizeSecretText(raw)}`);
    process.exit(1);
  });
}
