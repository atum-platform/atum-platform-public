/**
 * `app-promote` against the app registry (Plug-and-Play Wave B, B5; migration 0651).
 *
 * This module holds everything the promotion tool does with the registry: the public
 * projection document, the approval statement and its offline Ed25519 signature, the
 * sidecar that carries them beside an unsigned plan, the operation journal, the
 * per-transition approval material the SQL bodies bind, and the operator subcommands
 * (`reserve`, `document put`, `stage`, `evidence put`, `sign`, `publish-assets`, `resign`,
 * `withdraw`, `keys generate|audit`, `legacy-tuples`, `mode-check`).
 *
 * It writes no table directly. Every write goes through a registry function; reads that
 * need the private tables run as the promotion executor in a read-only transaction.
 */
import {
  createHash,
  createPrivateKey,
  createPublicKey,
  generateKeyPairSync,
  randomBytes,
  randomUUID,
  sign as signBytes,
  verify as verifyBytes,
} from "node:crypto";
import {
  closeSync,
  constants as fsConstants,
  existsSync,
  fchmodSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
  writeSync,
} from "node:fs";
import { isIP } from "node:net";
import { providerFetch } from "../apps/shell/src/lib/provider-http.ts";
import { homedir } from "node:os";
import { basename, dirname, join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

import { confirmReview, publishSubmissionLook, quarantine, renditionKey, reviewSubmission, submissionCommand, submissionRow } from "./app-promote-submission.mjs";
import { canonicalJson } from "@atum/protocol";

import { AppRegistrationSchema, appRegistrationDigest } from "../apps/shell/src/lib/app-registration.ts";
import { appRegistryAdmissionIssues } from "../apps/shell/src/lib/app-registry-admission.ts";
import {
  APP_REGISTRATION_APPROVAL_MAX_BYTES,
  APP_REGISTRATION_APPROVAL_PROFILE,
  APP_REGISTRY_LEGACY_PROFILE,
  AppRegistrationApprovalStatementSchema,
  AppRegistryLegacyAllowlistSchema,
  AppRegistryTupleSchema,
  AppVersionDeclarationsSchema,
  appRegistryTupleDifference,
  appVersionDeclarationsDigest,
  approvalSigningInput,
  approvalStatementTuple,
  parseApprovalStatement,
  parseAppRegistryTrustConfig,
  verifyAppRegistrationApproval,
  verifyAppRegistrationSidecar,
} from "../apps/shell/src/lib/app-registry-statement.ts";
import { APP_ICON_LIMITS, canonicalAppIcon } from "../apps/shell/src/lib/look-packs/pipeline.ts";
// Circular on purpose: `app-promote.mjs` imports this module, and only its hoisted
// function declarations are used here, and only at call time.
import { DOCS_PATH_RE, assertPlanDigestEquality, normalizeDbEndpoint, runBoundSql, runPsql } from "./app-promote.mjs";

const REPO_ROOT = resolve(fileURLToPath(new URL("..", import.meta.url)));
const SHELL_PUBLIC_DIR = resolve(REPO_ROOT, "apps/shell/public");
export const DEFAULT_LEGACY_TUPLES_PATH = resolve(REPO_ROOT, "apps/shell/src/lib/app-registry-legacy-tuples.json");

export const APPROVAL_SIDECAR_PROFILE = "atum.app-promotion-approval/1";
export const OPERATIONS_JOURNAL_PROFILE = "atum.app-promotion-operations/1";
export const REGISTRY_EVIDENCE_RE = /^registry-evidence:([0-9a-f]{64})$/u;
export const REGISTRY_SUBCOMMANDS = Object.freeze([
  "reserve",
  "document",
  "stage", "attest-bundle", "attest-evidence",
  "evidence",
  "sign",
  "publish-assets",
  "resign",
  "open", "claim-credential", "pause", "resume", "revoke",
  "withdraw",
  "keys",
  "legacy-tuples",
  "mode-check",
]);

const UUID_TEXT_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const SHA256_TEXT_RE = /^[0-9a-f]{64}$/u;
const KEY_ID_RE = /^[A-Za-z0-9._-]{1,64}$/u;
const LOOK_ASSET_PATH_RE = /^\/api\/matrix\/v1\/look-assets\/([a-f0-9]{64})$/u;
const LOOK_ASSET_BUCKET = "look-assets";
const RESULT_MARKER = "__ATUM_REGISTRY__=";

const INSERT_TRANSITIONS = new Set(["promote_insert", "first_activate"]);
const REACTIVATE_TRANSITIONS = new Set(["promote_repin", "first_reactivate"]);
const WRITE_TRANSITIONS = new Set([
  "promote_insert",
  "promote_repin",
  "rollback_repin",
  "first_activate",
  "first_reactivate",
  "first_rollback",
]);

function sha256Text(text) {
  return createHash("sha256").update(text, "utf8").digest("hex");
}

function isObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

// ---------------------------------------------------------------------------
// SQL: literals and one-expression calls
// ---------------------------------------------------------------------------

/** Free text as a literal that cannot be broken out of: the bytes travel as hex. */
export function textLiteral(value) {
  if (value === null || value === undefined) return "null::text";
  return `convert_from(decode('${Buffer.from(String(value), "utf8").toString("hex")}','hex'),'UTF8')`;
}

export function uuidLiteral(value, name = "uuid") {
  if (value === null || value === undefined) return "null::uuid";
  if (typeof value !== "string" || !UUID_TEXT_RE.test(value)) {
    throw new Error(`registry_invalid_argument: ${name} must be a lower-case uuid`);
  }
  return `'${value}'::uuid`;
}

export function jsonLiteral(value) {
  return `(${textLiteral(JSON.stringify(value))})::jsonb`;
}

function integerLiteral(value, name) {
  if (value === null || value === undefined) return "null::integer";
  if (!Number.isSafeInteger(value)) throw new Error(`registry_invalid_argument: ${name} must be an integer`);
  return `${value}::integer`;
}

/**
 * Evaluates one SQL expression in its own transaction and returns its JSON value.
 * `authority` runs it as `atum_app_registry_authority`, the role the operator functions
 * are granted to. Executor-only functions and private reads leave it false.
 */
export function registryQuery({ dbUrl, expression, authority = false, readOnly = false, execFileSyncImpl = undefined }) {
  const script = [
    readOnly ? "BEGIN READ ONLY;" : "BEGIN;",
    authority ? "SET LOCAL ROLE atum_app_registry_authority;" : null,
    `SELECT '${RESULT_MARKER}' || coalesce((${expression})::text, 'null') AS registry_result;`,
    "COMMIT;",
    "",
  ].filter((line) => line !== null).join("\n");
  const stdout = runPsql({
    dbUrl,
    args: ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-P", "pager=off"],
    input: script,
    ...(execFileSyncImpl ? { execFileSyncImpl } : {}),
  });
  const line = stdout.split("\n").find((candidate) => candidate.startsWith(RESULT_MARKER));
  if (line === undefined) {
    throw new Error("registry_result_missing: the registry call returned no result line");
  }
  return JSON.parse(line.slice(RESULT_MARKER.length));
}

// ---------------------------------------------------------------------------
// Documents, tuples, statements, signatures
// ---------------------------------------------------------------------------

/**
 * The stored document: canonical JSON of the parsed registration without the private
 * `agentSources`. Its SHA-256 is `appRegistrationDigest(entry)`, the pinned `manifest_digest`.
 */
export function canonicalRegistrationDocument(rawEntry) {
  const { agentSources: _agentSources, ...projection } = AppRegistrationSchema.parse(rawEntry);
  const document = canonicalJson(projection);
  const digest = sha256Text(document);
  if (digest !== appRegistrationDigest(AppRegistrationSchema.parse(rawEntry))) {
    throw new Error("registry_document_digest_mismatch: the public projection does not hash to appRegistrationDigest");
  }
  return { document, digest };
}

export function declarationsDigest(declarations) {
  const parsed = AppVersionDeclarationsSchema.safeParse(declarations);
  if (!parsed.success) {
    throw new Error(
      `registry_declarations_invalid: ${parsed.error.issues.map((issue) => `${issue.path.join(".")}: ${issue.message}`).join("; ")}`,
    );
  }
  return appVersionDeclarationsDigest(parsed.data);
}

// Match 0651's immutable projection, including Postgres' six-digit UTC timestamps.
// The signature and the rehearsal are both checked against the unsigned plan.
function plannedTuple(plan, reportedDigest = null) {
  const { return_uris, lifecycle, launch, network_origins, action_capabilities, panel } = plan.expected;
  const { state, ...binding } = launch;
  const digest = declarationsDigest({
    app_version_id: plan.successor.version_id,
    return_uris, lifecycle, network_origins, panel,
    launch: state === "absent" ? null : binding,
    action_capabilities: action_capabilities.map(({ policy_expires_at, ...capability }) => {
      const fraction = /\.(\d+)(?:Z|[+-]\d\d:?\d\d)$/iu.exec(policy_expires_at)?.[1] ?? "";
      const utc = new Date(policy_expires_at).toISOString();
      return { ...capability, policy_expires_at: utc.slice(0, -1) + fraction.padEnd(6, "0").slice(3, 6) + "Z" };
    }),
  });
  if (reportedDigest !== null && digest !== reportedDigest) {
    throw new Error("approval_refused:registry_statement_mismatch:tuple_mismatch:declarations_digest");
  }
  return planSuccessorTuple(plan, digest);
}

export function readUnsignedPlan(path) {
  const bytes = readFileSync(path);
  const plan = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes));
  return { plan, planSha256: sha256Text(bytes) };
}

/** The ten served fields of the plan's successor, with the declarations digest supplied by the caller. */
export function planSuccessorTuple(plan, declarationsDigestHex) {
  const version = plan.expected.version;
  return AppRegistryTupleSchema.parse({
    slug: plan.app.slug,
    app_id: plan.app.id,
    app_version_id: plan.successor.version_id,
    manifest_digest: plan.successor.manifest_digest,
    runtime_kind: version.runtime_kind,
    runtime_base_url: version.runtime_base_url,
    protocol_version: version.protocol_version,
    config_digest: version.config_digest,
    declarations_digest: declarationsDigestHex,
    evidence_digest: version.conformance_evidence_digest,
  });
}

/** The same ten fields from `atum.app_registry_version_read` (or the executor's tuple read). */
export function tupleFromVersionRead(read) {
  const version = read.version;
  return AppRegistryTupleSchema.parse({
    slug: read.app.slug,
    app_id: read.app.id,
    app_version_id: version.id,
    manifest_digest: version.manifest_digest,
    runtime_kind: version.runtime_kind,
    runtime_base_url: version.runtime_base_url,
    protocol_version: version.protocol_version,
    config_digest: version.config_digest,
    declarations_digest: declarationsDigest(read.declarations),
    evidence_digest: version.conformance_evidence_digest,
  });
}

export function buildApprovalStatement({
  environment,
  project,
  keyId,
  signer,
  origin,
  tuple,
  generation,
  supersedes = null,
  reviewDigest = null,
  approvalId = randomUUID(),
  issuedAt = new Date(),
}) {
  const candidate = {
    profile: APP_REGISTRATION_APPROVAL_PROFILE,
    environment,
    project,
    approval_id: approvalId,
    generation,
    supersedes,
    key_id: keyId,
    signer,
    origin,
    ...tuple,
    review_digest: reviewDigest,
    issued_at: issuedAt.toISOString().replace(/\.\d{3}Z$/u, "Z"),
  };
  const parsed = AppRegistrationApprovalStatementSchema.safeParse(candidate);
  if (!parsed.success) {
    throw new Error(
      `approval_statement_invalid: ${parsed.error.issues.map((issue) => `${issue.path.join(".") || "statement"}: ${issue.message}`).join("; ")}`,
    );
  }
  const text = canonicalJson(parsed.data);
  if (Buffer.byteLength(text, "utf8") > APP_REGISTRATION_APPROVAL_MAX_BYTES) {
    throw new Error("approval_statement_invalid: statement exceeds 4096 bytes");
  }
  const check = parseApprovalStatement(text);
  if (!check.ok) throw new Error(`approval_statement_invalid: ${check.detail}`);
  return text;
}

export function signApprovalStatement(statementText, privateKey) {
  return signBytes(null, approvalSigningInput(statementText), privateKey).toString("base64url");
}

/** An Ed25519 public key as the trust configuration spells it: the raw 32 bytes, base64url. */
export function publicKeyText(key) {
  return (key.type === "public" ? key : createPublicKey(key)).export({ format: "jwk" }).x;
}

/** Reads an operator-held private key. A key other users can read is refused. */
export function loadSigningKey(path) {
  const absolute = resolve(path);
  const stat = statSync(absolute);
  if (!stat.isFile()) throw new Error("signing_key_invalid: --key-file is not a regular file");
  if ((stat.mode & 0o077) !== 0) {
    throw new Error("signing_key_permissions: the private key file must be mode 0600 (no group or other access)");
  }
  let key;
  try {
    key = createPrivateKey(readFileSync(absolute));
  } catch {
    throw new Error("signing_key_invalid: --key-file is not a PEM private key");
  }
  if (key.asymmetricKeyType !== "ed25519") throw new Error("signing_key_invalid: the key is not Ed25519");
  return key;
}

export function loadTrustConfig({ path = null, env = process.env } = {}) {
  const text = path ? readFileSync(resolve(path), "utf8") : env.ATUM_APP_REGISTRY_TRUST;
  const parsed = parseAppRegistryTrustConfig(typeof text === "string" ? text.trim() === "" ? undefined : text : undefined);
  if (!parsed.ok) {
    throw new Error(
      "registry_trust_config_invalid: pass --trust <file> (or set ATUM_APP_REGISTRY_TRUST) with a valid atum.app-registry-trust/1 configuration",
    );
  }
  return { config: parsed.config, generation: parsed.generation };
}

