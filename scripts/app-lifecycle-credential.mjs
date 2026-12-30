/**
 * Lifecycle credential creation & retention-checked revocation for `app-promote`
 * (Wave B · Slice B8, Plan Revision 3a §2.9).
 *
 * Subcommands:
 *   app-promote lifecycle-credential create <slug>   [--db-url <url>] [--env <env>] [--region <region>] [--kms-key-id <id>] [--expires-at <iso>] [--operator-label <label>] [--json]
 *   app-promote lifecycle-credential revoke <credId> [--db-url <url>] [--env <env>] [--region <region>] [--operator-label <label>] [--json]
 *
 * Security invariants:
 *   - Raw bearer is 32 cryptographically random bytes (base64url) and NEVER enters
 *     argv, repo files, stderr, or error messages. It is written to SSM via a mode-0600
 *     temp file inside a mode-0700 directory (removed in `finally`) and printed ONCE
 *     to stdout for the developer.
 *   - DB insert failure rolls back the newly written SSM parameter cleanly.
 *   - Revoke runs a three-way retention check under lock (`atum.apps FOR UPDATE`) and
 *     refuses with `refused:credential_still_required` (including all three counts)
 *     without modifying DB or SSM if any count > 0.
 *   - `authenticated_actor` is always captured from Postgres `session_user`, never
 *     from caller input (§2.15).
 */

import { createHash, randomBytes, randomUUID } from "node:crypto";
import { execFileSync } from "node:child_process";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const SLUG_RE = /^[a-z0-9][a-z0-9-]{1,62}$/u;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;
const SSM_ENV_RE = /^[a-z][a-z0-9-]{0,31}$/u;
const AWS_REGION_RE = /^[a-z]{2}(?:-[a-z]+)+-\d+$/u;
const OPERATOR_LABEL_RE = /^[A-Za-z0-9._@:+-]{1,128}$/u;
const KMS_KEY_ID_RE = /^(?:arn:aws[a-z-]*:kms:[a-z]{2}(?:-[a-z]+)+-\d+:\d{12}:(?:key\/[0-9a-f-]{36}|alias\/[A-Za-z0-9/_-]+)|alias\/[A-Za-z0-9/_-]+|[0-9a-f-]{36})$/u;
const PARAMETER_NAME_RE = /^\/atum\/[a-z][a-z0-9-]{0,31}\/app-lifecycle\/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;

export const DEFAULT_LIFECYCLE_SSM_ENV = "prod";
export const DEFAULT_LIFECYCLE_SSM_REGION = "ap-southeast-1";

export function sha256Hex(value) {
  return createHash("sha256").update(value).digest("hex");
}

export function buildLifecycleSsmParameterName(environment, credentialId) {
  if (typeof environment !== "string" || !SSM_ENV_RE.test(environment)) {
    throw new Error(`invalid_ssm_environment: "${String(environment)}" (must match ^[a-z][a-z0-9-]{0,31}$)`);
  }
  if (typeof credentialId !== "string" || !UUID_RE.test(credentialId)) {
    throw new Error(`invalid_credential_id: "${String(credentialId)}" (expected UUID)`);
  }
  return `/atum/${environment}/app-lifecycle/${credentialId.toLowerCase()}`;
}

function validateRegion(region) {
  if (typeof region !== "string" || !AWS_REGION_RE.test(region)) {
    throw new Error(`invalid_aws_region: "${String(region)}"`);
  }
  return region;
}

function validateOperatorLabel(operatorLabel) {
  if (operatorLabel === undefined || operatorLabel === null || operatorLabel === "") {
    return "";
  }
  if (typeof operatorLabel !== "string" || !OPERATOR_LABEL_RE.test(operatorLabel)) {
    throw new Error(`invalid_operator_label: must match ${OPERATOR_LABEL_RE.source}`);
  }
  return operatorLabel;
}

function validateExpiresAt(expiresAt) {
  if (expiresAt === undefined || expiresAt === null || expiresAt === "") {
    return "";
  }
  if (typeof expiresAt !== "string" || Number.isNaN(Date.parse(expiresAt))) {
    throw new Error(`invalid_expires_at: "${String(expiresAt)}" must be a valid ISO-8601 timestamp`);
  }
  return new Date(expiresAt).toISOString();
}

