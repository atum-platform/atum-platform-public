import "server-only";

import { createHash, createPublicKey, verify } from "node:crypto";
import { ActionExecutorKindSchema, AppRouteIdSchema, AppSlugSchema, canonicalJson } from "@atum/protocol";
import { z } from "zod";

/**
 * The app-registry approval contract (plug-and-play plan §2.3, slice B0).
 *
 * An approval is an Ed25519 signature over one canonical JSON statement that
 * names the complete tuple the Shell serves and calls for an app version. This
 * file freezes the statement schema, the signing input, the encoding rules,
 * the declarations digest, the Shell trust configuration and the legacy
 * allowlist. It is pure: no database, no environment, no bundled file. The
 * Shell resolver and `scripts/app-promote.mjs` will share these functions.
 *
 * Nothing here signs. The Shell only verifies; the signing key never reaches it.
 */

export const APP_REGISTRATION_APPROVAL_PROFILE = "atum.app-registration-approval/1";
/** Domain separation prefix: these 33 ASCII bytes, then one 0x00 byte, then the statement's UTF-8 bytes. */
export const APP_REGISTRATION_APPROVAL_SIGNING_DOMAIN = "atum.app-registration-approval.v1";
export const APP_REGISTRATION_APPROVAL_MAX_BYTES = 4096;
export const APP_VERSION_DECLARATIONS_PROFILE = "atum.app-version-declarations/1";
export const APP_REGISTRY_TRUST_PROFILE = "atum.app-registry-trust/1";
export const APP_REGISTRY_LEGACY_PROFILE = "atum.app-registry-legacy/1";

const SIGNING_PREFIX = Buffer.concat([
  Buffer.from(APP_REGISTRATION_APPROVAL_SIGNING_DOMAIN, "ascii"),
  Buffer.from([0x00]),
]);

// ---------------------------------------------------------------------------
// Field rules
// ---------------------------------------------------------------------------

/** The text PostgreSQL prints for a `uuid`: lower-case, hyphenated. Statement fields are compared with rows as text. */
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const sha256Hex = z.string().regex(/^[0-9a-f]{64}$/u);
const environment = z.enum(["atum-prod", "atum-nonprod"]);
const project = z.string().regex(/^[a-z0-9][a-z0-9-]{2,62}$/u);
const keyId = z.string().regex(/^[A-Za-z0-9._-]{1,64}$/u);
/** `YYYY-MM-DDTHH:MM:SSZ`, and a real instant: no fraction, no offset, no leap second. */
const utcSecond = z.iso.datetime({ precision: 0 });