// ---------------------------------------------------------------------------
// The approval sidecar: beside the plan, never inside it
// ---------------------------------------------------------------------------

export function defaultApprovalPath(planPath) {
  return planPath.endsWith(".plan.json")
    ? `${planPath.slice(0, -".plan.json".length)}.approval.json`
    : `${planPath}.approval.json`;
}

export function buildSidecar({ planSha256 = null, statement, signature, reviewRecord = null }) {
  const parsed = parseApprovalStatement(statement);
  if (!parsed.ok) throw new Error(`approval_statement_invalid: ${parsed.detail}`);
  return {
    profile: APPROVAL_SIDECAR_PROFILE,
    plan_sha256: planSha256,
    key_id: parsed.statement.key_id,
    statement_sha256: parsed.sha256,
    statement,
    signature,
    review_record: reviewRecord,
  };
}

// The statement signs the frozen review digest. This second, domain-separated
// signature binds the exact plan bytes, private look and time-varying proof.
function submissionInput(sidecar) {
  return Buffer.from("atum.app-submission-sidecar/1\n" + canonicalJson({
    statement_sha256: sidecar.statement_sha256, plan_sha256: sidecar.plan_sha256,
    sign: sidecar.review_record.sign, look: sidecar.review_record.look,
  }));
}

function verifySubmissionSidecar(sidecar, trust) {
  const statement = JSON.parse(sidecar.statement);
  const key = trust.keys.find(k => k.key_id === statement.key_id);
  const review = sidecar.review_record;
  if (!key || !review || typeof review.text !== "string" || sha256Text(review.text) !== statement.review_digest ||
      !verifyBytes(null, submissionInput(sidecar), createPublicKey({
        format: "jwk", key: { kty: "OKP", crv: "Ed25519", x: key.public_key },
      }), Buffer.from(review.binding, "base64url"))) throw new Error("refused:submission_sidecar_mismatch");
}

export function readSidecar(path) {
  let sidecar;
  try {
    sidecar = JSON.parse(readFileSync(resolve(path), "utf8"));
  } catch {
    throw new Error(`approval_sidecar_invalid: ${path} is not readable JSON`);
  }
  const keys = ["key_id", "plan_sha256", "profile", "review_record", "signature", "statement", "statement_sha256"];
  if (!isObject(sidecar) || sidecar.profile !== APPROVAL_SIDECAR_PROFILE
    || canonicalJson(Object.keys(sidecar).sort()) !== canonicalJson(keys)
    || typeof sidecar.statement !== "string" || typeof sidecar.signature !== "string"
    || !(sidecar.plan_sha256 === null || SHA256_TEXT_RE.test(String(sidecar.plan_sha256)))
    || !(sidecar.review_record === null || isObject(sidecar.review_record))) {
    throw new Error(`approval_sidecar_invalid: ${path} is not an ${APPROVAL_SIDECAR_PROFILE} sidecar`);
  }
  if (sidecar.statement_sha256 !== sha256Text(sidecar.statement)) {
    throw new Error("approval_sidecar_invalid: statement_sha256 is not the digest of the statement");
  }
  const parsed = parseApprovalStatement(sidecar.statement);
  if (!parsed.ok || parsed.statement.key_id !== sidecar.key_id) {
    throw new Error("approval_sidecar_invalid: key_id must match the signed statement");
  }
  if (parsed.statement.origin === "submission") {
    if (!sidecar.plan_sha256 || typeof sidecar.review_record?.text !== "string"
      || sha256Text(sidecar.review_record.text) !== parsed.statement.review_digest) throw new Error("refused:review_digest_mismatch");
  } else if (sidecar.plan_sha256 !== null
    && (parsed.statement.origin !== "operator" || parsed.statement.review_digest !== sidecar.plan_sha256)) {
    throw new Error("approval_plan_mismatch: the signed review_digest must name this plan");
  }
  return sidecar;
}

/**
 * Verifies a sidecar (or a stored approval, with its `row`) against the trust
 * configuration and the tuple it must authorize. Throws the Shell's own reason.
 */
export function verifyApprovalLocally({ statement, signature, trust, expected, row = undefined }) {
  const verification = row === undefined
    ? verifyAppRegistrationSidecar({ statement, signature, trust, expected })
    : verifyAppRegistrationApproval({ statement, signature, trust, expected, row });
  if (!verification.ok) {
    throw new Error(`approval_refused:${verification.reason}:${verification.detail}`);
  }
  return verification;
}

function approvalRow(approval) {
  return {
    approval_id: approval.approval_id,
    app_id: approval.app_id,
    app_version_id: approval.app_version_id,
    generation: Number(approval.generation),
    supersedes: approval.supersedes ?? null,
    manifest_digest: approval.manifest_digest,
    key_id: approval.key_id,
    signer: approval.signer,
    statement_sha256: approval.statement_sha256,
  };
}

// ---------------------------------------------------------------------------
// Registry reads
// ---------------------------------------------------------------------------

export function readRegistryVersion({ dbUrl, versionId, execFileSyncImpl = undefined }) {
  return registryQuery({
    dbUrl,
    expression: `atum.app_registry_version_read(${uuidLiteral(versionId, "version id")})`,
    authority: true,
    readOnly: true,
    execFileSyncImpl,
  });
}

export function readRegistryDocument({ dbUrl, digest, execFileSyncImpl = undefined }) {
  if (!SHA256_TEXT_RE.test(String(digest))) throw new Error("registry_invalid_argument: digest must be 64 hex");
  return registryQuery({
    dbUrl,
    expression: `atum.app_registry_document_get('${digest}')`,
    authority: true,
    readOnly: true,
    execFileSyncImpl,
  });
}

export function readPromotionRecords({ dbUrl, appId, execFileSyncImpl = undefined }) {
  return registryQuery({
    dbUrl,
    expression: `atum.app_promotion_record_read(${uuidLiteral(appId, "app id")})`,
    authority: true,
    readOnly: true,
    execFileSyncImpl,
  });
}

/** The committed receipt, stop or open of one operation id, or null. */
export function readOperationReceipt({ dbUrl, operationId, execFileSyncImpl = undefined }) {
  return registryQuery({
    dbUrl,
    expression: `atum.app_promotion_record_by_operation(${uuidLiteral(operationId, "operation id")})`,
    authority: true,
    readOnly: true,
    execFileSyncImpl,
  });
}

/** `absent`, `live` or `rolled_back`: the last receipt this plan recorded for the app. */
function lastPlanReceipt(records, planSha256) {
  return records.findLast((record) => record.plan_sha256 === planSha256
    && (record.kind === "receipt" || (record.kind === "stop" && record.body?.to_state === "rolled_back")));
}

export function planReceiptState(records, planSha256) {
  return lastPlanReceipt(records, planSha256)?.body.to_state ?? "absent";
}

/**
 * Executor read: versions with their declarations and current approval. `live` is every
 * pinned version of an active app; `tuples` adds every version a rollback could re-pin
 * (approved and once activated) and every version that carries an approval.
 */
export function readRegistryTuples({ dbUrl, scope = "live", appId = null, execFileSyncImpl = undefined }) {
  if (scope !== "live" && scope !== "tuples") throw new Error("registry_invalid_argument: scope");
  const live = "(a.status = 'active' and a.active_version_id = v.id)";
  const where = scope === "live"
    ? live
    : `(${live} or (v.status = 'approved' and v.first_activated_at is not null)
        or exists (select 1 from atum_private.app_registration_approvals ap
                   where ap.app_id = a.id and ap.app_version_id = v.id))`;
  return registryQuery({
    dbUrl,
    readOnly: true,
    execFileSyncImpl,
    expression: `select coalesce(jsonb_agg(jsonb_build_object(
        'app', jsonb_build_object('id', a.id, 'slug', a.slug, 'status', a.status, 'active_version_id', a.active_version_id),
        'version', to_jsonb(v),
        'live', ${live},
        'declarations', atum_private.app_registry_declarations(a.id, v.id),
        'approval', atum_private.app_registry_current_approval(a.id, v.id),
        'document_stored', exists (select 1 from atum_private.app_registration_documents d
                                   where d.manifest_digest = v.manifest_digest and d.app_id = a.id)
      ) order by a.slug, v.version, v.id), '[]'::jsonb)
      from atum.apps a join atum.app_versions v on v.app_id = a.id
      where ${where}${appId ? ` and a.id = ${uuidLiteral(appId, "app id")}` : ""}`,
  });
}

/** Executor read: the generation the app's next approval must carry. */
export function readNextGeneration({ dbUrl, appId, execFileSyncImpl = undefined }) {
  return registryQuery({
    dbUrl,
    readOnly: true,
    execFileSyncImpl,
    expression: `select coalesce(max(ap.generation), 0) + 1 from atum_private.app_registration_approvals ap
                 where ap.app_id = ${uuidLiteral(appId, "app id")}`,
  });
}

// ---------------------------------------------------------------------------
// Evidence references
// ---------------------------------------------------------------------------

export function planEvidenceReference(plan) {
  return plan.kind === "first"
    ? { record: plan.evidence?.evidence_record ?? null, digest: plan.evidence?.evidence_digest ?? null }
    : {
        record: plan.successor?.provider_build?.evidence_record ?? null,
        digest: plan.successor?.provider_build?.evidence_digest ?? null,
      };
}

/**
 * `registry-evidence:<digest>` names a retained record in the registry. The reference,
 * the plan's `evidence_digest` and the stored record's own digest must be one value, and
 * the record must belong to this app. A `docs/...` reference is left to the repository.
 */
export function assertRegistryEvidenceReference({ dbUrl, plan, execFileSyncImpl = undefined }) {
  const { record, digest } = planEvidenceReference(plan);
  const match = typeof record === "string" ? REGISTRY_EVIDENCE_RE.exec(record) : null;
  if (!match) {
    if (typeof record !== "string" || !DOCS_PATH_RE.test(record)) {
      throw new Error("refused:evidence_reference_mismatch: expected docs/... or registry-evidence:<digest>");
    }
    return { reference: record, kind: "repository", resolved: false };
  }
  if (match[1] !== digest) {
    throw new Error("refused:evidence_reference_mismatch: the registry-evidence reference does not name evidence_digest");
  }
  const stored = registryQuery({
    dbUrl,
    expression: `atum.app_attestation_evidence_get('${match[1]}')`,
    authority: true,
    readOnly: true,
    execFileSyncImpl,
  });
  if (!isObject(stored) || stored.evidence_digest !== digest || typeof stored.record !== "string"
    || sha256Text(stored.record) !== digest) {
    throw new Error(`refused:evidence_reference_unresolved: no retained evidence record hashes to ${digest}`);
  }
  if (stored.app_id !== plan.app.id) {
    throw new Error("refused:evidence_reference_unresolved: the retained evidence record belongs to another app");
  }
  return { reference: record, kind: "registry", resolved: true, evidence_digest: digest, bytes: Buffer.byteLength(stored.record) };
}

// ---------------------------------------------------------------------------
// Promotion records the tool appends itself
// ---------------------------------------------------------------------------

function appendRecord({ dbUrl, label, appId, kind, operationId = null, planSha256, body, execFileSyncImpl = undefined }) {
  return registryQuery({
    dbUrl,
    authority: true,
    execFileSyncImpl,
    expression: `atum.app_promotion_record_append(${textLiteral(label)}, ${uuidLiteral(appId, "app id")}, '${kind}', ${uuidLiteral(operationId, "operation id")}, ${planSha256 ? `'${planSha256}'` : "null"}, ${jsonLiteral(body)})`,
  });
}

/** One `plan` record per plan file: its metadata, never its contents. Idempotent. */
export function ensurePlanRecord({ dbUrl, plan, planSha256, label = null, execFileSyncImpl = undefined }) {
  const existing = readPromotionRecords({ dbUrl, appId: plan.app.id, execFileSyncImpl })
    .find((record) => record.kind === "plan" && record.plan_sha256 === planSha256);
  if (existing) return { id: existing.id, replayed: true };
  const evidence = planEvidenceReference(plan);
  const stored = appendRecord({
    dbUrl,
    label,
    appId: plan.app.id,
    kind: "plan",
    planSha256,
    execFileSyncImpl,
    body: {
      plan_sha256: planSha256,
      plan_profile: plan.profile,
      plan_kind: plan.kind,
      slug: plan.app.slug,
      successor_version_id: plan.successor.version_id,
      successor_manifest_digest: plan.successor.manifest_digest,
      outgoing_version_id: plan.outgoing?.version_id ?? null,
      source_draft_id: plan.source_draft?.id ?? null,
      sql_body_sha256: plan.sql_body_sha256,
      evidence_record: evidence.record,
      evidence_digest: evidence.digest,
    },
  });
  return { id: stored.id, replayed: false };
}

export function appendRehearsalRecord({ dbUrl, plan, planSha256, label = null, transition, signed, statementSha256, execFileSyncImpl = undefined }) {
  const stored = appendRecord({
    dbUrl,
    label,
    appId: plan.app.id,
    kind: "rehearsal",
    planSha256,
    execFileSyncImpl,
    body: { plan_sha256: planSha256, transition, signed, statement_sha256: statementSha256, sql_body_sha256: plan.sql_body_sha256 },
  });
  return { id: stored.id };
}

// ---------------------------------------------------------------------------
// The operation journal
// ---------------------------------------------------------------------------

function writeJsonAtomically(path, value, mode = 0o600) {
  mkdirSync(dirname(path), { recursive: true });
  const temporary = `${path}.${randomUUID()}.tmp`;
  const descriptor = openSync(temporary, fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL, mode);
  try {
    writeSync(descriptor, `${JSON.stringify(value, null, 2)}\n`);
    fsyncSync(descriptor);
  } finally {
    closeSync(descriptor);
  }
  try {
    renameSync(temporary, path);
  } finally {
    rmSync(temporary, { force: true });
  }
}