function validateKmsKeyId(kmsKeyId) {
  if (kmsKeyId === undefined || kmsKeyId === null || kmsKeyId === "") {
    return undefined;
  }
  if (typeof kmsKeyId !== "string" || !KMS_KEY_ID_RE.test(kmsKeyId)) {
    throw new Error("invalid_kms_key_id: expected KMS key ID, alias, or full KMS ARN");
  }
  return kmsKeyId;
}

function scrubError(error, sanitizeSecretText, extraSecrets = []) {
  const raw = error instanceof Error ? error.message : String(error ?? "");
  const stderr = error && typeof error === "object" && "stderr" in error && error.stderr
    ? String(error.stderr).trim()
    : "";
  const combined = stderr ? `${raw}: ${stderr}` : raw;
  const redacted = extraSecrets.reduce((text, secret) => text.replaceAll(secret, "<redacted>"), combined);
  return sanitizeSecretText ? sanitizeSecretText(redacted, extraSecrets) : redacted;
}

/**
 * AWS CLI-backed SSM Parameter Store client.
 * Writes `put-parameter` payloads via a mode-0600 file inside a mode-0700 temp
 * directory (removed in `finally`) so the secret NEVER enters process argv.
 */
export function createAwsCliSsmClient({
  region = DEFAULT_LIFECYCLE_SSM_REGION,
  execFileSyncImpl = execFileSync,
  sanitizeSecretText,
} = {}) {
  const validRegion = validateRegion(region);
  return {
    async putParameter({ name, value, kmsKeyId }) {
      if (typeof name !== "string" || !PARAMETER_NAME_RE.test(name)) {
        throw new Error("invalid_ssm_parameter_name");
      }
      if (typeof value !== "string" || value.length < 16) {
        throw new Error("invalid_ssm_parameter_value");
      }
      const validKeyId = validateKmsKeyId(kmsKeyId);
      const payload = {
        Name: name,
        Value: value,
        Type: "SecureString",
        Overwrite: false,
        ...(validKeyId ? { KeyId: validKeyId } : {}),
      };
      let tmpDir = null;
      try {
        tmpDir = mkdtempSync(join(tmpdir(), "atum-ssm-put-"));
        chmodSync(tmpDir, 0o700);
        const inputPath = join(tmpDir, "put-parameter.json");
        writeFileSync(inputPath, JSON.stringify(payload), { encoding: "utf8", mode: 0o600 });
        chmodSync(inputPath, 0o600);
        execFileSyncImpl(
          "aws",
          [
            "ssm",
            "put-parameter",
            "--region",
            validRegion,
            "--cli-input-json",
            `file://${inputPath}`,
            "--output",
            "json",
          ],
          { encoding: "utf8", stdio: ["pipe", "pipe", "pipe"] },
        );
      } catch {
        // AWS CLI diagnostics may include the serialized input.
        throw new Error(`ssm_put_parameter_failed: ${name}`);
      } finally {
        if (tmpDir) rmSync(tmpDir, { recursive: true, force: true });
      }
    },

    async deleteParameter({ name }) {
      if (typeof name !== "string" || !PARAMETER_NAME_RE.test(name)) {
        throw new Error("invalid_ssm_parameter_name");
      }
      try {
        execFileSyncImpl(
          "aws",
          [
            "ssm",
            "delete-parameter",
            "--region",
            validRegion,
            "--name",
            name,
            "--output",
            "json",
          ],
          { encoding: "utf8", stdio: ["pipe", "pipe", "pipe"] },
        );
        return { deleted: true, alreadyAbsent: false };
      } catch (error) {
        const detail = scrubError(error, sanitizeSecretText);
        if (detail.includes("ParameterNotFound")) {
          return { deleted: false, alreadyAbsent: true };
        }
        throw new Error(`ssm_delete_parameter_failed: ${detail}`);
      }
    },
  };
}