// 0025_app_trust_runtime.sql:38-52. Check the stored spelling without rewriting
// the signed URL. PostgreSQL char_length counts code points, not UTF-16 units.
const runtimeBaseUrl = z.string().refine(value => {
  if (value.length < 8 || [...value].length > 2048 || /[?#@\s\p{Cc}\\]/u.test(value) || !URL.canParse(value)) return false;
  if (/^http:\/\/(localhost|127\.0\.0\.1|\[::1\])(:[0-9]{1,5})?(\/|$)/u.test(value)) return true;
  return /^https:\/\/[^/]/u.test(value)
    && !/^https:\/\/(localhost([:/]|$)|127\.|10\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|\[)/u.test(value);
});

type RuntimeBinding = { runtime_kind: "remote" | "internal"; runtime_base_url: string | null };

/** `atum.app_versions` (0025): an internal runtime has no URL and a remote one always has one. */
function refineRuntimeBinding(value: RuntimeBinding, context: z.RefinementCtx): void {
  if ((value.runtime_kind === "internal") !== (value.runtime_base_url === null)) {
    context.addIssue({
      code: "custom",
      path: ["runtime_base_url"],
      message: "runtime_base_url is null exactly when runtime_kind is internal",
    });
  }
}

/**
 * The ten fields that identify what is served and called. A statement binds
 * them, the legacy allowlist lists them, and the resolver builds the same ten
 * from the live rows, so the three are compared key for key.
 */
const tupleShape = {
  slug: AppSlugSchema,
  app_id: uuid,
  app_version_id: uuid,
  manifest_digest: sha256Hex,
  runtime_kind: z.enum(["remote", "internal"]),
  runtime_base_url: runtimeBaseUrl.nullable(),
  protocol_version: z.number().int().min(0).max(32_767),
  config_digest: sha256Hex,
  declarations_digest: sha256Hex,
  evidence_digest: sha256Hex,
};

export const APP_REGISTRY_TUPLE_KEYS = Object.freeze([
  "slug",
  "app_id",
  "app_version_id",
  "manifest_digest",
  "runtime_kind",
  "runtime_base_url",
  "protocol_version",
  "config_digest",
  "declarations_digest",
  "evidence_digest",
] as const);
export type AppRegistryTupleKey = (typeof APP_REGISTRY_TUPLE_KEYS)[number];

export const AppRegistryTupleSchema = z.object(tupleShape).strict().superRefine(refineRuntimeBinding);
export type AppRegistryTuple = z.infer<typeof AppRegistryTupleSchema>;

/** The first key on which two tuples differ, in `APP_REGISTRY_TUPLE_KEYS` order, or `null` when they are equal. */
export function appRegistryTupleDifference(left: AppRegistryTuple, right: AppRegistryTuple): AppRegistryTupleKey | null {
  for (const key of APP_REGISTRY_TUPLE_KEYS) {
    if (left[key] !== right[key]) return key;
  }
  return null;
}

// ---------------------------------------------------------------------------
// The statement
// ---------------------------------------------------------------------------

/** Strict: every key is required and an unknown key fails. */
export const AppRegistrationApprovalStatementSchema = z.object({
  profile: z.literal(APP_REGISTRATION_APPROVAL_PROFILE),
  environment,
  project,
  approval_id: uuid,
  generation: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  supersedes: uuid.nullable(),
  key_id: keyId,
  signer: z.string().regex(/^[a-z0-9][a-z0-9._@-]{2,127}$/u),
  origin: z.enum(["legacy_backfill", "operator", "submission"]),
  ...tupleShape,
  review_digest: sha256Hex.nullable(),
  issued_at: utcSecond,
}).strict().superRefine((statement, context) => {
  refineRuntimeBinding(statement, context);
  if ((statement.origin === "legacy_backfill") !== (statement.review_digest === null)) {
    context.addIssue({
      code: "custom",
      path: ["review_digest"],
      message: "review_digest is null exactly when origin is legacy_backfill",
    });
  }
});
export type AppRegistrationApprovalStatement = z.infer<typeof AppRegistrationApprovalStatementSchema>;

export function approvalStatementTuple(statement: AppRegistrationApprovalStatement): AppRegistryTuple {
  return {
    slug: statement.slug,
    app_id: statement.app_id,
    app_version_id: statement.app_version_id,
    manifest_digest: statement.manifest_digest,
    runtime_kind: statement.runtime_kind,
    runtime_base_url: statement.runtime_base_url,
    protocol_version: statement.protocol_version,
    config_digest: statement.config_digest,
    declarations_digest: statement.declarations_digest,
    evidence_digest: statement.evidence_digest,
  };
}

export type ApprovalStatementDefect =
  | "statement_too_large"
  | "statement_not_utf8"
  | "statement_bom"
  | "statement_not_json"
  | "statement_not_canonical"
  | "statement_schema";

export type ParsedApprovalStatement =
  | { ok: true; statement: AppRegistrationApprovalStatement; text: string; sha256: string }
  | { ok: false; detail: ApprovalStatementDefect };

function sha256(text: string): string {
  return createHash("sha256").update(text, "utf8").digest("hex");
}

/**
 * Encoding rules 1 and 2. The statement is at most 4,096 bytes of well-formed
 * UTF-8 with no byte-order mark, is byte for byte its own canonical JSON, and
 * passes the strict schema. The canonical comparison is what rejects
 * whitespace, unsorted or duplicate keys, non-NFC text, escapes that were not
 * needed and numbers that are not safe integers in shortest form.
 *
 * Accepts the stored text or the raw bytes of a sidecar file. `text` in the
 * result is the exact signed text; `sha256` is the digest of its UTF-8 bytes.
 */
export function parseApprovalStatement(input: string | Uint8Array): ParsedApprovalStatement {
  let text: string;
  if (typeof input === "string") {
    const bytes = Buffer.from(input, "utf8");
    // A lone surrogate has no UTF-8 encoding; Buffer writes U+FFFD for it, so the round trip differs.
    if (bytes.toString("utf8") !== input) return { ok: false, detail: "statement_not_utf8" };
    if (bytes.length > APP_REGISTRATION_APPROVAL_MAX_BYTES) return { ok: false, detail: "statement_too_large" };
    text = input;
  } else {
    if (input.byteLength > APP_REGISTRATION_APPROVAL_MAX_BYTES) return { ok: false, detail: "statement_too_large" };
    try {
      // `ignoreBOM` keeps a leading U+FEFF in the output so it is refused below, never silently dropped.
      text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(input);
    } catch {
      return { ok: false, detail: "statement_not_utf8" };
    }
  }
  if (text.startsWith("\uFEFF")) return { ok: false, detail: "statement_bom" };
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    return { ok: false, detail: "statement_not_json" };
  }
  let canonical: string;
  try {
    canonical = canonicalJson(parsed);
  } catch {
    return { ok: false, detail: "statement_not_canonical" };
  }
  if (canonical !== text) return { ok: false, detail: "statement_not_canonical" };
  const statement = AppRegistrationApprovalStatementSchema.safeParse(parsed);
  if (!statement.success) return { ok: false, detail: "statement_schema" };
  return { ok: true, statement: statement.data, text, sha256: sha256(text) };
}

// ---------------------------------------------------------------------------
// Signing input, key and signature encoding
// ---------------------------------------------------------------------------

/** The exact bytes Ed25519 signs and verifies: domain, one NUL byte, then the statement's UTF-8 bytes. Pure Ed25519, no prehash. */
export function approvalSigningInput(statement: string): Buffer {
  return Buffer.concat([SIGNING_PREFIX, Buffer.from(statement, "utf8")]);
}

const PUBLIC_KEY_PATTERN = /^[A-Za-z0-9_-]{43}$/u;
const SIGNATURE_PATTERN = /^[A-Za-z0-9_-]{86}$/u;

/** Unpadded base64url of exactly `length` bytes that re-encodes to the same text, or `null`. */
function strictBase64Url(text: unknown, pattern: RegExp, length: number): Buffer | null {
  if (typeof text !== "string" || !pattern.test(text)) return null;
  const bytes = Buffer.from(text, "base64url");
  return bytes.length === length && bytes.toString("base64url") === text ? bytes : null;
}

/** Encoding rule 3 for a key: 43 unpadded base64url characters, exactly 32 bytes, one spelling only. */
export function decodeEd25519PublicKey(text: unknown): Buffer | null {
  return strictBase64Url(text, PUBLIC_KEY_PATTERN, 32);
}

/** Encoding rule 3 for a signature: 86 unpadded base64url characters, exactly 64 bytes, one spelling only. */
export function decodeEd25519Signature(text: unknown): Buffer | null {
  return strictBase64Url(text, SIGNATURE_PATTERN, 64);
}

/** Encoding rules 3 and 4 for one statement text. Never throws. */
export function verifyApprovalSignature(input: { statement: string; signature: string; publicKey: string }): boolean {
  const signature = decodeEd25519Signature(input.signature);
  if (!signature || !decodeEd25519PublicKey(input.publicKey)) return false;
  try {
    const key = createPublicKey({ key: { kty: "OKP", crv: "Ed25519", x: input.publicKey }, format: "jwk" });
    return verify(null, approvalSigningInput(input.statement), key, signature);
  } catch {
    return false;
  }
}

// ---------------------------------------------------------------------------
// Shell trust configuration (`ATUM_APP_REGISTRY_TRUST`)
// ---------------------------------------------------------------------------

const publicKeyText = z.string().refine(value => decodeEd25519PublicKey(value) !== null);

/**
 * Public keys the Shell verifies against, and a deny list. `revoked_approvals`
 * can only refuse: an approval whose signed id is listed never verifies,
 * whatever the database says. There is deliberately no allow list here; a
 * strict schema refuses any other key. Repeating an id in the deny list is
 * harmless and accepted, so an emergency edit cannot break the whole value.
 */
export const AppRegistryTrustConfigSchema = z.object({
  profile: z.literal(APP_REGISTRY_TRUST_PROFILE),
  environment,
  project,
  keys: z.array(z.object({
    key_id: keyId,
    public_key: publicKeyText,
    state: z.enum(["signing", "verify_only"]),
  }).strict()).max(8),
  revoked_approvals: z.array(uuid).max(256),
}).strict().superRefine((config, context) => {
  if (new Set(config.keys.map(key => key.key_id)).size !== config.keys.length
    || new Set(config.keys.map(key => key.public_key)).size !== config.keys.length) {
    context.addIssue({ code: "custom", path: ["keys"], message: "key ids and public keys must be unique" });
  }
});
export type AppRegistryTrustConfig = z.infer<typeof AppRegistryTrustConfigSchema>;

export type ParsedAppRegistryTrustConfig =
  | { ok: true; config: AppRegistryTrustConfig; generation: string }
  | { ok: false; reason: "registry_trust_config_invalid" };

/**
 * Parses the configured value. `generation` is the trust generation: the
 * SHA-256 of the value's exact text, so any edit, even of whitespace, is a new
 * generation. An absent or invalid value is one closed reason; it never falls
 * back to an empty or partial configuration.
 */
export function parseAppRegistryTrustConfig(text: string | undefined): ParsedAppRegistryTrustConfig {
  if (typeof text !== "string") return { ok: false, reason: "registry_trust_config_invalid" };
  let raw: unknown;
  try {
    raw = JSON.parse(text);
  } catch {
    return { ok: false, reason: "registry_trust_config_invalid" };
  }
  const config = AppRegistryTrustConfigSchema.safeParse(raw);
  if (!config.success) return { ok: false, reason: "registry_trust_config_invalid" };
  return { ok: true, config: config.data, generation: sha256(text) };
}

// ---------------------------------------------------------------------------
// Verification
// ---------------------------------------------------------------------------

/** The columns `app_registry_approval_bind` copies out of the statement (§2.4), plus the statement digest. */
export interface AppRegistrationApprovalRow {
  approval_id: string;
  app_id: string;
  app_version_id: string;
  generation: number;
  supersedes: string | null;
  manifest_digest: string;
  key_id: string;
  signer: string;
  statement_sha256: string;
}

const ROW_STATEMENT_COLUMNS = [
  "approval_id",
  "app_id",
  "app_version_id",
  "generation",
  "supersedes",
  "manifest_digest",
  "key_id",
  "signer",
] as const;

export type AppRegistrationApprovalRefusal =
  | "registry_signature_invalid"
  | "registry_key_unknown"
  | "registry_statement_mismatch"
  | "registry_approval_revoked";

export type AppRegistrationApprovalRefusalDetail =
  | ApprovalStatementDefect
  | "key_unknown"
  | "public_key_encoding"
  | "signature_encoding"
  | "signature_mismatch"
  | "row_missing"
  | `row_mismatch:${(typeof ROW_STATEMENT_COLUMNS)[number] | "statement_sha256"}`
  | "approval_revoked"
  | "environment_mismatch"
  | "project_mismatch"
  | `tuple_mismatch:${AppRegistryTupleKey}`;

export type AppRegistrationApprovalVerification =
  | {
    ok: true;
    statement: AppRegistrationApprovalStatement;
    statementText: string;
    statementSha256: string;
    keyState: "signing" | "verify_only";
  }
  | { ok: false; reason: AppRegistrationApprovalRefusal; detail: AppRegistrationApprovalRefusalDetail };

function refusalFor(detail: AppRegistrationApprovalRefusalDetail): AppRegistrationApprovalRefusal {
  if (detail === "key_unknown") return "registry_key_unknown";
  if (detail === "approval_revoked") return "registry_approval_revoked";
  if (detail === "row_missing" || detail === "environment_mismatch" || detail === "project_mismatch"
    || detail.startsWith("row_mismatch:") || detail.startsWith("tuple_mismatch:")) return "registry_statement_mismatch";
  return "registry_signature_invalid";
}

function refuse(detail: AppRegistrationApprovalRefusalDetail): AppRegistrationApprovalVerification {
  return { ok: false, reason: refusalFor(detail), detail };
}

interface ApprovalInput {
  statement: string | Uint8Array;
  signature: string;
  trust: AppRegistryTrustConfig;
  expected: AppRegistryTuple;
}

/** Stored approvals always require their database row, including from plain JS. */
export function verifyAppRegistrationApproval(
  input: ApprovalInput & { row: AppRegistrationApprovalRow },
): AppRegistrationApprovalVerification {
  return verifyApproval(input, input.row ?? undefined);
}

/** Promotion only, before there is a database row to compare. */
export function verifyAppRegistrationSidecar(input: ApprovalInput): AppRegistrationApprovalVerification {
  return verifyApproval(input, null);
}

/**
 * Decides whether one approval authorizes one tuple, in the order of plan
 * §2.5 step 4:
 *
 * 1. the four encoding rules: canonical statement, strict schema, key and
 *    signature encoding, Ed25519 over the domain-separated input, using the
 *    trusted key the statement names;
 * 2. row equality, when the approval is stored: every column the database
 *    copied from the statement equals the signed value, and
 *    `statement_sha256` is the digest of the statement text;
 * 3. the signed `approval_id` is not in `revoked_approvals`. Only the id
 *    inside the statement is consulted, so relabelling a row cannot step
 *    around the deny list;
 * 4. the statement names this Shell's environment and project, and its ten
 *    tuple fields equal `expected`, the tuple built from what is served.
 *
 * `row` is `null` only where no row exists yet: the promotion tool checking a
 * sidecar before apply. The Shell always passes the row it read. Withdrawal
 * is database state and is the caller's check. `reason` is the closed
 * resolver reason; `detail` says which rule failed, for logs and tests.
 */
function verifyApproval(
  input: ApprovalInput, row: AppRegistrationApprovalRow | null | undefined,
): AppRegistrationApprovalVerification {
  const parsed = parseApprovalStatement(input.statement);
  if (!parsed.ok) return refuse(parsed.detail);
  const { statement, text } = parsed;

  const key = input.trust.keys.find(candidate => candidate.key_id === statement.key_id);
  if (!key || (key.state !== "signing" && key.state !== "verify_only")) return refuse("key_unknown");
  if (!decodeEd25519PublicKey(key.public_key)) return refuse("public_key_encoding");
  if (!decodeEd25519Signature(input.signature)) return refuse("signature_encoding");
  if (!verifyApprovalSignature({ statement: text, signature: input.signature, publicKey: key.public_key })) {
    return refuse("signature_mismatch");
  }

  if (row === undefined) return refuse("row_missing");
  if (row !== null) {
    for (const column of ROW_STATEMENT_COLUMNS) {
      if (row[column] !== statement[column]) return refuse(`row_mismatch:${column}`);
    }
    if (row.statement_sha256 !== parsed.sha256) return refuse("row_mismatch:statement_sha256");
  }

  if (input.trust.revoked_approvals.includes(statement.approval_id)) return refuse("approval_revoked");

  if (statement.environment !== input.trust.environment) return refuse("environment_mismatch");
  if (statement.project !== input.trust.project) return refuse("project_mismatch");
  const difference = appRegistryTupleDifference(approvalStatementTuple(statement), input.expected);
  if (difference) return refuse(`tuple_mismatch:${difference}`);

  return { ok: true, statement, statementText: text, statementSha256: parsed.sha256, keyState: key.state };
}

// ---------------------------------------------------------------------------
// Declarations digest
// ---------------------------------------------------------------------------

const nonEmptyText = z.string().min(1);
/** The promotion bodies' rendering of `policy_expires_at`: UTC with six fractional digits. */
const utcMicrosecond = z.iso.datetime({ precision: 6 });

/**
 * A version's six declarations, as immutable binding fields only. Enablement
 * flags and timestamps are not here: activation and rollback change them.
 *
 * `lifecycle`, `launch` and `panel` are single declarations and are `null`
 * when the version has none. `return_uris`, `network_origins` and
 * `action_capabilities` are sets and are always arrays: no rows is `[]`,
 * never `null`, so absence has exactly one spelling for every member.
 *
 * A v1 launch has no audience and never embeds; its `embed` may be given as
 * `false` (the stored column) or `null` (the plan's spelling) and is digested
 * as `false`.
 */
export const AppVersionDeclarationsSchema = z.object({
  app_version_id: uuid,
  return_uris: z.array(nonEmptyText),
  lifecycle: z.object({
    issuer: nonEmptyText,
    audience: nonEmptyText,
    delivery_url: nonEmptyText,
    credential_id: uuid,
    accepted_profiles: z.array(z.enum(["atum.app-lifecycle/1", "atum.app-lifecycle/2"])).min(1).max(2),
  }).strict().nullable(),
  launch: z.object({
    profile: z.enum(["atum.app-launch/1", "atum.app-launch/2"]),
    path: nonEmptyText,
    session_route_ids: z.array(AppRouteIdSchema).min(1).max(32),
    audience: nonEmptyText.nullable(),
    embed: z.boolean().nullable(),
  }).strict().superRefine((launch, context) => {
    const valid = launch.profile === "atum.app-launch/1"
      ? launch.audience === null && launch.embed !== true
      : launch.audience !== null && launch.embed !== null;
    if (!valid) {
      context.addIssue({
        code: "custom",
        message: "atum.app-launch/1 has no audience and no embed; atum.app-launch/2 states both",
      });
    }
  }).nullable(),
  network_origins: z.array(z.object({ origin: nonEmptyText, kinds: z.array(nonEmptyText).min(1) }).strict()),
  action_capabilities: z.array(z.object({
    action_kind: z.string().max(100).regex(/^[a-z][a-z0-9]*(\.[a-z][a-z0-9]*)+$/u),
    action_domain: z.enum(["self", "platform", "outbound", "machine"]),
    executor_kind: ActionExecutorKindSchema,
    policy_expires_at: utcMicrosecond,
  }).strict()),
  panel: z.record(z.string(), z.unknown()).nullable(),
}).strict();
export type AppVersionDeclarations = z.infer<typeof AppVersionDeclarationsSchema>;

function byCodeUnit(left: string, right: string): number {
  return left < right ? -1 : left > right ? 1 : 0;
}

/** NFC first, so the order and the duplicate check match the text canonical JSON will write. */
function sortedSet(values: readonly string[], name: string): string[] {
  const sorted = values.map(value => value.normalize("NFC")).sort(byCodeUnit);
  if (new Set(sorted).size !== sorted.length) throw new TypeError(`${name} must not repeat a value`);
  return sorted;
}

/**
 * The exact object `appVersionDeclarationsDigest` hashes. Sets are sorted by
 * UTF-16 code unit so row order never matters, and a repeated member throws.
 * `session_route_ids` and arrays inside `panel` keep their declared order,
 * because the database stores and compares them in order.
 *
 * Throws on any input that is not a valid declaration set. A caller treats
 * that as "cannot verify", never as an empty set.
 */
export function canonicalAppVersionDeclarations(input: AppVersionDeclarations) {
  const declarations = AppVersionDeclarationsSchema.parse(input);
  const { lifecycle, launch } = declarations;
  if (launch && new Set(launch.session_route_ids).size !== launch.session_route_ids.length) {
    throw new TypeError("launch.session_route_ids must not repeat a value");
  }
  const networkOrigins = declarations.network_origins
    .map(entry => ({ origin: entry.origin.normalize("NFC"), kinds: sortedSet(entry.kinds, "network_origins.kinds") }))
    .sort((left, right) => byCodeUnit(left.origin, right.origin));
  sortedSet(networkOrigins.map(entry => entry.origin), "network_origins.origin");
  const actionCapabilities = declarations.action_capabilities
    .map(entry => ({
      action_kind: entry.action_kind.normalize("NFC"),
      action_domain: entry.action_domain,
      executor_kind: entry.executor_kind,
      policy_expires_at: entry.policy_expires_at,
    }))
    .sort((left, right) => byCodeUnit(left.action_kind, right.action_kind));
  sortedSet(actionCapabilities.map(entry => entry.action_kind), "action_capabilities.action_kind");
  return {
    profile: APP_VERSION_DECLARATIONS_PROFILE,
    app_version_id: declarations.app_version_id,
    return_uris: sortedSet(declarations.return_uris, "return_uris"),
    lifecycle: lifecycle && {
      issuer: lifecycle.issuer,
      audience: lifecycle.audience,
      delivery_url: lifecycle.delivery_url,
      credential_id: lifecycle.credential_id,
      accepted_profiles: sortedSet(lifecycle.accepted_profiles, "lifecycle.accepted_profiles"),
    },
    launch: launch && {
      profile: launch.profile,
      path: launch.path,
      session_route_ids: [...launch.session_route_ids],
      audience: launch.audience,
      embed: launch.embed === true,
    },
    network_origins: networkOrigins,
    action_capabilities: actionCapabilities,
    panel: declarations.panel,
  };
}

/**
 * `declarations_digest`: SHA-256 of the canonical JSON of
 * `canonicalAppVersionDeclarations(input)`. The signer computes it from a
 * plan's `expected` block and the Shell from the rows `app_registry_resolve`
 * returns; both go through this one function. Throws on invalid input.
 */
export function appVersionDeclarationsDigest(input: AppVersionDeclarations): string {
  return sha256(canonicalJson(canonicalAppVersionDeclarations(input)));
}

// ---------------------------------------------------------------------------
// Legacy allowlist (`app-registry-legacy-tuples.json`)
// ---------------------------------------------------------------------------

/**
 * Reviewed complete tuples, per project, for versions promoted before
 * approvals existed. Every tuple carries all ten keys, `evidence_digest`
 * included. The whole list stops applying at `not_after`.
 */
export const AppRegistryLegacyAllowlistSchema = z.object({
  profile: z.literal(APP_REGISTRY_LEGACY_PROFILE),
  not_after: utcSecond,
  tuples: z.record(project, z.array(AppRegistryTupleSchema).max(16)),
}).strict().superRefine((allowlist, context) => {
  const projects = Object.keys(allowlist.tuples);
  if (projects.length > 8) context.addIssue({ code: "custom", path: ["tuples"], message: "at most 8 projects" });
  for (const name of projects) {
    const tuples = allowlist.tuples[name]!;
    for (const key of ["slug", "app_id", "app_version_id"] as const) {
      if (new Set(tuples.map(tuple => tuple[key])).size !== tuples.length) {
        context.addIssue({ code: "custom", path: ["tuples", name], message: `${key} must be unique within a project` });
      }
    }
  }
});
export type AppRegistryLegacyAllowlist = z.infer<typeof AppRegistryLegacyAllowlistSchema>;

/**
 * `listed` only when the complete live tuple equals a listed tuple for this
 * project and `now` is strictly before `not_after`. `expired` means the tuple
 * is listed and the list has lapsed. The caller applies the remaining rule
 * itself: a version with any approval row never uses the allowlist.
 */
export function legacyAllowlistDecision(
  allowlist: AppRegistryLegacyAllowlist,
  projectId: string,
  tuple: AppRegistryTuple,
  now: Date,
): "listed" | "expired" | "not_listed" {
  const parsed = AppRegistryLegacyAllowlistSchema.safeParse(allowlist);
  if (!parsed.success || !Object.hasOwn(parsed.data.tuples, projectId)) return "not_listed";
  const tuples = parsed.data.tuples[projectId]!;
  if (!tuples.some(candidate => appRegistryTupleDifference(candidate, tuple) === null)) return "not_listed";
  const time = now.getTime();
  return Number.isFinite(time) && time < Date.parse(parsed.data.not_after) ? "listed" : "expired";
}