export function readOperationJournal(journalPath, planSha256) {
  if (!existsSync(journalPath)) {
    return { profile: OPERATIONS_JOURNAL_PROFILE, plan_sha256: planSha256, operations: [] };
  }
  const journal = JSON.parse(readFileSync(journalPath, "utf8"));
  if (!isObject(journal) || journal.profile !== OPERATIONS_JOURNAL_PROFILE || !Array.isArray(journal.operations)) {
    throw new Error(`operation_journal_invalid: ${journalPath} is not an ${OPERATIONS_JOURNAL_PROFILE} journal`);
  }
  if (journal.plan_sha256 !== planSha256) {
    throw new Error("operation_journal_plan_mismatch: the journal beside this plan belongs to different plan bytes");
  }
  return journal;
}

/**
 * Chooses the operation id for one verb and writes it to the journal before any
 * transaction opens. A retry reuses the verb's last id. `--new-operation` mints a fresh
 * one, and only when the plan's last receipt shows the state the verb starts from.
 */
export function claimOperation({
  journalPath,
  planSha256,
  verb,
  newOperation = false,
  explicitOperationId = null,
  receiptState = "absent",
  records = [],
  now = new Date(),
}) {
  if (verb !== "apply" && verb !== "rollback") throw new Error("registry_invalid_argument: verb");
  const journal = readOperationJournal(journalPath, planSha256);
  const last = journal.operations.filter((operation) => operation.verb === verb).at(-1) ?? null;
  if (explicitOperationId !== null) {
    if (!UUID_TEXT_RE.test(explicitOperationId)) throw new Error("registry_invalid_argument: --operation must be a uuid");
    if (!journal.operations.some((operation) => operation.operation_id === explicitOperationId && operation.verb === verb)) {
      journal.operations.push({ operation_id: explicitOperationId, verb, minted_at: now.toISOString(), source: "explicit" });
      writeJsonAtomically(journalPath, journal);
    }
    return { operationId: explicitOperationId, minted: false, journalPath };
  }
  if (newOperation) {
    const required = verb === "apply" ? "rolled_back" : "live";
    if (receiptState !== required) {
      throw new Error(
        `new_operation_refused: --new-operation starts a new act and needs this plan's last receipt to show ${required}; it shows ${receiptState}`,
      );
    }
    // An uncommitted fresh id from an interrupted attempt is still the fresh id.
    if (last && last.fresh_for === receiptState && last.committed !== true
      && !records.some((record) => record.operation_id === last.operation_id && record.kind === "receipt")) {
      return { operationId: last.operation_id, minted: false, journalPath };
    }
  } else if (last) {
    return { operationId: last.operation_id, minted: false, journalPath };
  }
  const operationId = randomUUID();
  journal.operations.push({
    operation_id: operationId,
    verb,
    minted_at: now.toISOString(),
    ...(newOperation ? { fresh_for: receiptState } : {}),
  });
  writeJsonAtomically(journalPath, journal);
  return { operationId, minted: true, journalPath };
}

export function markOperationCommitted({ journalPath, planSha256, operationId, receiptId = null, now = new Date() }) {
  const journal = readOperationJournal(journalPath, planSha256);
  const entry = journal.operations.find((operation) => operation.operation_id === operationId);
  if (!entry || entry.committed === true) return;
  entry.committed = true;
  entry.committed_at = now.toISOString();
  if (receiptId) entry.receipt_id = receiptId;
  writeJsonAtomically(journalPath, journal);
}

// ---------------------------------------------------------------------------
// What a transition binds
// ---------------------------------------------------------------------------

/** The registry inputs of one body run as psql variables. Absent values are empty text. */
export function registryExecutionVariables({ planSha256, registry = null }) {
  if (typeof planSha256 !== "string" || !SHA256_TEXT_RE.test(planSha256)) {
    throw new Error("registry_invalid_argument: planSha256 must be the 64-hex SHA-256 of the unsigned plan file");
  }
  const value = registry ?? {};
  if (value.operationId !== undefined && value.operationId !== null && !UUID_TEXT_RE.test(String(value.operationId))) {
    throw new Error("registry_invalid_argument: operation id must be a uuid");
  }
  if (value.currentSha256 !== undefined && value.currentSha256 !== null && !SHA256_TEXT_RE.test(String(value.currentSha256))) {
    throw new Error("registry_invalid_argument: current approval digest must be 64 hex");
  }
  return [
    `plan_sha256=${planSha256}`,
    `operation_id=${value.operationId ?? ""}`,
    `operator_label=${value.operatorLabel ?? ""}`,
    `approval_statement=${value.statement ?? ""}`,
    `approval_signature=${value.signature ?? ""}`,
    `withdrawal=${value.withdrawal ? JSON.stringify(value.withdrawal) : ""}`,
    `approval_current_sha256=${value.currentSha256 ?? ""}`,
  ];
}

export function verifyPlanSidecar({ plan, planSha256, sidecar, trust, expectedDeclarationsDigest = null }) {
  if (!sidecar) {
    throw new Error("approval_required: this transition needs --approval <plan>.approval.json (run app-promote sign)");
  }
  if (sidecar.plan_sha256 !== planSha256) {
    throw new Error("approval_plan_mismatch: the sidecar's plan_sha256 is not the SHA-256 of this plan file");
  }

  const verified = verifyApprovalLocally({
    statement: sidecar.statement,
    signature: sidecar.signature,
    trust,
    expected: plannedTuple(plan, expectedDeclarationsDigest),
  });
  if (verified.statement.origin === "submission") verifySubmissionSidecar(sidecar, trust);
  else if (verified.statement.origin !== "operator" || verified.statement.review_digest !== planSha256) {
    throw new Error("approval_refused:registry_statement_mismatch:review_digest: an operator approval reviews exactly this plan");
  }
  return verified;
}

function requireCurrentApproval({ read, trust, what }) {
  if (!isObject(read) || !isObject(read.version)) {
    throw new Error(`refused:approval_missing: ${what} is not a version the registry can read`);
  }
  const approval = read.approval;
  if (!isObject(approval)) {
    throw new Error(
      `refused:approval_missing: ${what} (${read.version.id}) has no approval; sign it and bind it with "app-promote resign" first`,
    );
  }
  if (approval.withdrawal) {
    throw new Error(
      `refused:approval_withdrawn: the current approval of ${what} (${read.version.id}) was withdrawn; re-approve it with "app-promote resign"`,
    );
  }
  const verification = verifyApprovalLocally({
    statement: approval.statement,
    signature: approval.signature,
    trust,
    expected: tupleFromVersionRead(read),
    row: approvalRow(approval),
  });
  return { approval, verification };
}

/**
 * Resolves what one write transition hands the SQL body, verifying every signature
 * locally before a transaction is opened:
 *
 * - insert (`absent -> live`): the sidecar's statement and signature, to be bound;
 * - reactivation (`rolled_back -> live`): the sidecar must be the version's current,
 *   unwithdrawn generation, whose digest the body requires;
 * - successor rollback (`live -> rolled_back`): the outgoing version's stored current
 *   approval, read back and verified here;
 * - first-activation rollback: the operation id alone, because no version is re-pinned.
 */
export function resolveRegistryExecution({
  dbUrl,
  plan,
  planSha256,
  transition,
  operationId,
  operatorLabel = null,
  sidecar = null,
  trust = null,
  expectedDeclarationsDigest = null,
  execFileSyncImpl = undefined,
}) {
  if (!WRITE_TRANSITIONS.has(transition)) return null;
  const base = { operationId, operatorLabel };
  if (transition === "first_rollback") return { ...base, material: "operation" };
  if (!trust) {
    throw new Error("registry_trust_config_invalid: a trust configuration is required to verify the approval before the transaction");
  }

  if (transition === "rollback_repin") {
    const read = readRegistryVersion({ dbUrl, versionId: plan.outgoing.version_id, execFileSyncImpl });
    const { approval, verification } = requireCurrentApproval({ read, trust, what: "the rollback target" });
    return {
      ...base,
      currentSha256: approval.statement_sha256,
      material: "stored_current",
      keyId: verification.statement.key_id,
      environment: verification.statement.environment,
      project: verification.statement.project,
    };
  }

  const verified = verifyPlanSidecar({ plan, planSha256, sidecar, trust, expectedDeclarationsDigest });
  if (verified.statement.origin === "submission") {
    base.reviewRecord = sidecar.review_record.text;
    base.signRecheck = sidecar.review_record.sign;
    base.statement = sidecar.statement;
  }
  if (INSERT_TRANSITIONS.has(transition)) {
    if (verified.keyState !== "signing") {
      throw new Error("approval_refused:registry_key_unknown:key_verify_only: a new approval must be signed by a key in state signing");
    }
    return {
      ...base,
      statement: sidecar.statement,
      signature: sidecar.signature,
      material: "bind",
      keyId: verified.statement.key_id,
      environment: verified.statement.environment,
      project: verified.statement.project,
      declarationsDigest: verified.statement.declarations_digest,
    };
  }

  // Reactivation: nothing is bound. The sidecar must be the stored current generation.
  const read = readRegistryVersion({ dbUrl, versionId: plan.successor.version_id, execFileSyncImpl });
  const { approval, verification } = requireCurrentApproval({ read, trust, what: "the version to reactivate" });
  if (approval.statement_sha256 !== sidecar.statement_sha256 || approval.signature !== sidecar.signature) {
    throw new Error(
      "refused:approval_not_current: the sidecar is not the version's current generation; sign and resign, then pass that sidecar",
    );
  }
  return {
    ...base,
    currentSha256: approval.statement_sha256,
    material: "sidecar_current",
    keyId: verification.statement.key_id,
    environment: verification.statement.environment,
    project: verification.statement.project,
  };
}

/**
 * The tool's step before any promotion transaction: claim the operation id, look for
 * its committed receipt, and otherwise resolve the transition's approval material.
 *
 * A committed operation returns `recorded` and resolves nothing: no sidecar is read
 * and no approval is compared, whatever has been re-signed or withdrawn since.
 */
export function prepareRegistryOperation({
  dbUrl,
  plan,
  planSha256,
  verb,
  transition,
  journalPath,
  newOperation = false,
  explicitOperationId = null,
  operatorLabel = null,
  approvalPath = null,
  trustPath = null,
  expectedDeclarationsDigest = null,
  // `false` stops after the receipt lookup: the caller resolves the approval itself, after
  // its own pre-transaction checks.
  resolve: resolveMaterial = true,
  env = process.env,
  execFileSyncImpl = undefined,
}) {
  const records = readPromotionRecords({ dbUrl, appId: plan.app.id, execFileSyncImpl });
  const receiptState = planReceiptState(records, planSha256);
  // An explicit retry can arrive without a journal. Look it up before writing any file.
  const claim = explicitOperationId === null
    ? claimOperation({ journalPath, planSha256, verb, newOperation, receiptState, records })
    : { operationId: explicitOperationId };
  const recorded = readOperationReceipt({ dbUrl, operationId: claim.operationId, execFileSyncImpl });
  if (recorded !== null) {
    if (recorded.plan_sha256 !== planSha256 || recorded.app_id !== plan.app.id) {
      throw new Error(
        `refused:operation_conflict: operation ${claim.operationId} already recorded a result for a different plan`,
      );
    }
    return {
      operationId: claim.operationId,
      journalPath,
      receiptState,
      recorded,
      superseded: recorded.id !== lastPlanReceipt(records, planSha256)?.id
        || recorded.body?.to_state !== (verb === "apply" ? "live" : "rolled_back"),
      registry: null,
    };
  }
  if (explicitOperationId !== null) {
    claimOperation({ journalPath, planSha256, verb, explicitOperationId, receiptState });
  }
  if (!resolveMaterial || !WRITE_TRANSITIONS.has(transition)) {
    return { operationId: claim.operationId, journalPath, receiptState, recorded: null, superseded: false, registry: null };
  }
  const needsTrust = transition !== "first_rollback";
  const needsSidecar = INSERT_TRANSITIONS.has(transition) || REACTIVATE_TRANSITIONS.has(transition);
  const registry = resolveRegistryExecution({
    dbUrl,
    plan,
    planSha256,
    transition,
    operationId: claim.operationId,
    operatorLabel,
    sidecar: needsSidecar && approvalPath ? readSidecar(approvalPath) : null,
    trust: needsTrust ? loadTrustConfig({ path: trustPath, env }).config : null,
    expectedDeclarationsDigest,
    execFileSyncImpl,
  });
  return { operationId: claim.operationId, journalPath, receiptState, recorded: null, superseded: false, registry };
}

// ---------------------------------------------------------------------------
// Local material: the ephemeral rehearsal sequence and the native seam
// ---------------------------------------------------------------------------

let localKey = null;
function localSigningKey() {
  if (!localKey) {
    const pair = generateKeyPairSync("ed25519");
    localKey = { keyId: "local-rehearsal", privateKey: pair.privateKey, publicKey: publicKeyText(pair.publicKey) };
  }
  return localKey;
}

export const LOCAL_REHEARSAL_IDENTITY = Object.freeze({ environment: "atum-nonprod", project: "local-rehearsal" });

/** The throwaway trust configuration that verifies what `localRegistryMaterial` signs. */
export function localRehearsalTrust() {
  const key = localSigningKey();
  return {
    profile: "atum.app-registry-trust/1",
    ...LOCAL_REHEARSAL_IDENTITY,
    keys: [{ key_id: key.keyId, public_key: key.publicKey, state: "signing" }],
    revoked_approvals: [],
  };
}

function assertLoopbackDatabase(dbUrl) {
  if (!normalizeDbEndpoint(dbUrl).loopback) {
    throw new Error("local_registry_non_loopback: throwaway approvals are only ever written to a loopback database");
  }
}