export function buildLifecycleCredentialCreateSql() {
  return `BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

SET LOCAL app_lifecycle.slug = :'slug';
SET LOCAL app_lifecycle.credential_id = :'credential_id';
SET LOCAL app_lifecycle.secret_hash = :'secret_hash';
SET LOCAL app_lifecycle.expires_at = :'expires_at';
SET LOCAL app_lifecycle.operator_label = :'operator_label';

DO $lifecycle_cred_create$
DECLARE
  v_slug text := current_setting('app_lifecycle.slug', false);
  v_cred_id uuid := current_setting('app_lifecycle.credential_id', false)::uuid;
  v_secret_hash text := current_setting('app_lifecycle.secret_hash', false);
  v_expires_raw text := nullif(current_setting('app_lifecycle.expires_at', false), '');
  v_operator_label text := nullif(current_setting('app_lifecycle.operator_label', false), '');
  v_expires_at timestamptz := CASE WHEN v_expires_raw IS NOT NULL THEN v_expires_raw::timestamptz ELSE NULL END;
  v_app atum.apps%rowtype;
  v_cred atum.app_service_credentials%rowtype;
  v_actor text := session_user;
BEGIN
  SELECT * INTO v_app FROM atum.apps WHERE slug = v_slug FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'refused:app_missing: app slug % not found', v_slug;
  END IF;

  INSERT INTO atum.app_service_credentials (
    id, app_id, direction, secret_hash, scopes, not_before, expires_at
  ) VALUES (
    v_cred_id, v_app.id, 'platform_to_app', v_secret_hash,
    ARRAY['lifecycle.deliver']::text[], now(), v_expires_at
  )
  RETURNING * INTO v_cred;

  -- Annotate the audit event emitted by the existing 0025 trigger in this transaction.
  UPDATE atum.app_trust_events
  SET details = details || jsonb_build_object('authenticated_actor', v_actor, 'operator_label', v_operator_label)
  WHERE credential_id = v_cred_id AND event_type IN ('credential_provisioned', 'credential_rotated');

  PERFORM set_config(
    'app_lifecycle.result',
    jsonb_build_object(
      'credential_id', v_cred.id,
      'app_id', v_app.id,
      'app_slug', v_app.slug,
      'direction', v_cred.direction,
      'scopes', to_jsonb(v_cred.scopes),
      'secret_hash', v_cred.secret_hash,
      'not_before', v_cred.not_before,
      'expires_at', v_cred.expires_at,
      'created_at', v_cred.created_at,
      'authenticated_actor', v_actor,
      'operator_label', v_operator_label
    )::text,
    true
  );
END
$lifecycle_cred_create$;

SELECT current_setting('app_lifecycle.result', false);
COMMIT;
`;
}