function ensureLocalDocument({ dbUrl, appId, digest, documents }) {
  if (readRegistryDocument({ dbUrl, digest })) return;
  const document = documents?.[digest];
  if (typeof document !== "string") {
    throw new Error(
      `registry_document_missing: no stored or supplied registration document hashes to ${digest}; run "app-promote document put" first`,
    );
  }
  registryQuery({
    dbUrl,
    authority: true,
    expression: `atum.app_registry_document_put('local-rehearsal', ${uuidLiteral(appId, "app id")}, ${textLiteral(document)}, '${digest}')`,
  });
}

function bindLocalApproval({ dbUrl, tuple, origin, reviewDigest, supersedes }) {
  const key = localSigningKey();
  const statement = buildApprovalStatement({
    ...LOCAL_REHEARSAL_IDENTITY,
    keyId: key.keyId,
    signer: "local-rehearsal",
    origin,
    tuple,
    generation: readNextGeneration({ dbUrl, appId: tuple.app_id }),
    supersedes,
    reviewDigest,
  });
  return { statement, signature: signApprovalStatement(statement, key.privateKey) };
}

/**
 * Self-signed approval material for a loopback database: the ephemeral PG17 sequence of
 * `rehearse` and the native seam. It follows the production order exactly (unsigned
 * rollback pass, sign what that pass reported, bind inside the committing transaction)
 * with a key nothing trusts. `runBound` is `runBoundSql`.
 */
export function localRegistryMaterial({
  dbUrl,
  plan,
  planSha256,
  expectTransition,
  bodySqlPath = undefined,
  documents = {},
  runBound,
}) {
  if (!WRITE_TRANSITIONS.has(expectTransition)) return null;
  assertLoopbackDatabase(dbUrl);
  const base = { operationId: randomUUID(), operatorLabel: "local-rehearsal" };
  if (expectTransition === "first_rollback") return base;

  if (expectTransition === "rollback_repin") {
    let read = readRegistryVersion({ dbUrl, versionId: plan.outgoing.version_id });
    if (isObject(read) && !isObject(read.approval)) {
      // A version promoted before the registry existed: the backfill, generation by generation.
      ensureLocalDocument({ dbUrl, appId: plan.app.id, digest: read.version.manifest_digest, documents });
      const signed = bindLocalApproval({
        dbUrl,
        tuple: tupleFromVersionRead(read),
        origin: "legacy_backfill",
        reviewDigest: null,
        supersedes: null,
      });
      registryQuery({
        dbUrl,
        expression: `atum.app_registry_approval_bind('local-rehearsal', ${uuidLiteral(randomUUID())}, ${textLiteral(signed.statement)}, ${textLiteral(signed.signature)})`,
      });
      read = readRegistryVersion({ dbUrl, versionId: plan.outgoing.version_id });
    }
    if (!isObject(read) || !isObject(read.approval)) {
      throw new Error("refused:approval_missing: the rollback target has no approval");
    }
    return { ...base, currentSha256: read.approval.statement_sha256 };
  }

  if (REACTIVATE_TRANSITIONS.has(expectTransition)) {
    const read = readRegistryVersion({ dbUrl, versionId: plan.successor.version_id });
    if (!isObject(read) || !isObject(read.approval)) {
      throw new Error("refused:approval_missing: the version to reactivate has no approval");
    }
    return { ...base, currentSha256: read.approval.statement_sha256 };
  }

  // Insert: the unsigned pass runs every other check and reports the rows to approve.
  ensureLocalDocument({ dbUrl, appId: plan.app.id, digest: plan.successor.manifest_digest, documents });
  const unsigned = runBound({
    dbUrl,
    plan,
    expectTransition,
    mode: "rollback",
    planSha256,
    ...(bodySqlPath ? { bodySqlPath } : {}),
  });
  const signed = bindLocalApproval({
    dbUrl,
    tuple: planSuccessorTuple(plan, declarationsDigest(unsigned.result.registry.declarations)),
    origin: "operator",
    reviewDigest: planSha256,
    supersedes: null,
  });
  return { ...base, ...signed };
}

/** Registration documents by digest, from files that hold registration entries. */
export function documentsFromRegistrationFiles(paths) {
  const documents = {};
  for (const path of paths) {
    if (!path || !existsSync(path)) continue;
    let entries;
    try {
      entries = JSON.parse(readFileSync(path, "utf8"));
    } catch {
      continue;
    }
    for (const entry of Array.isArray(entries) ? entries : [entries]) {
      try {
        const { document, digest } = canonicalRegistrationDocument(entry);
        documents[digest] = document;
      } catch {
        // Not a registration entry: nothing to offer for it.
      }
    }
  }
  return documents;
}

/** The documents a plan's local sequence needs: the registry's own bytes first, files second. */
export function collectPlanDocuments({ dbUrl, plan, registrationPaths = [], execFileSyncImpl = undefined }) {
  const documents = documentsFromRegistrationFiles(registrationPaths);
  const digests = [plan.successor.manifest_digest, plan.outgoing?.manifest_digest].filter(Boolean);
  for (const digest of digests) {
    const stored = readRegistryDocument({ dbUrl, digest, execFileSyncImpl });
    if (isObject(stored) && typeof stored.document === "string" && stored.app_id === plan.app.id) {
      documents[digest] = stored.document;
    }
  }
  return documents;
}

// ---------------------------------------------------------------------------
// Readiness (GET /api/admin/apps/registry/readiness)
// ---------------------------------------------------------------------------