export function buildLifecycleCredentialRevokeSql() {
  return `BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

SET LOCAL app_lifecycle.credential_id = :'credential_id';
SET LOCAL app_lifecycle.operator_label = :'operator_label';

DO $lifecycle_cred_revoke$
DECLARE
  v_cred_id uuid := current_setting('app_lifecycle.credential_id', false)::uuid;
  v_operator_label text := nullif(current_setting('app_lifecycle.operator_label', false), '');
  v_cred atum.app_service_credentials%rowtype;
  v_app atum.apps%rowtype;
  v_links_count integer := 0;
  v_envelopes_count integer := 0;
  v_rollback_targets_count integer := 0;
  v_already_revoked boolean := false;
  v_revoked_at timestamptz;
  v_actor text := session_user;
BEGIN
  SELECT * INTO v_cred FROM atum.app_service_credentials WHERE id = v_cred_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'refused:credential_not_found: credential % not found', v_cred_id;
  END IF;

  -- Lock app row first (matching app-promote-body.sql lock order), then credential row.
  SELECT * INTO v_app FROM atum.apps WHERE id = v_cred.app_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'refused:app_missing: app id % not found', v_cred.app_id;
  END IF;
  SELECT * INTO v_cred FROM atum.app_service_credentials WHERE id = v_cred_id FOR UPDATE;
  IF NOT FOUND OR v_cred.app_id IS DISTINCT FROM v_app.id THEN
    RAISE EXCEPTION 'refused:credential_not_found: credential % not found', v_cred_id;
  END IF;
  IF v_cred.direction IS DISTINCT FROM 'platform_to_app'
     OR v_cred.scopes IS DISTINCT FROM ARRAY['lifecycle.deliver']::text[] THEN
    RAISE EXCEPTION 'refused:not_lifecycle_credential: credential % is not dedicated to lifecycle delivery', v_cred_id;
  END IF;

  -- 1. Any active or provisional account link whose establishing version uses this credential.
  SELECT count(*)::integer INTO v_links_count
  FROM atum.app_account_links l
  WHERE l.app_id = v_app.id
    AND l.authority_state IN ('active', 'provisional')
    AND (
      l.established_app_version_id IN (
        SELECT e.app_version_id
        FROM atum.app_lifecycle_endpoints e
        WHERE e.app_id = v_app.id AND e.credential_id = v_cred_id
      )
      OR (
        l.authority_state = 'provisional'
        AND l.established_app_version_id IS NULL
        AND v_app.active_version_id IN (
          SELECT e.app_version_id
          FROM atum.app_lifecycle_endpoints e
          WHERE e.app_id = v_app.id AND e.credential_id = v_cred_id
        )
      )
    );

  -- 2. Any undelivered or requeueable lifecycle envelope for this version/credential.
  SELECT count(*)::integer INTO v_envelopes_count
  FROM atum.app_claim_lifecycle_outbox o
  JOIN atum.app_lifecycle_endpoints e
    ON e.app_id = o.app_id
   AND e.app_version_id = o.app_version_id
  WHERE o.app_id = v_app.id
    AND e.credential_id = v_cred_id
    AND o.delivered_at IS NULL
    AND (
      o.dead_lettered_at IS NULL
      OR o.last_error_code = 'payload_schema_invalid'
    );

  -- 3. Any active version or rollback target that uses this credential.
  SELECT count(*)::integer INTO v_rollback_targets_count
  FROM atum.app_lifecycle_endpoints e
  JOIN atum.app_versions v
    ON v.id = e.app_version_id
   AND v.app_id = e.app_id
  WHERE e.app_id = v_app.id
    AND e.credential_id = v_cred_id
    AND (
      v.id = v_app.active_version_id
      OR v.status IN ('draft', 'approved')
    );

  IF v_links_count > 0 OR v_envelopes_count > 0 OR v_rollback_targets_count > 0 THEN
    RAISE EXCEPTION 'refused:credential_still_required: credential % still required (active_or_provisional_links=%, undelivered_or_requeueable_envelopes=%, rollback_targets=%)',
      v_cred_id, v_links_count, v_envelopes_count, v_rollback_targets_count;
  END IF;

  IF v_cred.revoked_at IS NOT NULL THEN
    v_already_revoked := true;
    v_revoked_at := v_cred.revoked_at;
  ELSE
    UPDATE atum.app_service_credentials
    SET revoked_at = now() -- 0055/0079 reject timestamps later than transaction start
    WHERE id = v_cred_id
    RETURNING revoked_at INTO v_revoked_at;

    UPDATE atum.app_trust_events
    SET details = details || jsonb_build_object('authenticated_actor', v_actor, 'operator_label', v_operator_label)
    WHERE credential_id = v_cred_id AND event_type = 'credential_revoked';

    UPDATE atum.app_lifecycle_endpoints
    SET enabled = false
    WHERE app_id = v_app.id AND credential_id = v_cred_id AND enabled;
  END IF;

  PERFORM set_config(
    'app_lifecycle.result',
    jsonb_build_object(
      'status', 'revoked',
      'credential_id', v_cred.id,
      'app_id', v_app.id,
      'app_slug', v_app.slug,
      'revoked_at', v_revoked_at,
      'already_revoked', v_already_revoked,
      'retention_counts', jsonb_build_object(
        'active_or_provisional_links', v_links_count,
        'undelivered_or_requeueable_envelopes', v_envelopes_count,
        'rollback_targets', v_rollback_targets_count
      ),
      'authenticated_actor', v_actor,
      'operator_label', v_operator_label
    )::text,
    true
  );
END
$lifecycle_cred_revoke$;

SELECT current_setting('app_lifecycle.result', false);
COMMIT;
`;
}

function parseJsonLine(stdout, label) {
  const lines = String(stdout ?? "")
    .split(/\r?\n/u)
    .map((line) => line.trim())
    .filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    try {
      const parsed = JSON.parse(lines[i]);
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        return parsed;
      }
    } catch {
      // Try earlier line.
    }
  }
  throw new Error(`${label}: expected JSON object from Postgres`);
}

/**
 * Generates a 32-byte random bearer, stores it as a SecureString in SSM at
 * `/atum/<environment>/app-lifecycle/<credential_id>`, and inserts its SHA-256
 * hash row into `atum.app_service_credentials` (`platform_to_app`, `lifecycle.deliver`).
 * Rolls back the SSM parameter automatically if the database insert fails.
 */
export async function createLifecycleCredential({
  slug,
  dbUrl,
  environment = DEFAULT_LIFECYCLE_SSM_ENV,
  region = DEFAULT_LIFECYCLE_SSM_REGION,
  kmsKeyId,
  expiresAt,
  operatorLabel,
  runPsqlImpl,
  ssmClient,
  sanitizeSecretText,
  randomBytesImpl = randomBytes,
  randomUuidImpl = randomUUID,
}) {
  if (typeof slug !== "string" || !SLUG_RE.test(slug)) {
    throw new Error(`invalid_slug: "${String(slug)}" (must match ${SLUG_RE.source})`);
  }
  if (typeof dbUrl !== "string" || !dbUrl.trim()) {
    throw new Error("missing_db_url: pass --db-url <url> or set DATABASE_URL");
  }
  if (typeof runPsqlImpl !== "function") {
    throw new Error("missing_run_psql_impl");
  }

  const validRegion = validateRegion(region);
  const validOperatorLabel = validateOperatorLabel(operatorLabel);
  const validExpiresAt = validateExpiresAt(expiresAt);
  const validKmsKeyId = validateKmsKeyId(kmsKeyId);

  const credentialId = String(randomUuidImpl()).toLowerCase();
  const parameterName = buildLifecycleSsmParameterName(environment, credentialId);

  const rawBytes = randomBytesImpl(32);
  if (!Buffer.isBuffer(rawBytes) || rawBytes.byteLength !== 32) {
    throw new Error("invalid_random_bytes: expected exactly 32 random bytes");
  }
  const bearer = rawBytes.toString("base64url");
  const secretHash = sha256Hex(bearer);

  const ssm = ssmClient ?? createAwsCliSsmClient({ region: validRegion, sanitizeSecretText });

  await ssm.putParameter({
    name: parameterName,
    value: bearer,
    kmsKeyId: validKmsKeyId,
  });

  let stdout;
  try {
    stdout = runPsqlImpl({
      dbUrl,
      args: [
        "-X",
        "-q",
        "-A",
        "-t",
        "-v",
        "ON_ERROR_STOP=1",
        "-v",
        `slug=${slug}`,
        "-v",
        `credential_id=${credentialId}`,
        "-v",
        `secret_hash=${secretHash}`,
        "-v",
        `expires_at=${validExpiresAt}`,
        "-v",
        `operator_label=${validOperatorLabel}`,
      ],
      input: buildLifecycleCredentialCreateSql(),
    });
  } catch (dbError) {
    // psql with ON_ERROR_STOP exits 3 for SQL errors. On connection loss
    // the insert may have committed, so preserve its only copy for recovery.
    if (dbError && Object.hasOwn(dbError, "psqlStatus") && dbError.psqlStatus !== 3) {
      throw new Error(`lifecycle_credential_create_unconfirmed: check credential ${credentialId} before cleaning up ${parameterName}`);
    }
    let cleanupError = null;
    try {
      await ssm.deleteParameter({ name: parameterName });
    } catch (err) {
      cleanupError = err;
    }
    const safeDbError = scrubError(dbError, sanitizeSecretText, [bearer]);
    if (cleanupError) {
      const safeCleanup = scrubError(cleanupError, sanitizeSecretText, [bearer]);
      throw new Error(
        `lifecycle_credential_create_failed (ssm rollback failed for ${parameterName}: ${safeCleanup}): ${safeDbError}`,
      );
    }
    throw new Error(`lifecycle_credential_create_failed (ssm parameter rolled back): ${safeDbError}`);
  }

  const dbRow = parseJsonLine(stdout, `lifecycle_credential_create_unconfirmed: ${credentialId}`);
  if (dbRow.credential_id !== credentialId || dbRow.secret_hash !== secretHash || dbRow.app_slug !== slug) {
    throw new Error(`lifecycle_credential_create_unconfirmed: check credential ${credentialId}`);
  }
  return {
    credential_id: credentialId,
    app_id: dbRow.app_id,
    app_slug: dbRow.app_slug ?? slug,
    direction: "platform_to_app",
    scopes: ["lifecycle.deliver"],
    secret_hash: dbRow.secret_hash ?? secretHash,
    ssm_parameter_name: parameterName,
    ssm_region: validRegion,
    not_before: dbRow.not_before ?? null,
    expires_at: dbRow.expires_at ?? (validExpiresAt || null),
    created_at: dbRow.created_at ?? null,
    authenticated_actor: dbRow.authenticated_actor ?? null,
    operator_label: dbRow.operator_label ?? (validOperatorLabel || null),
    // Printed once to stdout for the developer; never written to repo or error logs.
    bearer,
  };
}