export function readinessUrlFor({ url = null, shellDomain }) {
  const origin = new URL(/^https?:\/\//iu.test(shellDomain) ? shellDomain : `https://${shellDomain}`).origin;
  const raw = url ?? `${origin}/api/admin/apps/registry/readiness`;
  let parsed;
  try {
    parsed = new URL(raw);
  } catch {
    throw new Error("registry_readiness_url_invalid: --readiness-url is not a URL");
  }
  const loopback = ["127.0.0.1", "localhost", "[::1]"].includes(parsed.hostname);
  if (parsed.protocol !== "https:" && !(loopback && parsed.protocol === "http:")) {
    throw new Error("registry_readiness_url_invalid: the readiness URL must be https (http only on loopback)");
  }
  if (parsed.pathname !== "/api/admin/apps/registry/readiness") {
    throw new Error("registry_readiness_url_invalid: the readiness URL must end in /api/admin/apps/registry/readiness");
  }
  if (parsed.origin !== origin || parsed.username || parsed.password) {
    throw new Error("registry_readiness_url_invalid: the readiness URL must match the serving Shell origin");
  }
  return parsed.toString();
}

/**
 * Reads the serving deployment's readiness. The admin credential comes from an
 * environment variable and is sent as a `Cookie` (the admin session) or an
 * `Authorization` header; it is never printed and never placed in argv.
 */
export async function fetchRegistryReadiness({
  url,
  authValue = null,
  authHeader = "cookie",
  fetchImpl = fetch,
  timeoutMs = 15_000,
}) {
  if (!authValue) {
    throw new Error("registry_readiness_auth_missing: set the admin credential environment variable (--readiness-auth-env)");
  }
  if (authHeader !== "cookie" && authHeader !== "authorization") {
    throw new Error("registry_invalid_argument: --readiness-auth-header must be cookie or authorization");
  }
  let response;
  try {
    response = await fetchImpl(url, {
      headers: { Accept: "application/json", [authHeader === "cookie" ? "Cookie" : "Authorization"]: authValue },
      redirect: "manual",
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch {
    throw new Error("registry_readiness_unreachable: the readiness route did not answer");
  }
  if (response.status !== 200 && response.status !== 503) {
    throw new Error(`registry_readiness_refused: the readiness route answered ${response.status} (admin session required)`);
  }
  let body;
  try {
    body = await response.json();
  } catch {
    throw new Error("registry_readiness_invalid: the readiness route did not return JSON");
  }
  if (!isObject(body) || typeof body.ready !== "boolean" || typeof body.mode !== "string") {
    throw new Error("registry_readiness_invalid: the readiness body has no ready and mode");
  }
  return response.status === 503 ? { ...body, ready: false, reason: body.reason ?? "http_503" } : body;
}

/** Every reason this readiness does not match `expected`. Empty when it matches. */
export function readinessIssues(readiness, expected) {
  const issues = [];
  if (readiness.ready !== true) issues.push(`not_ready:${String(readiness.reason ?? "unknown")}`);
  if (expected.mode !== undefined && readiness.mode !== expected.mode) {
    issues.push(`mode: serving ${String(readiness.mode)}, expected ${expected.mode}`);
  }
  if (expected.environment !== undefined && readiness.environment !== expected.environment) {
    issues.push(`environment: serving ${String(readiness.environment)}, expected ${expected.environment}`);
  }
  if (expected.project !== undefined && readiness.project !== expected.project) {
    issues.push(`project: serving ${String(readiness.project)}, expected ${expected.project}`);
  }
  if (expected.keyId !== undefined && !(Array.isArray(readiness.key_ids) && readiness.key_ids.includes(expected.keyId))) {
    issues.push(`key_id: ${expected.keyId} is not trusted by the serving deployment`);
  }
  if (expected.trustGeneration !== undefined && readiness.trust_generation !== expected.trustGeneration) {
    issues.push("trust_generation: the serving trust configuration is not the expected generation");
  }
  if (expected.statementProfile !== undefined && readiness.statement_profile !== expected.statementProfile) {
    issues.push(`statement_profile: serving ${String(readiness.statement_profile)}`);
  }
  return issues;
}

/**
 * A version with no bundled entry is served only by a deployment in `enforce` that
 * trusts the approval's key for the same environment and project. Checked before the
 * promotion transaction; refuses otherwise.
 */
export async function requireRegistryReadiness({ url, authValue, authHeader, expected, fetchImpl = fetch }) {
  const readiness = await fetchRegistryReadiness({ url, authValue, authHeader, fetchImpl });
  const issues = readinessIssues(readiness, { mode: "enforce", statementProfile: APP_REGISTRATION_APPROVAL_PROFILE, ...expected });
  if (issues.length > 0) {
    throw new Error(`registry_readiness_refused: ${issues.join("; ")}`);
  }
  return {
    kind: "registry_readiness",
    checked_at: new Date().toISOString(),
    mode: readiness.mode,
    environment: readiness.environment,
    project: readiness.project,
    trust_generation: readiness.trust_generation,
    key_ids: readiness.key_ids,
    build_commit: readiness.build_commit ?? null,
  };
}

// ---------------------------------------------------------------------------
// Status
// ---------------------------------------------------------------------------

/** Executor read: the app a slug names, or null. */
export function readRegistryAppBySlug({ dbUrl, slug, execFileSyncImpl = undefined }) {
  return registryQuery({
    dbUrl,
    readOnly: true,
    execFileSyncImpl,
    expression: `select jsonb_build_object('id', a.id, 'slug', a.slug, 'status', a.status,
        'active_version_id', a.active_version_id, 'revoked', exists(select from atum_private.bot_api_apps
          where app_id=a.id and access_revoked_at is not null))
      from atum.apps a where a.slug = ${textLiteral(slug)}`,
  });
}

/** With a trust configuration, whether a stored approval verifies against the rows it approves. */
function storedApprovalVerification(entry, trust) {
  if (!trust) return {};
  try {
    verifyApprovalLocally({
      statement: entry.approval.statement,
      signature: entry.approval.signature,
      trust,
      expected: tupleFromVersionRead(entry),
      row: approvalRow(entry.approval),
    });
    return { verified: true };
  } catch (error) {
    return { verified: false, reason: error instanceof Error ? error.message : String(error) };
  }
}

/**
 * The registry's view of one app for `status` and `app-registration.mjs`: its versions,
 * whether each one's document is stored, and each current approval. A failed read is
 * reported, never shown as empty. `trust` adds a local verification of every approval.
 */
export function readRegistryStatus({ dbUrl, appId, trust = null, execFileSyncImpl = undefined }) {
  try {
    const versions = readRegistryTuples({ dbUrl, scope: "tuples", appId, execFileSyncImpl });
    const records = readPromotionRecords({ dbUrl, appId, execFileSyncImpl });
    return {
      available: true,
      versions: versions.map((entry) => ({
        app_version_id: entry.version.id,
        version: entry.version.version,
        live: entry.live,
        manifest_digest: entry.version.manifest_digest,
        document_stored: entry.document_stored,
        approval: isObject(entry.approval)
          ? {
              approval_id: entry.approval.approval_id,
              generation: Number(entry.approval.generation),
              key_id: entry.approval.key_id,
              signer: entry.approval.signer,
              statement_sha256: entry.approval.statement_sha256,
              withdrawn: Boolean(entry.approval.withdrawal),
              ...storedApprovalVerification(entry, trust),
            }
          : null,
      })),
      records: {
        total: records.length,
        last_receipt: records.filter((record) => record.kind === "receipt").at(-1) ?? null,
      },
    };
  } catch (error) {
    return { available: false, error: error instanceof Error ? error.message : String(error) };
  }
}

// ---------------------------------------------------------------------------
// Subcommands
// ---------------------------------------------------------------------------

function flagText(flags, name) {
  return typeof flags[name] === "string" && flags[name].length > 0 ? flags[name] : null;
}

function requireFlag(flags, name, usage) {
  const value = flagText(flags, name);
  if (value === null) throw new Error(`usage: ${usage} (missing --${name})`);
  return value;
}

function databaseUrl(flags) {
  const dbUrl = flagText(flags, "db-url") ?? process.env.DATABASE_URL;
  if (!dbUrl) throw new Error("db_url_required: pass --db-url or set DATABASE_URL");
  return dbUrl;
}

export function operatorLabelFrom(flags, env = process.env) {
  const label = flagText(flags, "operator-label") ?? env.ATUM_OPERATOR_LABEL ?? null;
  if (label !== null && (label.trim().length < 3 || label.trim().length > 200)) {
    throw new Error("operator_label_invalid: --operator-label must be 3 to 200 characters");
  }
  return label;
}

function print(value) {
  console.log(JSON.stringify(value, null, 2));
}

function readRegistrationEntry(path, slug) {
  const parsed = JSON.parse(readFileSync(resolve(path), "utf8"));
  const candidates = Array.isArray(parsed) ? parsed : [parsed];
  const raw = candidates.find((entry) => entry?.specialist?.id === slug);
  if (!raw) throw new Error(`unknown_app: slug "${slug}" not found in ${path}`);
  return raw;
}

function bundledEntryFor(slug, path) {
  if (!existsSync(path)) return null;
  const entries = JSON.parse(readFileSync(path, "utf8"));
  const raw = Array.isArray(entries) ? entries.find((entry) => entry?.specialist?.id === slug) : null;
  return raw ? AppRegistrationSchema.parse(raw) : null;
}

/** G8, G9 and the glyph vocabulary, then the canonical projection and its digest. */
export function admitRegistrationDocument({ raw, bundledRegistrationsPath }) {
  const entry = AppRegistrationSchema.parse(raw);
  const issues = appRegistryAdmissionIssues({
    raw,
    entry,
    bundled: bundledEntryFor(entry.specialist.id, bundledRegistrationsPath),
  });
  if (issues.length > 0) {
    throw new Error(`refused:document_admission: ${issues.map((issue) => `${issue.code}: ${issue.message}`).join("; ")}`);
  }
  return { entry, ...canonicalRegistrationDocument(raw) };
}

export function putDocument({ dbUrl, label, appId, document, digest }) {
  return registryQuery({
    dbUrl,
    authority: true,
    expression: `atum.app_registry_document_put(${textLiteral(label)}, ${uuidLiteral(appId, "app id")}, ${textLiteral(document)}, '${digest}')`,
  });
}

function cmdReserve(positionals, flags) {
  const usage = "app-promote reserve <slug> --app-id <uuid> --display-name <name> [--operator-label <label>] [--db-url <url>]";
  const slug = positionals[0];
  if (!slug) throw new Error(`usage: ${usage}`);
  const result = registryQuery({
    dbUrl: databaseUrl(flags),
    authority: true,
    expression: `atum.app_registry_reserve(${textLiteral(operatorLabelFrom(flags))}, ${uuidLiteral(requireFlag(flags, "app-id", usage), "--app-id")}, ${textLiteral(slug)}, ${textLiteral(requireFlag(flags, "display-name", usage))})`,
  });
  print({ ok: true, reservation: result });
}

function cmdDocument(positionals, flags, defaults) {
  const usage = "app-promote document put <slug> --registration-file <file> [--operator-label <label>] [--db-url <url>] | document get <digest>";
  const [verb, subject] = positionals;
  if (verb === "get") {
    if (!subject) throw new Error(`usage: ${usage}`);
    const stored = readRegistryDocument({ dbUrl: databaseUrl(flags), digest: subject });
    if (!stored) throw new Error(`refused:document_missing: no stored document hashes to ${subject}`);
    print({ ok: true, manifest_digest: stored.manifest_digest, app_id: stored.app_id, document: JSON.parse(stored.document) });
    return;
  }
  if (verb !== "put" || !subject) throw new Error(`usage: ${usage}`);
  const raw = readRegistrationEntry(requireFlag(flags, "registration-file", usage), subject);
  const { entry, document, digest } = admitRegistrationDocument({ raw, bundledRegistrationsPath: defaults.registrationsPath });
  const stored = putDocument({ dbUrl: databaseUrl(flags), label: operatorLabelFrom(flags), appId: entry.appId, document, digest });
  print({ ok: true, document: stored });
}

function servedPublicly(path) {
  const publicDirectory = existsSync(SHELL_PUBLIC_DIR) ? realpathSync.native(SHELL_PUBLIC_DIR) : SHELL_PUBLIC_DIR;
  return path === publicDirectory || path.startsWith(`${publicDirectory}${sep}`);
}

/**
 * Canonicalizes an icon and writes the rendition to a private staging directory.
 * Nothing here calls the look store: a registered asset is a served asset.
 */
export async function stageIconPrivately({ slug, sourcePath, stagingDir = null }) {
  const result = await canonicalAppIcon(readFileSync(resolve(sourcePath)));
  if (!result.success) {
    throw new Error(`refused:icon_invalid: ${JSON.stringify(result.issues ?? result.error ?? result)}`);
  }
  const { icon } = result;
  const directory = resolve(stagingDir ?? join(homedir(), ".atum", "app-staging", slug, "icon"));
  let parent = directory;
  while (!existsSync(parent) && dirname(parent) !== parent) parent = dirname(parent);
  if (servedPublicly(directory) || servedPublicly(realpathSync.native(parent))) {
    throw new Error("refused:staging_dir_public: the staging directory must not be inside the Shell public directory");
  }
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const realDirectory = realpathSync.native(directory);
  if (servedPublicly(realDirectory)) {
    throw new Error("refused:staging_dir_public: the staging directory must not be inside the Shell public directory");
  }
  const staged = join(realDirectory, `${icon.sha256}.png`);
  const existing = lstatSync(staged, { throwIfNoEntry: false });
  if (existing && (!existing.isFile() || existing.nlink !== 1)) {
    throw new Error("refused:staging_destination: refusing a linked or non-file icon destination");
  }
  const temporary = join(realDirectory, `.${randomUUID()}.tmp`);
  writeFileSync(temporary, icon.bytes, { flag: "wx", mode: 0o600 });
  try {
    renameSync(temporary, staged);
  } finally {
    rmSync(temporary, { force: true });
  }
  return {
    sha256: icon.sha256,
    mime: icon.mime,
    bytes: icon.bytes.byteLength,
    width: icon.width,
    height: icon.height,
    avatar_src: `/api/matrix/v1/look-assets/${icon.sha256}`,
    file: staged,
    published: false,
  };
}

function iconDigestOfDocument(documentText) {
  try {
    const match = LOOK_ASSET_PATH_RE.exec(String(JSON.parse(documentText)?.specialist?.avatarSrc ?? ""));
    return match ? match[1] : null;
  } catch {
    return null;
  }
}

/** The look and icon the app serves now, appended before anything is staged, so a rollback knows where to return. */
export function captureLookPointer({ dbUrl, appId, label = null, planSha256 = null }) {
  // Executor read: the app pack's pointer and the digest of the version it points at.
  const pack = registryQuery({
    dbUrl,
    readOnly: true,
    expression: `select jsonb_build_object('pack_id', p.id, 'current_version', p.current_version,
        'version_digest', (select v.digest from atum.look_pack_versions v
                           where v.pack_id = p.id and v.version = p.current_version))
      from atum.look_packs p where p.publisher_kind = 'app' and p.app_id = ${uuidLiteral(appId, "app id")}`,
  });
  const live = readRegistryTuples({ dbUrl, scope: "live", appId })[0] ?? null;
  const pinnedDocument = live ? readRegistryDocument({ dbUrl, digest: live.version.manifest_digest }) : null;
  const pointed = isObject(pack) && Number.isInteger(pack.current_version) && typeof pack.version_digest === "string";
  const body = {
    pack_id: isObject(pack) ? pack.pack_id : null,
    current_version: pointed ? pack.current_version : null,
    version_digest: pointed ? pack.version_digest : null,
    icon_sha256: pinnedDocument ? iconDigestOfDocument(pinnedDocument.document) : null,
    ...(planSha256 ? { plan_sha256: planSha256 } : {}),
  };
  const stored = appendRecord({ dbUrl, label, appId, kind: "look_pointer", planSha256, body });
  return { record_id: stored.id, ...body };
}

export function botChecklist(dbUrl, appId, linking) {
  const facts = registryQuery({ dbUrl, readOnly: true, expression: `select jsonb_build_object(
    'enrolled',b.app_id is not null,'published',b.matrix_user is not null and d.published_at is not null and d.retired_at is null,
    'provisioned',api.transport_mode='bot_api' and api.access_revoked_at is null,
    'credentials', (select count(distinct c.direction)=2 from atum.app_service_credentials c where c.app_id=a.id
      and c.revoked_at is null and c.not_before<=now() and (c.expires_at is null or c.expires_at>now())
      and ((c.direction='platform_to_app' and c.scopes=array['lifecycle.deliver'])
        or (c.direction='app_to_platform' and c.scopes=array['identity.claim.create']))),
    'roster',exists(select from atum_private.roster_policy where entry_kind='app' and entry_id=a.id::text
      and roster_state='coming_soon' and not roster_default))
    from atum.apps a left join atum_private.app_bots b on b.app_id=a.id
    left join atum_private.app_bot_devices d on d.app_id=b.app_id and d.generation=b.device_generation
    left join atum_private.bot_api_apps api on api.app_id=a.id where a.id=${uuidLiteral(appId)}` });
  return [
    ["Reserve app", true], ["Enroll bot with staged icon digest", facts.enrolled],
    ["Provision Matrix identity, publish device and verify fleet selection", facts.published],
    ["Run bot_api_app_provision", facts.provisioned],
    ["Create lifecycle and claim credentials for linking apps", !linking || facts.credentials],
    ["Set roster coming_soon, non-default", facts.roster],
    ["Stage, attest, plan, rehearse unsigned, sign and apply closed", false],
    ["Issue Bot API token and have developer set webhook", false], ["Open", false],
  ].map(([step, done]) => ({ step, done: Boolean(done) }));
}

export function stageDraft({ dbUrl, label, appId, draft }) {
  const put = registryQuery({
    dbUrl, authority: true,
    expression: `atum.app_registry_draft_put(${textLiteral(label)}, ${uuidLiteral(appId, "app id")}, ${jsonLiteral(draft)})`,
  });
  const readback = readRegistryVersion({ dbUrl, versionId: draft.id });
  const row = readback?.version;
  if (!isObject(row) || row.id !== draft.id || row.app_id !== appId || row.version !== draft.version
    || row.runtime_base_url !== draft.runtime_base_url || row.manifest_digest !== draft.manifest_digest
    || row.config_digest !== draft.config_digest || row.status !== "draft" || row.conformance_status !== "untested"
    || readback.document_stored !== true) {
    throw new Error("stage_readback_mismatch: the stored source draft is not the draft that was staged");
  }
  return { ...draft, replayed: put.replayed === true };
}

async function cmdStage(positionals, flags, defaults) {
  const usage = "app-promote stage <slug> --registration-file <file> --draft-id <uuid> --version <label> --runtime-base-url <url> --config-sha <hex> [--icon <file>] [--staging-dir <dir>] [--operator-label <label>] [--db-url <url>]";
  const slug = positionals[0];
  if (!slug) throw new Error(`usage: ${usage}`);
  const dbUrl = databaseUrl(flags);
  const label = operatorLabelFrom(flags);
  const raw = readRegistrationEntry(requireFlag(flags, "registration-file", usage), slug);
  const { entry, document, digest } = admitRegistrationDocument({ raw, bundledRegistrationsPath: defaults.registrationsPath });
  const draft = {
    id: requireFlag(flags, "draft-id", usage),
    version: requireFlag(flags, "version", usage),
    runtime_base_url: requireFlag(flags, "runtime-base-url", usage),
    manifest_digest: digest,
    config_digest: requireFlag(flags, "config-sha", usage),
  };

  // 1. The prior pointers, before anything is staged.
  const lookPointer = captureLookPointer({ dbUrl, appId: entry.appId, label });

  // 2. The icon rendition, private. The document must already name the digest it carries.
  let icon = null;
  if (flagText(flags, "icon")) {
    icon = await stageIconPrivately({ slug, sourcePath: flags.icon, stagingDir: flagText(flags, "staging-dir") });
    const declared = iconDigestOfDocument(document);
    if (declared !== icon.sha256) {
      throw new Error(
        `refused:icon_digest_mismatch: the document names icon ${declared} and the staged rendition hashes to ${icon.sha256}`,
      );
    }
  }

  // 3. The document and the source draft, each read back.
  const storedDocument = putDocument({ dbUrl, label, appId: entry.appId, document, digest });
  const sourceDraft = stageDraft({ dbUrl, label, appId: entry.appId, draft });
  print({
    ok: true,
    app_id: entry.appId,
    slug,
    manifest_digest: digest,
    document: storedDocument,
    source_draft: sourceDraft,
    look_pointer: lookPointer,
    icon,
    checklist: botChecklist(dbUrl, entry.appId, Boolean(entry.connection)),
    look: { staged: false, published: false },
    published: false,
  });
}

function cmdEvidence(positionals, flags) {
  const usage = "app-promote evidence put <slug> --app-id <uuid> --record-file <file> [--operator-label <label>] [--db-url <url>]";
  if (positionals[0] !== "put" || !positionals[1]) throw new Error(`usage: ${usage}`);
  const bytes = readFileSync(resolve(requireFlag(flags, "record-file", usage)));
  const record = bytes.toString("utf8");
  if (operatorLabelFrom(flags)?.startsWith("github-actions:")) throw new Error("refused:reserved_attestation_label");
  if (!Buffer.from(record, "utf8").equals(bytes)) throw new Error("evidence_record_invalid: the record is not UTF-8 text");
  const digest = sha256Text(record);
  const stored = registryQuery({
    dbUrl: databaseUrl(flags),
    authority: true,
    expression: `atum.app_attestation_evidence_put(${textLiteral(operatorLabelFrom(flags))}, ${uuidLiteral(requireFlag(flags, "app-id", usage), "--app-id")}, ${textLiteral(record)}, '${digest}')`,
  });
  print({ ok: true, evidence: stored, evidence_record: `registry-evidence:${digest}`, evidence_digest: digest });
}

function parseGeneration(flags) {
  const raw = flagText(flags, "generation");
  if (raw === null) return null;
  if (!/^[1-9][0-9]{0,15}$/u.test(raw)) throw new Error("registry_invalid_argument: --generation must be a positive integer");
  return Number(raw);
}

function parseSupersedes(flags) {
  const raw = flagText(flags, "supersedes");
  if (raw === null || raw === "null") return null;
  if (!UUID_TEXT_RE.test(raw)) throw new Error("registry_invalid_argument: --supersedes must be a uuid or null");
  return raw;
}

function legacyTuplesFor(path, project) {
  const parsed = AppRegistryLegacyAllowlistSchema.safeParse(JSON.parse(readFileSync(resolve(path), "utf8")));
  if (!parsed.success) throw new Error(`legacy_tuples_invalid: ${path} is not an ${APP_REGISTRY_LEGACY_PROFILE} file`);
  return parsed.data.tuples[project] ?? [];
}

function assertReviewedLegacyTuple({ path, project, tuple }) {
  if (!legacyTuplesFor(path, project).some((candidate) => appRegistryTupleDifference(candidate, tuple) === null)) {
    throw new Error(
      `refused:legacy_tuple_not_reviewed: ${tuple.slug} ${tuple.app_version_id} is not a reviewed tuple for project ${project} in ${path}`,
    );
  }
}

/**
 * `sign`: offline. Reads the unsigned plan and the unsigned rehearsal beside it, signs
 * one statement, and writes the sidecar. It opens the plan read-only and never writes
 * it: the plan's bytes and hash are the same before and after.
 *
 * `sign --version <uuid>` signs a version that already exists (the backfill, a key
 * rotation, a re-approval), reading its rows through the registry.
 */
export function signPlanApproval({
  planPath = null,
  rehearsalPath = null,
  versionId = null,
  dbUrl = null,
  keyFile,
  keyId,
  signer,
  environment,
  project,
  origin = "operator",
  generation = null,
  supersedes = undefined,
  reviewer = null,
  reviewRecordPath = null,
  submissionReview = null,
  legacyTuplesPath = null,
  iconFile = null,
  outPath = null,
  now = new Date(),
}) {
  if (origin === "submission" && (!submissionReview || !planPath || !dbUrl || submissionReview.record.reviewed_by === signer)) {
    throw new Error("refused:submission_review_required");
  }
  if (!KEY_ID_RE.test(String(keyId))) throw new Error("registry_invalid_argument: --key-id");
  if (reviewer !== null && reviewer === signer) {
    throw new Error("refused:signer_is_reviewer: the signer and the reviewer must be two people");
  }
  const privateKey = loadSigningKey(keyFile);
  let planSha256 = null;
  let tuple;
  let nextGeneration = generation;
  let currentApprovalId = supersedes;
  let documentText = null;

  if (planPath) {
    if (origin !== "operator" && origin !== "submission") throw new Error("registry_invalid_argument: invalid plan origin");
    const { plan, planSha256: digest } = readUnsignedPlan(planPath);
    planSha256 = digest;
    if (submissionReview && submissionReview.planSha256 !== digest) throw new Error("sign_plan_changed");
    const existing = dbUrl ? readRegistryVersion({ dbUrl, versionId: plan.successor.version_id }) : null;
    if (isObject(existing) && existing.version?.status === "approved") {
      // The version already exists: a re-approval. Its rows are the tuple.
      tuple = tupleFromVersionRead(existing);
      const difference = appRegistryTupleDifference(plannedTuple(plan), tuple);
      if (difference) throw new Error(`refused:approval_mismatch:${difference}: stored version differs from the plan`);
      currentApprovalId = currentApprovalId === undefined ? (existing.approval?.approval_id ?? null) : currentApprovalId;
    } else {
      const rehearsal = JSON.parse(readFileSync(rehearsalPath, "utf8"));
      const registry = rehearsal?.production_result?.registry;
      if (rehearsal?.plan_sha256 !== planSha256 || !INSERT_TRANSITIONS.has(String(rehearsal?.transition))
        || !isObject(registry) || registry.declarations?.app_version_id !== plan.successor.version_id) {
        throw new Error(
          "sign_rehearsal_required: sign needs the unsigned rehearsal of this exact plan (run app-promote rehearse first)",
        );
      }
      tuple = plannedTuple(plan, declarationsDigest(registry.declarations));
      documentText = rehearsal.registry?.successor_document ?? null;
      if (documentText !== null && sha256Text(documentText) !== tuple.manifest_digest) {
        throw new Error("registry_document_digest_mismatch: the rehearsal document differs from the plan");
      }
      if (documentText && iconDigestOfDocument(documentText) && !iconFile && !submissionReview) {
        throw new Error("refused:icon_required: supply the staged PNG with --icon-file");
      }
      nextGeneration ??= Number.isSafeInteger(rehearsal.registry?.next_generation) ? rehearsal.registry.next_generation : null;
      currentApprovalId = currentApprovalId === undefined ? (rehearsal.registry?.successor_approval_id ?? null) : currentApprovalId;
    }
    if (dbUrl) {
      nextGeneration ??= readNextGeneration({ dbUrl, appId: plan.app.id });
      documentText = readRegistryDocument({ dbUrl, digest: plan.successor.manifest_digest })?.document ?? null;
    }
  } else {
    if (!versionId || !dbUrl) throw new Error("usage: app-promote sign <plan.json> ... | sign --version <uuid> --db-url <url> ...");
    const read = readRegistryVersion({ dbUrl, versionId });
    if (!isObject(read)) throw new Error(`refused:approval_mismatch:app_version_id: version ${versionId} not found`);
    tuple = tupleFromVersionRead(read);
    nextGeneration ??= readNextGeneration({ dbUrl, appId: read.app.id });
    currentApprovalId = currentApprovalId === undefined ? (read.approval?.approval_id ?? null) : currentApprovalId;
    documentText = readRegistryDocument({ dbUrl, digest: read.version.manifest_digest })?.document ?? null;
    if (origin === "operator") {
      // Re-signing a promoted version reviews the plan its current generation reviewed.
      planSha256 = read.approval ? (JSON.parse(read.approval.statement).review_digest ?? null) : null;
      if (planSha256 === null) {
        throw new Error("refused:review_digest_required: an operator approval names the plan it reviews; pass the plan file");
      }
    }
  }
  if (origin === "legacy_backfill") {
    assertReviewedLegacyTuple({ path: legacyTuplesPath ?? DEFAULT_LEGACY_TUPLES_PATH, project, tuple });
  }
  if (nextGeneration === null) {
    throw new Error("sign_generation_required: pass --generation (and --supersedes), or --db-url to read them");
  }

  // Checked before signing: the private rendition is the icon the document names.
  let icon = submissionReview ? reviewedIcon(submissionReview.icon, documentText) : null;
  if (iconFile) {
    const bytes = readFileSync(resolve(iconFile));
    icon = reviewedIcon(bytes, documentText);
  }

  const statement = buildApprovalStatement({
    environment,
    project,
    keyId,
    signer,
    origin,
    tuple,
    generation: nextGeneration,
    supersedes: currentApprovalId ?? null,
    reviewDigest: origin === "legacy_backfill" ? null : submissionReview?.reviewDigest ?? planSha256,
    issuedAt: now,
  });
  const signature = signApprovalStatement(statement, privateKey);
  const sidecar = buildSidecar({
    planSha256: planPath ? planSha256 : null,
    statement,
    signature,
    reviewRecord: reviewRecordPath ? JSON.parse(readFileSync(resolve(reviewRecordPath), "utf8")) : null,
  });
  if (submissionReview) {
    const { text, sign, look } = submissionReview;
    sidecar.review_record = { text, sign, look };
    sidecar.review_record.binding = signBytes(null, submissionInput(sidecar), privateKey).toString("base64url");
  }
  const destination = resolve(outPath ?? (planPath ? defaultApprovalPath(planPath) : `${tuple.slug}-${tuple.app_version_id}.approval.json`));
  const output = statSync(destination, { throwIfNoEntry: false });
  const aliases = (path) => {
    const input = statSync(path);
    return output && input.dev === output.dev && input.ino === output.ino;
  };
  if (planPath && aliases(planPath)) {
    throw new Error("refused:sidecar_is_plan: the sidecar is written beside the plan, never over it");
  }
  if (aliases(keyFile)) throw new Error("refused:sidecar_is_key: refusing to overwrite the signing key");
  writeJsonAtomically(destination, sidecar, 0o644);
  return { sidecarPath: destination, sidecar, icon, public_key: publicKeyText(privateKey) };
}

async function cmdSign(positionals, flags, defaults) {
  const usage = "app-promote sign <plan.json> --key-file <pem> --key-id <id> --signer <label> --environment <atum-prod|atum-nonprod> --project <name> [--rehearsal <file>] [--generation <n> --supersedes <uuid|null>] [--db-url <url>] [--reviewer <label>] [--review-record <file>] [--icon-file <png>] [--out <sidecar>] | sign --version <uuid> --origin legacy_backfill|operator --db-url <url> ...";
  const planPath = positionals[0] ? resolve(positionals[0]) : null;
  const before = planPath ? readFileSync(planPath) : null;
  const submission = flags.origin === "submission" || flags.submission !== undefined;
  let submissionReview = null;
  if (submission) {
    if (!planPath || (flags.origin && flags.origin !== "submission") || flags["review-record"]) throw new Error("refused:submission_arguments");
    const dbUrl = databaseUrl(flags);
    const { plan, planSha256 } = readUnsignedPlan(planPath);
    const row = submissionRow(dbUrl, requireFlag(flags, "submission", usage));
    submissionReview = await reviewSubmission({ dbUrl, row, store: quarantine(), plan,
      fields: JSON.parse(readFileSync(requireFlag(flags, "operator-fields", usage), "utf8")),
      signer: requireFlag(flags, "signer", usage), bundledRegistrationsPath: defaults.registrationsPath });
    submissionReview.planSha256 = planSha256;
    await confirmReview(submissionReview, flagText(flags, "confirm-review-digest"));
  }
  const result = signPlanApproval({
    planPath, submissionReview,
    rehearsalPath: planPath ? resolve(flagText(flags, "rehearsal") ?? defaults.siblingPath(planPath, "rehearsal")) : null,
    versionId: flagText(flags, "version"),
    dbUrl: submission ? databaseUrl(flags) : flagText(flags, "db-url"),
    keyFile: requireFlag(flags, "key-file", usage),
    keyId: requireFlag(flags, "key-id", usage),
    signer: requireFlag(flags, "signer", usage),
    environment: requireFlag(flags, "environment", usage),
    project: requireFlag(flags, "project", usage),
    origin: submission ? "submission" : flagText(flags, "origin") ?? "operator",
    generation: parseGeneration(flags),
    supersedes: flags.supersedes === undefined ? undefined : parseSupersedes(flags),
    reviewer: flagText(flags, "reviewer"),
    reviewRecordPath: flagText(flags, "review-record"),
    legacyTuplesPath: flagText(flags, "legacy-tuples"),
    iconFile: flagText(flags, "icon-file"),
    outPath: flagText(flags, "out"),
  });
  if (before && !readFileSync(planPath).equals(before)) {
    throw new Error("sign_plan_changed: the plan file changed while signing");
  }
  print({
    ok: true,
    sidecar_path: result.sidecarPath,
    plan_sha256: result.sidecar.plan_sha256,
    key_id: result.sidecar.key_id,
    statement_sha256: result.sidecar.statement_sha256,
    statement: JSON.parse(result.sidecar.statement),
    icon: result.icon,
  });
}

/**
 * `resign`: binds a new generation for a version that already exists, in its own
 * transaction, without moving the pin. Used by the backfill, by key rotation and to
 * re-approve after a withdrawal.
 */
export function resignApproval({
  dbUrl,
  sidecarPath,
  trust,
  planPath = null,
  operationId = null,
  operatorLabel = null,
  legacyTuplesPath = null,
  execFileSyncImpl = undefined,
}) {
  const sidecar = readSidecar(sidecarPath);
  if (planPath) {
    const { plan, planSha256 } = readUnsignedPlan(planPath);
    if (sidecar.plan_sha256 !== planSha256) {
      throw new Error("approval_plan_mismatch: the sidecar's plan_sha256 is not the SHA-256 of this plan file");
    }
    verifyPlanSidecar({ plan, planSha256, sidecar, trust });
  }
  const parsed = parseApprovalStatement(sidecar.statement);
  if (!parsed.ok) throw new Error(`approval_refused:registry_signature_invalid:${parsed.detail}`);
  const read = readRegistryVersion({ dbUrl, versionId: parsed.statement.app_version_id, execFileSyncImpl });
  if (!isObject(read) || !isObject(read.version)) {
    throw new Error("refused:approval_mismatch:app_version_id: the statement names a version the registry does not hold");
  }
  const verification = verifyApprovalLocally({
    statement: sidecar.statement,
    signature: sidecar.signature,
    trust,
    expected: tupleFromVersionRead(read),
  });
  if (verification.keyState !== "signing") {
    throw new Error("approval_refused:registry_key_unknown:key_verify_only: a new approval must be signed by a key in state signing");
  }
  if (verification.statement.origin === "submission") verifySubmissionSidecar(sidecar, trust);
  if (verification.statement.origin === "legacy_backfill") {
    assertReviewedLegacyTuple({
      path: legacyTuplesPath ?? DEFAULT_LEGACY_TUPLES_PATH,
      project: verification.statement.project,
      tuple: approvalStatementTuple(verification.statement),
    });
  }
  const pinBefore = read.app.active_version_id;

  // The operation id is journaled beside the sidecar before the transaction, so a retry reuses it.
  const journalPath = `${resolve(sidecarPath)}.operation.json`;
  let operation = operationId;
  if (operation === null && existsSync(journalPath)) {
    const journal = JSON.parse(readFileSync(journalPath, "utf8"));
    if (journal?.statement_sha256 === sidecar.statement_sha256 && UUID_TEXT_RE.test(String(journal?.operation_id))) {
      operation = journal.operation_id;
    }
  }
  operation ??= randomUUID();
  writeJsonAtomically(journalPath, { operation_id: operation, statement_sha256: sidecar.statement_sha256 });

  const bound = registryQuery({
    dbUrl,
    execFileSyncImpl,
    expression: `atum.app_registry_approval_bind(${textLiteral(operatorLabel)}, ${uuidLiteral(operation, "operation id")}, ${textLiteral(sidecar.statement)}, ${textLiteral(sidecar.signature)})`,
  });
  const after = readRegistryVersion({ dbUrl, versionId: parsed.statement.app_version_id, execFileSyncImpl });
  if (after.app.active_version_id !== pinBefore) {
    throw new Error("resign_pin_moved: the pin changed while the approval was bound");
  }
  return {
    operation_id: operation,
    approval_id: bound.approval_id,
    app_version_id: bound.app_version_id,
    generation: Number(bound.generation),
    supersedes: bound.supersedes ?? null,
    key_id: bound.key_id,
    statement_sha256: bound.statement_sha256,
    replayed: bound.replayed === true,
    active_version_id: after.app.active_version_id,
    pin_moved: false,
  };
}

function cmdResign(positionals, flags) {
  const usage = "app-promote resign [<plan.json>] --approval <sidecar> [--trust <file>] [--operation <uuid>] [--legacy-tuples <file>] [--operator-label <label>] [--db-url <url>]";
  const planPath = positionals[0] ? resolve(positionals[0]) : null;
  const sidecarPath = flagText(flags, "approval") ?? (planPath ? defaultApprovalPath(planPath) : null);
  if (!sidecarPath) throw new Error(`usage: ${usage}`);
  const result = resignApproval({
    dbUrl: databaseUrl(flags),
    sidecarPath,
    trust: loadTrustConfig({ path: flagText(flags, "trust") }).config,
    planPath,
    operationId: flagText(flags, "operation"),
    operatorLabel: operatorLabelFrom(flags),
    legacyTuplesPath: flagText(flags, "legacy-tuples"),
  });
  print({ ok: true, approval: result });
}

export async function probeBotWebhook(url, request = providerFetch) {
  const endpoint = new URL(url);
  if (endpoint.protocol !== "https:" || endpoint.username || endpoint.password || endpoint.hash
    || endpoint.hostname === "localhost" || isIP(endpoint.hostname.replace(/^\[|\]$/gu, ""))) {
    throw new Error("refused:webhook_probe_failed");
  }
  try {
    const response = await request(endpoint, {
      method: "POST", signal: AbortSignal.timeout(10_000), body: "{}",
      headers: { "content-type": "application/json", "X-Telegram-Bot-Api-Secret-Token": randomBytes(32).toString("base64url") },
    });
    await response.body?.cancel();
    if (response.status === 401 || response.status === 403) return;
  } catch { /* Never include the URL or response in a diagnostic. */ }
  throw new Error("refused:webhook_probe_failed");
}

export async function openBotApp({ dbUrl, slug, planPath, operationId = randomUUID(), operatorLabel = null, request }) {
  const app = readRegistryAppBySlug({ dbUrl, slug });
  if (!app) throw new Error("refused:app_missing");
  if (app.revoked) throw new Error("refused:app_revoked");
  const { plan, planSha256 } = readUnsignedPlan(planPath);
  assertPlanDigestEquality(plan);
  if (plan.kind !== "first" || plan.transport !== "bot_api" || app.id !== plan.app.id
      || app.active_version_id !== plan.successor.version_id) throw new Error("refused:open_plan_mismatch");
  const id = uuidLiteral(app.id);
  const existing = readOperationReceipt({ dbUrl, operationId });
  if (existing) {
    if (existing.kind !== "open" || existing.app_id !== app.id || existing.plan_sha256 !== planSha256) {
      throw new Error("refused:operation_conflict");
    }
    return existing;
  }
  const config = registryQuery({ dbUrl, readOnly: true, expression: `select jsonb_build_object(
    'epoch',api.config_epoch::text,'url',w.url,'paused',w.paused_at is not null,
    'allowed',lower(split_part(split_part(w.url,'://',2),'/',1))=any(atum_private.bot_api_webhook_allowed_hosts(api.app_id)),
    'recorded',exists(select from atum_private.app_promotion_records r where r.app_id=api.app_id and r.kind='receipt'
      and r.body->>'transition'='first_activate' and r.plan_sha256=${textLiteral(planSha256)}
      and r.body->'open'=${jsonLiteral(plan.open)}))
    from atum_private.bot_api_apps api left join atum_private.bot_api_webhooks w using(app_id)
    where api.app_id=${id}` });
  if (!config?.recorded) throw new Error("refused:open_plan_mismatch");
  if (!config.url || config.paused) throw new Error("refused:webhook_not_ready");
  if (!config.allowed) throw new Error("refused:webhook_host_not_permitted_by_target");
  await probeBotWebhook(config.url, request);
  return registryQuery({ dbUrl, expression: `atum_private.app_bot_open(${textLiteral(operatorLabel)},${id},
    ${uuidLiteral(operationId)},${textLiteral(planSha256)},${uuidLiteral(app.active_version_id)},${jsonLiteral(plan.open)},
    ${textLiteral(config.epoch)}::bigint,${textLiteral(config.url)})` });
}

function cmdClaimCredential([action, slug], flags) {
  const dbUrl = databaseUrl(flags);
  if (!slug || !["create", "revoke"].includes(action)) throw new Error("usage: claim-credential create|revoke <slug>");
  const app = readRegistryAppBySlug({ dbUrl, slug });
  if (!app) throw new Error("refused:app_missing");
  const bearer = action === "create" ? randomBytes(32).toString("base64url") : null;
  const id = bearer ? randomUUID() : requireFlag(flags, "credential-id", "claim-credential revoke <slug> --credential-id <uuid>");
  const result = registryQuery({ dbUrl, expression: `atum_private.app_claim_credential(
    ${textLiteral(operatorLabelFrom(flags))},${uuidLiteral(app.id)},${uuidLiteral(id)},${textLiteral(bearer && sha256Text(bearer))})` });
  print({ ok: true, ...result, ...(bearer ? { bearer } : {}) });
}

function cmdStop(verb, [target], flags) {
  const dbUrl = databaseUrl(flags);
  const operationId = flagText(flags, "operation") ?? randomUUID();
  const label = operatorLabelFrom(flags);
  const reason = verb === "withdraw" ? requireFlag(flags, "reason", "withdraw <approval_id> --reason <reason>")
    : flagText(flags, "reason") ?? `operator ${verb}`;
  const approvalId = verb === "withdraw" ? target : null;
  if (!target || (flags.repin && (flags.pause || !approvalId)) || (flags.pause && !approvalId)) {
    throw new Error("refused:invalid_stop");
  }
  const appId = approvalId ? registryQuery({ dbUrl, readOnly: true,
    expression: `select to_jsonb(app_id) from atum_private.app_registration_approvals where approval_id=${uuidLiteral(approvalId)}` })
    : readRegistryAppBySlug({ dbUrl, slug: target })?.id;
  if (!appId) throw new Error("refused:app_missing");
  const id = uuidLiteral(appId);
  if (flags.repin) {
    const { plan, planSha256 } = readUnsignedPlan(requireFlag(flags, "repin", "--repin <successor-plan.json>"));
    if (plan.kind !== "successor" || plan.app.id !== appId) throw new Error("refused:repin_plan_mismatch");
    if (readRegistryAppBySlug({ dbUrl, slug: plan.app.slug })?.revoked) throw new Error("refused:app_revoked");
    const prior = readOperationReceipt({ dbUrl, operationId });
    if (prior) {
      if (prior.kind !== "stop" || prior.app_id !== appId || prior.plan_sha256 !== planSha256
        || prior.body.withdrawal?.approval_id !== approvalId || prior.body.withdrawal.reason !== reason) {
        throw new Error("refused:operation_conflict");
      }
      return print({ ok: true, operation_id: operationId, receipt_id: prior.id });
    }
    const registry = resolveRegistryExecution({ dbUrl, plan, planSha256, transition: "rollback_repin",
      operationId, operatorLabel: label, trust: loadTrustConfig({ path: flagText(flags, "trust") }).config });
    const { result } = runBoundSql({ dbUrl, plan, planSha256, expectTransition: "rollback_repin", mode: "commit",
      registry: { ...registry, withdrawal: { approval_id: approvalId, reason } } });
    return print({ ok: true, operation_id: operationId, receipt_id: result.registry.receipt_id });
  }
  let accepted = null;
  if (verb === "revoke") {
    const count = registryQuery({ dbUrl, readOnly: true,
      expression: `select count(*) from atum.app_claim_lifecycle_outbox where app_id=${id} and delivered_at is null` });
    console.error(`Undelivered lifecycle envelopes: ${count}. Operation: ${operationId}`);
    if (flags.confirm !== target) throw new Error("refused:confirm_slug: type the slug after --confirm");
    const raw = flagText(flags, "accept-undelivered-lifecycle");
    if (!raw || !/^(0|[1-9][0-9]*)$/u.test(raw)) throw new Error("refused:undelivered_lifecycle: supply --accept-undelivered-lifecycle <n>");
    accepted = Number(raw);
  }
  const receipt = registryQuery({ dbUrl, expression: `atum_private.app_bot_stop(${textLiteral(label)},${id},
    ${uuidLiteral(operationId)},${textLiteral(verb)},${uuidLiteral(approvalId)},${flags.pause === true},
    ${textLiteral(reason)},${textLiteral(flagText(flags, "confirm"))},${integerLiteral(accepted, "undelivered")})` });
  print({ ok: true, operation_id: operationId, receipt });
}

function reviewedIcon(bytes, documentText) {
  const sha256 = sha256Text(bytes);
  if (bytes.byteLength < 24 || bytes.byteLength > APP_ICON_LIMITS.bytes || bytes.subarray(0, 8).toString("hex") !== "89504e470d0a1a0a"
    || bytes.readUInt32BE(16) !== bytes.readUInt32BE(20) || ![APP_ICON_LIMITS.side, ...APP_ICON_LIMITS.fallbackSides].includes(bytes.readUInt32BE(16))
    || iconDigestOfDocument(documentText) !== sha256) {
    throw new Error("refused:icon_digest_mismatch: the staged icon is not the square PNG the stored document names");
  }
  return { sha256, mime: "image/png", bytes: bytes.byteLength, width: bytes.readUInt32BE(16), height: bytes.readUInt32BE(20) };
}

export function requirePublishedIcon({ dbUrl, entry }) {
  const digest = LOOK_ASSET_PATH_RE.exec(entry.specialist.avatarSrc ?? "")?.[1];
  if (!digest) return;
  const assets = registryQuery({ dbUrl, readOnly: true, expression: `atum.look_assets_exist(array['${digest}']::text[])` });
  if (!assets.some((asset) => asset.sha256 === digest && asset.mime === "image/png"
    && asset.bytes > 0 && asset.bytes <= APP_ICON_LIMITS.bytes
    && asset.approvals.some((approval) => approval.publisher_kind === "app" && approval.app_id === entry.appId))) {
    throw new Error("refused:icon_not_published: publish the reviewed icon for this app before promotion");
  }
}

/**
 * Publication: the reviewed PNG goes to the public store and `app_icon_approve` records
 * the asset and its publisher approval together. `upload` is the storage write; the
 * command line builds it from the Shell's Supabase configuration.
 */
export async function publishIcon({ dbUrl, appId, slug, sidecarPath, trust, iconFile, operationId = randomUUID(), operatorLabel = null, upload, store }) {
  const sidecar = readSidecar(sidecarPath);
  const statement = JSON.parse(sidecar.statement);
  if (!sidecar.plan_sha256 || statement.app_id !== appId || statement.slug !== slug) {
    throw new Error("refused:icon_approval_mismatch: supply the signed plan approval for this app");
  }
  verifyApprovalLocally({ ...sidecar, trust, expected: approvalStatementTuple(statement) });
  if (statement.origin === "submission") {
    verifySubmissionSidecar(sidecar, trust);
    store ??= quarantine();
  }
  const rehearsed = readPromotionRecords({ dbUrl, appId }).some((record) => record.kind === "rehearsal"
    && record.plan_sha256 === sidecar.plan_sha256 && record.body.signed === true
    && record.body.statement_sha256 === sidecar.statement_sha256 && INSERT_TRANSITIONS.has(record.body.transition));
  if (!rehearsed) throw new Error("refused:icon_rehearsal_required: rehearse this signed plan before publishing");
  const stored = readRegistryDocument({ dbUrl, digest: statement.manifest_digest });
  if (stored?.app_id !== appId || sha256Text(stored.document) !== statement.manifest_digest) {
    throw new Error("refused:icon_approval_mismatch: the signed document is missing or differs");
  }
  if (statement.origin !== "submission" && !iconFile) throw new Error("refused:icon_required");
  const source = statement.origin === "submission"
    ? await store.get(renditionKey(appId, iconDigestOfDocument(stored.document)))
    : readFileSync(resolve(iconFile));
  if (!source) throw new Error("refused:quarantine_object_missing");
  const bytes = Buffer.from(source);
  const asset = reviewedIcon(bytes, stored.document);
  const { sha256 } = asset;
  const operation = uuidLiteral(operationId, "operation id");
  await upload({ sha256, bytes, mime: "image/png" });
  const approved = registryQuery({
    dbUrl,
    authority: true,
    expression: `atum.app_icon_approve(${textLiteral(operatorLabel)}, ${operation}, ${uuidLiteral(appId, "app id")}, ${jsonLiteral(asset)})`,
  });
  const present = registryQuery({
    dbUrl,
    readOnly: true,
    expression: `atum.look_assets_exist(array['${sha256}']::text[])`,
  });
  const look = statement.origin === "submission" && sidecar.review_record.look
    ? await publishSubmissionLook({ dbUrl, store, upload, sidecar, label: operatorLabel, entry: JSON.parse(stored.document) }) : null;
  return { operation_id: operationId, asset, approved, look_assets_exist: present, ...(look && { look }) };
}

function supabaseStorageUpload({ supabaseUrl, serviceKey, fetchImpl = fetch }) {
  return async ({ sha256, bytes, mime }) => {
    const base = supabaseUrl.replace(/\/+$/u, "");
    const headers = { Authorization: `Bearer ${serviceKey}`, apikey: serviceKey };
    const response = await fetchImpl(`${base}/storage/v1/object/${LOOK_ASSET_BUCKET}/${sha256}`, {
      method: "POST",
      redirect: "error",
      headers: { ...headers, "Content-Type": mime, "Cache-Control": "31536000", "x-upsert": "false" },
      body: bytes,
    });
    if (response.ok) return;
    // Content addressed: an existing object is fine only when it is these exact bytes.
    const existing = await fetchImpl(`${base}/storage/v1/object/${LOOK_ASSET_BUCKET}/${sha256}`, { headers, redirect: "error" });
    const stored = existing.ok ? Buffer.from(await existing.arrayBuffer()) : null;
    if (!stored || createHash("sha256").update(stored).digest("hex") !== sha256) {
      throw new Error("look_asset_store_failed: the icon could not be stored in the public look store");
    }
  };
}

async function cmdPublishAssets(positionals, flags) {
  const usage = "app-promote publish-assets <slug> --app-id <uuid> [--icon-file <operator png>] --approval <sidecar> [--trust <file>] [--operation <uuid>] [--operator-label <label>] [--db-url <url>] (needs NEXT_PUBLIC_SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY)";
  if (!positionals[0]) throw new Error(`usage: ${usage}`);
  if (flagText(flags, "look")) {
    throw new Error("publish_look_unsupported: submission looks come from the signed sidecar, operator looks use apply --look");
  }
  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const serviceKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!supabaseUrl || !serviceKey) {
    throw new Error("publish_assets_config_missing: publication needs the Shell's Supabase configuration in the environment");
  }
  const result = await publishIcon({
    slug: positionals[0],
    sidecarPath: requireFlag(flags, "approval", usage),
    trust: loadTrustConfig({ path: flagText(flags, "trust") }).config,
    dbUrl: databaseUrl(flags),
    appId: requireFlag(flags, "app-id", usage),
    iconFile: flagText(flags, "icon-file"),
    ...(flagText(flags, "operation") ? { operationId: flags.operation } : {}),
    operatorLabel: operatorLabelFrom(flags),
    upload: supabaseStorageUpload({ supabaseUrl, serviceKey }),
  });
  print({ ok: true, slug: positionals[0], icon: result });
}

/**
 * `keys generate`: the private key goes only to the file the operator names, created
 * exclusively with mode 0600 and never inside this repository. Only the public key and
 * the key id are returned.
 */
export function generateSigningKey({ keyId, outPath }) {
  if (!KEY_ID_RE.test(String(keyId))) throw new Error("registry_invalid_argument: --key-id must match [A-Za-z0-9._-]{1,64}");
  if (!outPath) throw new Error("keys_output_required: --out <file> names where the private key is written");
  const destination = resolve(outPath);
  const parent = dirname(destination);
  if (!existsSync(parent)) throw new Error("keys_output_invalid: the output directory does not exist");
  const realParent = realpathSync.native(parent);
  const realRepo = realpathSync.native(REPO_ROOT);
  if (realParent === realRepo || realParent.startsWith(`${realRepo}${sep}`)) {
    throw new Error("refused:keys_output_in_repository: a private key is never written inside the repository");
  }
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  let descriptor;
  try {
    descriptor = openSync(
      join(realParent, basename(destination)),
      fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL | fsConstants.O_NOFOLLOW,
      0o600,
    );
  } catch (error) {
    if (error?.code === "EEXIST") throw new Error("refused:keys_output_exists: refusing to overwrite an existing file");
    throw new Error(`keys_output_invalid: cannot create the private key file (${String(error?.code ?? "error")})`);
  }
  try {
    fchmodSync(descriptor, 0o600);
    writeFileSync(descriptor, privateKey.export({ type: "pkcs8", format: "pem" }));
    fsyncSync(descriptor);
  } finally {
    closeSync(descriptor);
  }
  return { key_id: keyId, public_key: publicKeyText(publicKey), state: "signing" };
}

/**
 * `keys audit`: every live and rollback tuple by the key that signed its current
 * approval. `retiring` names a key about to be removed; the audit fails while any
 * unwithdrawn current approval still depends on it.
 */
export function auditSigningKeys({ dbUrl, retiring = null, execFileSyncImpl = undefined }) {
  const tuples = readRegistryTuples({ dbUrl, scope: "tuples", execFileSyncImpl }).map((entry) => ({
    slug: entry.app.slug,
    app_id: entry.app.id,
    app_version_id: entry.version.id,
    role: entry.live ? "live" : "rollback",
    key_id: isObject(entry.approval) ? entry.approval.key_id : null,
    approval_id: isObject(entry.approval) ? entry.approval.approval_id : null,
    generation: isObject(entry.approval) ? Number(entry.approval.generation) : null,
    withdrawn: isObject(entry.approval) ? Boolean(entry.approval.withdrawal) : null,
  }));
  const byKey = Object.create(null);
  for (const tuple of tuples) {
    (byKey[tuple.key_id ?? "(no approval)"] ??= []).push(tuple);
  }
  const blocking = retiring === null ? [] : tuples.filter((tuple) => tuple.key_id === retiring && tuple.withdrawn === false);
  return { tuples: tuples.length, by_key: byKey, retiring, blocking, removable: retiring === null ? null : blocking.length === 0 };
}

function cmdKeys(positionals, flags) {
  const usage = "app-promote keys generate --key-id <id> --out <private key file> | keys audit [--retiring <key_id>] [--db-url <url>]";
  if (positionals[0] === "generate") {
    print({ ok: true, key: generateSigningKey({ keyId: requireFlag(flags, "key-id", usage), outPath: requireFlag(flags, "out", usage) }) });
    return;
  }
  if (positionals[0] === "audit") {
    const audit = auditSigningKeys({ dbUrl: databaseUrl(flags), retiring: flagText(flags, "retiring") });
    print({ ok: audit.removable !== false, audit });
    if (audit.removable === false) process.exitCode = 1;
    return;
  }
  throw new Error(`usage: ${usage}`);
}

/** The complete live tuples of one project, as an `atum.app-registry-legacy/1` file. */
export function buildLegacyTuples({ dbUrl, project, notAfter, execFileSyncImpl = undefined }) {
  const tuples = readRegistryTuples({ dbUrl, scope: "live", execFileSyncImpl }).map(tupleFromVersionRead);
  const allowlist = { profile: APP_REGISTRY_LEGACY_PROFILE, not_after: notAfter, tuples: { [project]: tuples } };
  const parsed = AppRegistryLegacyAllowlistSchema.safeParse(allowlist);
  if (!parsed.success) {
    throw new Error(`legacy_tuples_invalid: ${parsed.error.issues.map((issue) => `${issue.path.join(".")}: ${issue.message}`).join("; ")}`);
  }
  return parsed.data;
}

/** A reviewed file against the live readback: every difference, tuple by tuple. */
export function checkLegacyTuples({ dbUrl, project, path, execFileSyncImpl = undefined }) {
  const reviewed = legacyTuplesFor(path, project);
  const live = readRegistryTuples({ dbUrl, scope: "live", execFileSyncImpl }).map(tupleFromVersionRead);
  const differences = [];
  for (const tuple of live) {
    const listed = reviewed.find((candidate) => candidate.app_version_id === tuple.app_version_id);
    if (!listed) differences.push({ slug: tuple.slug, app_version_id: tuple.app_version_id, difference: "not_listed" });
    else {
      const key = appRegistryTupleDifference(listed, tuple);
      if (key) differences.push({ slug: tuple.slug, app_version_id: tuple.app_version_id, difference: key });
    }
  }
  for (const tuple of reviewed) {
    if (!live.some((candidate) => candidate.app_version_id === tuple.app_version_id)) {
      differences.push({ slug: tuple.slug, app_version_id: tuple.app_version_id, difference: "not_live" });
    }
  }
  return { project, live: live.length, reviewed: reviewed.length, differences };
}

function cmdLegacyTuples(positionals, flags) {
  const usage = "app-promote legacy-tuples --project <name> (--not-after <YYYY-MM-DDTHH:MM:SSZ> [--out <file>] | --check <file>) [--db-url <url>]";
  const project = requireFlag(flags, "project", usage);
  const dbUrl = databaseUrl(flags);
  if (flagText(flags, "check")) {
    const result = checkLegacyTuples({ dbUrl, project, path: flags.check });
    print({ ok: result.differences.length === 0, ...result });
    if (result.differences.length > 0) process.exitCode = 1;
    return;
  }
  const allowlist = buildLegacyTuples({ dbUrl, project, notAfter: requireFlag(flags, "not-after", usage) });
  if (flagText(flags, "out")) {
    writeJsonAtomically(resolve(flags.out), allowlist, 0o644);
    print({ ok: true, out: resolve(flags.out), project, tuples: allowlist.tuples[project].length });
    return;
  }
  print(allowlist);
}

async function cmdModeCheck(positionals, flags, defaults) {
  const target = flagText(flags, "target") ?? "enforce";
  if (!["off", "shadow", "enforce"].includes(target)) throw new Error("registry_invalid_argument: --target must be off, shadow or enforce");
  const readiness = await fetchRegistryReadiness({
    url: readinessUrlFor({ url: flagText(flags, "readiness-url"), shellDomain: flagText(flags, "shell-domain") ?? defaults.shellDomain }),
    authValue: process.env[flagText(flags, "readiness-auth-env") ?? "ATUM_REGISTRY_READINESS_AUTH"] ?? null,
    authHeader: flagText(flags, "readiness-auth-header") ?? "cookie",
  });
  const trust = flagText(flags, "trust") || process.env.ATUM_APP_REGISTRY_TRUST ? loadTrustConfig({ path: flagText(flags, "trust") }) : null;
  const issues = readinessIssues(readiness, {
    mode: target,
    ...(flagText(flags, "key-id") ? { keyId: flags["key-id"] } : {}),
    ...(flagText(flags, "environment") ?? trust?.config.environment
      ? { environment: flagText(flags, "environment") ?? trust.config.environment } : {}),
    ...(flagText(flags, "project") ?? trust?.config.project ? { project: flagText(flags, "project") ?? trust.config.project } : {}),
    ...(flagText(flags, "trust-generation") ?? trust?.generation
      ? { trustGeneration: flagText(flags, "trust-generation") ?? trust.generation } : {}),
  });
  // `off` serves only what the bundle covers: name every pinned version it would stop serving.
  let unbundled = null;
  const dbUrl = flagText(flags, "db-url") ?? process.env.DATABASE_URL ?? null;
  if (target === "off" && dbUrl) {
    const bundled = new Set(Object.keys(documentsFromRegistrationFiles([defaults.registrationsPath])));
    unbundled = readRegistryTuples({ dbUrl, scope: "live" })
      .filter((entry) => !bundled.has(entry.version.manifest_digest))
      .map((entry) => ({ slug: entry.app.slug, app_version_id: entry.version.id, manifest_digest: entry.version.manifest_digest }));
    if (unbundled.length > 0) issues.push(`unbundled: ${unbundled.length} pinned version(s) have no bundled entry`);
  }
  print({ ok: issues.length === 0, target, readiness, issues, ...(unbundled ? { unbundled } : {}) });
  if (issues.length > 0) process.exitCode = 1;
}

/**
 * Dispatches the registry subcommands. `defaults` carries what `app-promote.mjs` owns:
 * the bundled registrations path, the Shell domain and the sibling-path rule.
 */
export async function runRegistryCli(subcommand, positionals, flags, defaults) {
  switch (subcommand) {
    case "reserve":
      return cmdReserve(positionals, flags);
    case "document":
      return cmdDocument(positionals, flags, defaults);
    case "stage":
    case "attest-bundle":
    case "attest-evidence":
      if (subcommand === "stage" && !flags.submission) return cmdStage(positionals, flags, defaults);
      if (subcommand === "attest-evidence" && positionals[0] !== "ingest") throw new Error("expected attest-evidence ingest");
      requireFlag(flags, "submission", subcommand);
      return print({ ok: true, ...await submissionCommand({ command: subcommand, flags, dbUrl: databaseUrl(flags),
        label: operatorLabelFrom(flags), bundledRegistrationsPath: defaults.registrationsPath }) });
    case "evidence":
      return cmdEvidence(positionals, flags);
    case "sign":
      return cmdSign(positionals, flags, defaults);
    case "publish-assets":
      return cmdPublishAssets(positionals, flags);
    case "resign":
      return cmdResign(positionals, flags);
    case "open":
      return print({ ok: true, receipt: await openBotApp({ dbUrl: databaseUrl(flags), slug: positionals[0],
        planPath: requireFlag(flags, "plan", "open <slug> --plan <first-plan.json>"),
        operationId: flagText(flags, "operation") ?? randomUUID(), operatorLabel: operatorLabelFrom(flags) }) });
    case "claim-credential":
      return cmdClaimCredential(positionals, flags);
    case "pause":
    case "resume":
    case "revoke":
    case "withdraw":
      return cmdStop(subcommand, positionals, flags);
    case "keys":
      return cmdKeys(positionals, flags);
    case "legacy-tuples":
      return cmdLegacyTuples(positionals, flags);
    case "mode-check":
      return cmdModeCheck(positionals, flags, defaults);
    default:
      throw new Error(`unknown registry subcommand "${subcommand}"`);
  }
}