/**
 * Runs the three-way retention check under lock in Postgres before revoking
 * `atum.app_service_credentials` and deleting the SSM parameter.
 * Refuses with `refused:credential_still_required` (and all three counts)
 * without modifying DB or SSM when any count > 0.
 */
export async function revokeLifecycleCredential({
  credentialId,
  dbUrl,
  environment = DEFAULT_LIFECYCLE_SSM_ENV,
  region = DEFAULT_LIFECYCLE_SSM_REGION,
  operatorLabel,
  runPsqlImpl,
  ssmClient,
  sanitizeSecretText,
}) {
  if (typeof credentialId !== "string" || !UUID_RE.test(credentialId)) {
    throw new Error(`invalid_credential_id: "${String(credentialId)}" (expected UUID)`);
  }
  if (typeof dbUrl !== "string" || !dbUrl.trim()) {
    throw new Error("missing_db_url: pass --db-url <url> or set DATABASE_URL");
  }
  if (typeof runPsqlImpl !== "function") {
    throw new Error("missing_run_psql_impl");
  }

  const normalizedId = credentialId.toLowerCase();
  const validRegion = validateRegion(region);
  const validOperatorLabel = validateOperatorLabel(operatorLabel);
  const parameterName = buildLifecycleSsmParameterName(environment, normalizedId);

  let dbResult;
  try {
    const stdout = runPsqlImpl({
      dbUrl,
      args: [
        "-X",
        "-q",
        "-A",
        "-t",
        "-v",
        "ON_ERROR_STOP=1",
        "-v",
        `credential_id=${normalizedId}`,
        "-v",
        `operator_label=${validOperatorLabel}`,
      ],
      input: buildLifecycleCredentialRevokeSql(),
    });
    dbResult = parseJsonLine(stdout, "lifecycle_credential_revoke_db_invalid");
  } catch (dbError) {
    throw new Error(scrubError(dbError, sanitizeSecretText));
  }

  const ssm = ssmClient ?? createAwsCliSsmClient({ region: validRegion, sanitizeSecretText });
  const counts = dbResult.retention_counts;
  if (dbResult.status !== "revoked" || dbResult.credential_id !== normalizedId || !dbResult.revoked_at
      || counts?.active_or_provisional_links !== 0 || counts.undelivered_or_requeueable_envelopes !== 0
      || counts.rollback_targets !== 0) {
    throw new Error(`lifecycle_credential_revoke_unconfirmed: ${normalizedId}`);
  }
  let ssmDelete;
  try {
    ssmDelete = await ssm.deleteParameter({ name: parameterName });
  } catch {
    throw new Error(`lifecycle_credential_revoked_ssm_delete_failed: retry revoke ${normalizedId} --env ${environment} --region ${validRegion}`);
  }

  return {
    status: "revoked",
    credential_id: dbResult.credential_id ?? normalizedId,
    app_id: dbResult.app_id,
    app_slug: dbResult.app_slug,
    revoked_at: dbResult.revoked_at ?? null,
    already_revoked: Boolean(dbResult.already_revoked),
    retention_counts: counts,
    ssm_parameter_name: parameterName,
    ssm_region: validRegion,
    ssm_deleted: Boolean(ssmDelete?.deleted),
    ssm_already_absent: Boolean(ssmDelete?.alreadyAbsent),
    authenticated_actor: dbResult.authenticated_actor ?? null,
    operator_label: dbResult.operator_label ?? (validOperatorLabel || null),
  };
}

export async function runLifecycleCredentialCli({
  positionals,
  flags,
  env = process.env,
  runPsqlImpl,
  ssmClient,
  sanitizeSecretText,
  stdout = (line) => console.log(line),
}) {
  const [action, target] = positionals;
  const allowed = new Set(["db-url", "env", "region", "operator-label", "json"]);
  if (action === "create") {
    allowed.add("kms-key-id");
    allowed.add("expires-at");
  }
  if (positionals.length > 2 || Object.entries(flags).some(([key, value]) =>
    !allowed.has(key) || (key === "json" ? value !== true : typeof value !== "string" || !value.trim())
  )) {
    throw new Error("invalid_lifecycle_credential_arguments: check flags and values (no dry run supported)");
  }
  const dbUrl = typeof flags["db-url"] === "string" ? flags["db-url"] : env.DATABASE_URL;
  const environment = typeof flags.env === "string"
    ? flags.env
    : (env.ATUM_LIFECYCLE_SSM_ENV || DEFAULT_LIFECYCLE_SSM_ENV);
  const region = typeof flags.region === "string"
    ? flags.region
    : (env.ATUM_LIFECYCLE_SSM_REGION || env.AWS_REGION || env.AWS_DEFAULT_REGION || DEFAULT_LIFECYCLE_SSM_REGION);
  const operatorLabel = typeof flags["operator-label"] === "string" ? flags["operator-label"] : undefined;

  if (action === "create") {
    if (!target) {
      throw new Error("usage: app-promote lifecycle-credential create <slug> [--db-url <url>] [--env <env>] [--region <region>] [--kms-key-id <id>] [--expires-at <iso>] [--operator-label <label>] [--json]");
    }
    const result = await createLifecycleCredential({
      slug: target,
      dbUrl,
      environment,
      region,
      kmsKeyId: typeof flags["kms-key-id"] === "string" ? flags["kms-key-id"] : undefined,
      expiresAt: typeof flags["expires-at"] === "string" ? flags["expires-at"] : undefined,
      operatorLabel,
      runPsqlImpl,
      ssmClient,
      sanitizeSecretText,
    });
    if (flags.json) {
      stdout(JSON.stringify(result, null, 2));
    } else {
      stdout([
        `lifecycle_credential_created: ${result.credential_id}`,
        `app_slug: ${result.app_slug}`,
        `app_id: ${result.app_id}`,
        `direction: ${result.direction}`,
        `scopes: ${result.scopes.join(",")}`,
        `secret_hash: ${result.secret_hash}`,
        `ssm_parameter: ${result.ssm_parameter_name} (${result.ssm_region})`,
        `authenticated_actor: ${result.authenticated_actor ?? "(unknown)"}`,
        ...(result.operator_label ? [`operator_label: ${result.operator_label}`] : []),
        `bearer (PRINT-ONCE — deliver to app developer, never commit): ${result.bearer}`,
      ].join("\n"));
    }
    return result;
  }

  if (action === "revoke") {
    if (!target) {
      throw new Error("usage: app-promote lifecycle-credential revoke <credential-id> [--db-url <url>] [--env <env>] [--region <region>] [--operator-label <label>] [--json]");
    }
    const result = await revokeLifecycleCredential({
      credentialId: target,
      dbUrl,
      environment,
      region,
      operatorLabel,
      runPsqlImpl,
      ssmClient,
      sanitizeSecretText,
    });
    stdout(JSON.stringify(result, null, 2));
    return result;
  }

  throw new Error(
    `unknown_lifecycle_credential_action: "${String(action ?? "")}" (expected create|revoke)`,
  );
}
