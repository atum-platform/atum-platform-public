import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex } from "@noble/hashes/utils.js";
import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";
import { evaluateWorkPhoneSchemaInvariants, type WorkPhoneSchemaInvariantRule, decodeBase64Url, encodeBase64Url, sha256Base64Url, sha256Hex } from "./work-phone.js";

// Mirror of spec/company-work/v1 (atum.company-work/1), spec/work-route/v1.8,
// and spec/mobile-native-api/v1.7 for REQ-SPACE-WORK-SPLIT-01 Phase 2
// (Plan Rev 4 + §20 Amendments R4-1 & R4-2 + Binding Gate G-ACP HOLD AllowOnce).

export const COMPANY_WORK_CONTRACT = "atum.company-work/1" as const;
export const COMPANY_WORK_MOBILE_NATIVE_API_CONTRACT = "atum.mobile-native-api/1.7" as const;
export const COMPANY_WORK_WORK_ROUTE_CONTRACT = "atum.work-route/1.8" as const;

export const COMPANY_WORK_CONTRACT_HEADER = "x-atum-company-work-contract" as const;
export const COMPANY_WORK_CONTRACT_HEADER_VALUE = "1" as const;
export const COMPANY_WORK_CAPABILITY_HEADER = "Atum-Company-Work" as const;
export const COMPANY_WORK_CAPABILITY_HEADER_VALUE = "1" as const;
export const COMPANY_WORK_FLOOR_HEADER = "Atum-Work-Floor" as const;
export const COMPANY_WORK_FLOOR_HEADER_VALUE = "1" as const;

export const COMPANY_WORK_AUTH_SCHEME = "AtumCompanyWork" as const;
export const COMPANY_WORK_ASSERTION_TYP = "atum-company-work+jwt" as const;
export const COMPANY_WORK_DOOR_PREFIX = "/atum/company/v1" as const;
export const COMPANY_WORK_SIGNED_DOMAIN_PREFIX = "atum.company-work.v1" as const;
export const COMPANY_WORK_CUSTODY_ATTESTATION = "dedicated_account_single_project" as const;

/**
 * Binding Gate G-ACP decision (2026-12-14, Desktop Captain W1c bb908b1435):
 * HOLD AllowOnce -> freeze spec/company-work/v1 with allowOnce=false.
 * AllowOnce and Answer are reserved kinds marked NOT enabled; Platform refuses
 * them with 403 kind_not_enabled. v1 ships read, Reply, Stop, and Deny.
 */
export const COMPANY_WORK_G_ACP_DECISION = Object.freeze({
  verdict: "HOLD_ALLOW_ONCE" as const,
  allowOnce: false as const,
  answer: false as const,
  enabledActionKinds: ["Reply", "Deny", "Stop"] as const,
  reservedActionKinds: ["AllowOnce", "Answer"] as const,
  refusalCode: "kind_not_enabled" as const,
  refusalStatus: 403 as const,
});

export const COMPANY_WORK_SIGNED_DOMAINS = [
  "MintRequest",
  "DesignateRequest",
  "HostStatement",
  "HostOp",
  "CleanupClaim",
  "CleanupReceipt",
  "Reply",
  "Deny",
  "Stop",
  "AllowOnce",
  "Answer",
] as const;
export type CompanyWorkSignedDomain = (typeof COMPANY_WORK_SIGNED_DOMAINS)[number];

export const COMPANY_WORK_ENABLED_ACTION_KINDS = ["Reply", "Deny", "Stop"] as const;
export type CompanyWorkEnabledActionKind = (typeof COMPANY_WORK_ENABLED_ACTION_KINDS)[number];

export const COMPANY_WORK_RESERVED_ACTION_KINDS = ["AllowOnce", "Answer"] as const;
export type CompanyWorkReservedActionKind = (typeof COMPANY_WORK_RESERVED_ACTION_KINDS)[number];

export const COMPANY_WORK_ALL_ACTION_KINDS = [
  "Reply",
  "Deny",
  "Stop",
  "AllowOnce",
  "Answer",
] as const;
export type CompanyWorkActionKind = (typeof COMPANY_WORK_ALL_ACTION_KINDS)[number];

export const COMPANY_WORK_KEY_PURPOSES = ["identity", "approval"] as const;
export type CompanyWorkKeyPurpose = (typeof COMPANY_WORK_KEY_PURPOSES)[number];

export const COMPANY_WORK_ACTION_KEY_PURPOSE: Readonly<
  Record<CompanyWorkActionKind, CompanyWorkKeyPurpose>
> = Object.freeze({
  Reply: "identity",
  Deny: "identity",
  Stop: "identity",
  AllowOnce: "approval",
  Answer: "identity",
});

export const COMPANY_WORK_ROLES = ["owner", "admin", "member"] as const;
export type CompanyWorkRole = (typeof COMPANY_WORK_ROLES)[number];

export const COMPANY_WORK_AUTHORITIES = ["read", "reply", "approve"] as const;
export type CompanyWorkAuthority = (typeof COMPANY_WORK_AUTHORITIES)[number];

export const COMPANY_WORK_CLIENT_KINDS = ["desktop", "ios"] as const;
export type CompanyWorkClientKind = (typeof COMPANY_WORK_CLIENT_KINDS)[number];

export const COMPANY_WORK_DESIGNATION_STATES = [
  "active",
  "suspended",
  "released",
  "abandoned",
  "erased",
] as const;
export type CompanyWorkDesignationState = (typeof COMPANY_WORK_DESIGNATION_STATES)[number];

export const COMPANY_WORK_SUSPEND_REASONS = [
  "work_off",
  "custodian_lost",
  "company_closed",
] as const;
export type CompanyWorkSuspendReason = (typeof COMPANY_WORK_SUSPEND_REASONS)[number];

export const COMPANY_WORK_TICKET_STATES = [
  "issued",
  "redeemed",
  "abandoned",
  "refused",
  "void",
  "expired",
] as const;
export type CompanyWorkTicketState = (typeof COMPANY_WORK_TICKET_STATES)[number];

export const COMPANY_WORK_RUN_STATES = ["open", "closing", "settled"] as const;
export type CompanyWorkRunState = (typeof COMPANY_WORK_RUN_STATES)[number];

export const COMPANY_WORK_CLEANUP_KINDS = ["seal", "erase"] as const;
export type CompanyWorkCleanupKind = (typeof COMPANY_WORK_CLEANUP_KINDS)[number];

export const COMPANY_WORK_CLEANUP_STATES = [
  "pending",
  "claimed",
  "confirmed",
  "superseded",
] as const;
export type CompanyWorkCleanupState = (typeof COMPANY_WORK_CLEANUP_STATES)[number];

export const COMPANY_WORK_CLEANUP_RESULTS = ["sealed", "erased"] as const;
export type CompanyWorkCleanupResult = (typeof COMPANY_WORK_CLEANUP_RESULTS)[number];

export const COMPANY_WORK_CLEANUP_STATUSES = [
  "resumable",
  "erase_required",
  "none",
] as const;
export type CompanyWorkCleanupStatus = (typeof COMPANY_WORK_CLEANUP_STATUSES)[number];

export const COMPANY_WORK_FUNDING_STATES = [
  "available",
  "unavailable",
  "at_limit",
] as const;
export type CompanyWorkFundingState = (typeof COMPANY_WORK_FUNDING_STATES)[number];

export const COMPANY_WORK_SPEND_STATES = [
  "on",
  "off",
  "low_balance",
  "daily_limit_reached",
  "payer_stopped",
] as const;
export type CompanyWorkSpendState = (typeof COMPANY_WORK_SPEND_STATES)[number];

export const COMPANY_WORK_HOST_PROOF_OPS = [
  "company_work_host_statement_set",
  "company_work_host_sync",
  "company_work_ticket_redeem",
  "company_work_ticket_settle",
  "company_work_run_open",
  "company_work_run_close",
] as const;
export type CompanyWorkHostProofOp = (typeof COMPANY_WORK_HOST_PROOF_OPS)[number];

/**
 * All 11 device-services POST operations added in spec/work-route/v1.8 (§10.2 + R4-2).
 */
export const COMPANY_WORK_DEVICE_SERVICE_OPS = [
  "work_floor_read",
  "company_work_host_designate",
  "company_work_host_statement_set",
  "company_work_host_sync",
  "company_work_ticket_redeem",
  "company_work_ticket_settle",
  "company_work_run_open",
  "company_work_run_close",
  "company_work_cleanup_claim",
  "company_work_cleanup_receipt",
  "company_work_cleanup_status",
] as const;
export type CompanyWorkDeviceServiceOp = (typeof COMPANY_WORK_DEVICE_SERVICE_OPS)[number];

/**
 * Operations explicitly exempt from company rollout flag & entitlement gating (§9.5, §10.2, §20 R4-2).
 */
export const COMPANY_WORK_ROLLOUT_EXEMPT_OPS = [
  "work_floor_read",
  "company_work_cleanup_claim",
  "company_work_cleanup_receipt",
  "company_work_cleanup_status",
] as const;

/**
 * All 28 §10.2 Platform / Gateway / Personal-floor refusal codes with exact HTTP statuses.
 */
export const COMPANY_WORK_REFUSAL_STATUS = Object.freeze({
  capability_off: 403,
  contract_unsupported: 426,
  not_member: 403,
  no_project: 403,
  authority_denied: 403,
  kind_not_enabled: 403,
  host_unknown: 404,
  host_suspended: 403,
  host_released: 403,
  host_unavailable: 503,
  device_not_registered: 403,
  bad_signature: 400,
  bad_host_proof: 401,
  stale_binding: 409,
  resume_conflict: 409,
  erase_authorized: 409,
  cleanup_required: 409,
  cleanup_superseded: 409,
  grant_superseded: 401,
  fresh_acceptance_required: 409,
  funding_unavailable: 402,
  payer_stopped: 402,
  daily_limit: 429,
  ticket_void: 409,
  ticket_expired: 410,
  idempotency_conflict: 409,
  rate_limited: 429,
  unavailable: 503,
} as const);

export const COMPANY_WORK_REFUSAL_CODES = [
  "capability_off",
  "contract_unsupported",
  "not_member",
  "no_project",
  "authority_denied",
  "kind_not_enabled",
  "host_unknown",
  "host_suspended",
  "host_released",
  "host_unavailable",
  "device_not_registered",
  "bad_signature",
  "bad_host_proof",
  "stale_binding",
  "resume_conflict",
  "erase_authorized",
  "cleanup_required",
  "cleanup_superseded",
  "grant_superseded",
  "fresh_acceptance_required",
  "funding_unavailable",
  "payer_stopped",
  "daily_limit",
  "ticket_void",
  "ticket_expired",
  "idempotency_conflict",
  "rate_limited",
  "unavailable",
] as const;
export type CompanyWorkRefusalCode = (typeof COMPANY_WORK_REFUSAL_CODES)[number];

/**
 * Door refusal codes for `/atum/company/v1/*` (§6.1, §6.3, §6.5, §8, §11.2).
 */
export const COMPANY_WORK_DOOR_REFUSAL_STATUS = Object.freeze({
  authority_changed: 403,
  authority_unavailable: 503,
  not_available: 404,
  cursor_stale: 409,
  view_changed: 409,
  visibility_unavailable: 503,
  run_changed: 409,
  already_resolved: 409,
  queue_full: 429,
  bad_signature: 400,
  idempotency_conflict: 409,
  body_too_large: 413,
  contract_unsupported: 426,
  diff_forbidden: 403,
  unavailable: 503,
} as const);

export const COMPANY_WORK_DOOR_REFUSAL_CODES = [
  "authority_changed",
  "authority_unavailable",
  "not_available",
  "cursor_stale",
  "view_changed",
  "visibility_unavailable",
  "run_changed",
  "already_resolved",
  "queue_full",
  "bad_signature",
  "idempotency_conflict",
  "body_too_large",
  "contract_unsupported",
  "diff_forbidden",
  "unavailable",
] as const;
export type CompanyWorkDoorRefusalCode = (typeof COMPANY_WORK_DOOR_REFUSAL_CODES)[number];

export const COMPANY_WORK_LIMITS = Object.freeze({
  assertionLifetimeMaxSeconds: 60,
  readClockSkewPastExpSeconds: 0,
  readIatFutureSkewMaxSeconds: 30,
  mintRequestIatWindowSeconds: 60,
  ticketLifetimeSeconds: 120,
  ticketIssueIatWindowSeconds: 60,
  ticketRecoverMaxAgeSeconds: 120,
  hostProofIatWindowSeconds: 60,
  hostNonceWindowSeconds: 600,
  hostStatementTtlMs: 900_000,
  hostStatementRenewMs: 300_000,
  hostSyncCadenceSeconds: 30,
  hostSyncFreshnessMaxSeconds: 90,
  replyTextMaxUtf8Bytes: 16_384,
  diffMaxBytes: 1_048_576,
  queueMaxPerThread: 8,
  queueMaxPerActor: 3,
  runDeadlineSeconds: 86_400,
  runCallGraceSeconds: 600,
  runGrantTokenLength: 43,
  actionLedgerRetentionDays: 180,
  maxHostsPerCompanyV1: 1,
  maxProjectsPerHostV1: 1,
  listPageSize: 30,
  eventsWaitMaxSeconds: 25,
  eventsReplayMaxEvents: 128,
} as const);

// ---------------------------------------------------------------------------
// Canonical bytes & serialization helpers (§6.2, §6.4)
// ---------------------------------------------------------------------------

const utf8Encoder = new TextEncoder();

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const SHA256_HEX_RE = /^[0-9a-f]{64}$/u;
const BASE64URL_RE = /^[A-Za-z0-9_-]+$/u;
const MEMBER_REF_RE = /^[A-Za-z0-9_-]{43}$/u;
const KEY_ID_RE = /^[A-Za-z0-9_-]{43}$/u;
const P256_SIG_RE = /^[A-Za-z0-9_-]{85}[AQgw]$/u;
const GRANT_TOKEN_RE = /^[A-Za-z0-9_-]{43}$/u;
const RFC3339_RE = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z$/u;
const HTTPS_ORIGIN_RE = /^https:\/\/[a-z0-9][a-z0-9.-]{0,251}[a-z0-9](?::[0-9]{1,5})?$/u;
const OPAQUE_ID_RE = /^[A-Za-z0-9:._-]{1,256}$/u;
const VIEW_TOKEN_RE = /^[A-Za-z0-9._:-]{1,256}$/u;
const CURSOR_TOKEN_RE = /^[A-Za-z0-9_-]{8,2048}\.[A-Za-z0-9_-]{43}$/u;
const PEM_PUBLIC_KEY_RE = /^-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=\n]+\n-----END PUBLIC KEY-----$/u;
const JWT_COMPACT_RE = /^[A-Za-z0-9_-]{10,4096}\.[A-Za-z0-9_-]{10,8192}\.[A-Za-z0-9_-]{85}[AQgw]$/u;
const ASCII_PRINTABLE_RE = /^[\x20-\x7e]+$/u;
const NONCE_RE = /^[A-Za-z0-9_-]{16,128}$/u;

function assertUnicodeScalars(value: string): void {
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = value.charCodeAt(i + 1);
      if (!(next >= 0xdc00 && next <= 0xdfff)) {
        throw new TypeError("lone high surrogate in string");
      }
      i += 1;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      throw new TypeError("lone low surrogate in string");
    }
  }
}

function assertAsciiOnlyValue(value: unknown, path = "$"): void {
  if (value === null || typeof value === "boolean") return;
  if (typeof value === "number") {
    if (!Number.isSafeInteger(value)) {
      throw new TypeError(`${path}: safe integer required`);
    }
    return;
  }
  if (typeof value === "string") {
    if (value.length > 0 && !ASCII_PRINTABLE_RE.test(value)) {
      throw new TypeError(`${path}: canonical bytes allow ASCII only`);
    }
    return;
  }
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) {
      assertAsciiOnlyValue(value[i], `${path}[${i}]`);
    }
    return;
  }
  if (typeof value === "object") {
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
      if (!ASCII_PRINTABLE_RE.test(k)) {
        throw new TypeError(`${path}.${k}: non-ASCII key`);
      }
      assertAsciiOnlyValue(v, `${path}.${k}`);
    }
    return;
  }
  throw new TypeError(`${path}: unsupported type`);
}

/**
 * Deterministic fixed-key-order (lexicographical ASCII) compact JSON with zero whitespace.
 * Matches Swift `JSONEncoder` (`.sortedKeys`, `.withoutEscapingSlashes`) and Python
 * `json.dumps(..., sort_keys=True, separators=(",", ":"), ensure_ascii=False)`.
 */
export function companyWorkCanonicalJson(value: unknown): string {
  if (value === null || typeof value === "boolean") {
    return JSON.stringify(value);
  }
  if (typeof value === "number") {
    if (!Number.isSafeInteger(value)) {
      throw new TypeError("companyWorkCanonicalJson permits safe integers only");
    }
    return JSON.stringify(value);
  }
  if (typeof value === "string") {
    assertUnicodeScalars(value);
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) {
    return `[${Array.from(value, (item) => companyWorkCanonicalJson(item)).join(",")}]`;
  }
  if (typeof value === "object") {
    if (Object.getPrototypeOf(value) !== Object.prototype && Object.getPrototypeOf(value) !== null) {
      throw new TypeError("canonical JSON requires a plain object");
    }
    const record = value as Record<string, unknown>;
    const keys = Object.keys(record).sort();
    for (const key of keys) assertUnicodeScalars(key);
    return `{${keys.map((key) => `${JSON.stringify(key)}:${companyWorkCanonicalJson(record[key])}`).join(",")}}`;
  }
  throw new TypeError("unsupported value in companyWorkCanonicalJson");
}

/**
 * Exact domain-separated signed bytes for any `atum.company-work/1` signed domain:
 * `"atum.company-work.v1\0<Domain>\0"` + `companyWorkCanonicalJson(payload)`.
 */
export function companyWorkSignedBytes(domain: CompanyWorkSignedDomain, payload: unknown): Uint8Array {
  const prefix = `${COMPANY_WORK_SIGNED_DOMAIN_PREFIX}\u0000${domain}\u0000`;
  return utf8Encoder.encode(`${prefix}${companyWorkCanonicalJson(payload)}`);
}

export function companyWorkSha256Hex(input: Uint8Array | string): string {
  return sha256Hex(input);
}

export function companyWorkKeyId(spkiDer: Uint8Array): string {
  return sha256Base64Url(spkiDer);
}

export function companyWorkHomeDirSlug(homeId: string): string {
  if (!UUID_RE.test(homeId)) {
    throw new TypeError(`invalid lowercase UUID homeId: ${homeId}`);
  }
  const digest = sha256(utf8Encoder.encode(`atum.company-work\u0000${homeId}`));
  return bytesToHex(digest).slice(0, 12);
}

export function companyWorkEncodeBase64Url(bytes: Uint8Array): string {
  return encodeBase64Url(bytes);
}

export function companyWorkDecodeBase64Url(value: string): Uint8Array | null {
  return decodeBase64Url(value);
}

// ---------------------------------------------------------------------------
// Shared Zod primitives
// ---------------------------------------------------------------------------

function invariant(op: CompanyWorkSemanticRule) {
  return { "x-atum-invariants": [{ id: "cw_" + op, op }] };
}

const utcTimestamp = z.iso.datetime();
function isOrigin(value: string): boolean {
  return URL.canParse(value) && !value.includes("..");
}

const safeInt = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positiveInt = safeInt.min(1);
const uuidSchema = z.string().regex(UUID_RE);
const sha256Schema = z.string().regex(SHA256_HEX_RE);
const ed25519SignatureSchema = z.string().regex(/^[A-Za-z0-9_-]{85}[AQgw]$/u);
const memberRefSchema = z.string().length(43).regex(MEMBER_REF_RE);
const keyIdSchema = z.string().length(43).regex(KEY_ID_RE);
const p256SigSchema = z.string().length(86).regex(P256_SIG_RE);
const grantTokenSchema = z.string().length(43).regex(GRANT_TOKEN_RE);
const rfc3339Schema = z.string().regex(RFC3339_RE).refine((s) => utcTimestamp.safeParse(s).success).meta(invariant("utc_timestamp"));
const httpsOriginSchema = z.string().regex(HTTPS_ORIGIN_RE).refine(isOrigin).meta(invariant("https_origin"));
const opaqueIdSchema = z.string().regex(OPAQUE_ID_RE);
const viewTokenSchema = z.string().regex(VIEW_TOKEN_RE);
const cursorTokenSchema = z.string().regex(CURSOR_TOKEN_RE);
const pemPublicKeySchema = z.string().check(utf16Min(64)).check(utf16Max(4096)).regex(PEM_PUBLIC_KEY_RE);
const jwtCompactSchema = z.string().regex(JWT_COMPACT_RE);
const nonceSchema = z.string().regex(NONCE_RE);

export const CompanyWorkRoleSchema = z.enum(COMPANY_WORK_ROLES);
export const CompanyWorkAuthoritySchema = z.enum(COMPANY_WORK_AUTHORITIES);
export const CompanyWorkClientKindSchema = z.enum(COMPANY_WORK_CLIENT_KINDS);
export const CompanyWorkKeyPurposeSchema = z.enum(COMPANY_WORK_KEY_PURPOSES);
export const CompanyWorkEnabledActionKindSchema = z.enum(COMPANY_WORK_ENABLED_ACTION_KINDS);
export const CompanyWorkReservedActionKindSchema = z.enum(COMPANY_WORK_RESERVED_ACTION_KINDS);
export const CompanyWorkActionKindSchema = z.enum(COMPANY_WORK_ALL_ACTION_KINDS);
export const CompanyWorkDesignationStateSchema = z.enum(COMPANY_WORK_DESIGNATION_STATES);
export const CompanyWorkSuspendReasonSchema = z.enum(COMPANY_WORK_SUSPEND_REASONS);
export const CompanyWorkTicketStateSchema = z.enum(COMPANY_WORK_TICKET_STATES);
export const CompanyWorkRunStateSchema = z.enum(COMPANY_WORK_RUN_STATES);
export const CompanyWorkCleanupKindSchema = z.enum(COMPANY_WORK_CLEANUP_KINDS);
export const CompanyWorkCleanupStateSchema = z.enum(COMPANY_WORK_CLEANUP_STATES);
export const CompanyWorkCleanupResultSchema = z.enum(COMPANY_WORK_CLEANUP_RESULTS);
export const CompanyWorkCleanupStatusSchema = z.enum(COMPANY_WORK_CLEANUP_STATUSES);
export const CompanyWorkFundingStateSchema = z.enum(COMPANY_WORK_FUNDING_STATES);
export const CompanyWorkSpendStateSchema = z.enum(COMPANY_WORK_SPEND_STATES);
export const CompanyWorkHostProofOpSchema = z.enum(COMPANY_WORK_HOST_PROOF_OPS);
export const CompanyWorkRefusalCodeSchema = z.enum(COMPANY_WORK_REFUSAL_CODES);
export const CompanyWorkDoorRefusalCodeSchema = z.enum(COMPANY_WORK_DOOR_REFUSAL_CODES);

export const CompanyWorkDesignationRefSchema = z.strictObject({
  id: uuidSchema,
  epoch: positiveInt,
  agen: safeInt,
});
export type CompanyWorkDesignationRef = z.infer<typeof CompanyWorkDesignationRefSchema>;

export const CompanyWorkDesignationEpochRefSchema = z.strictObject({
  id: uuidSchema,
  epoch: positiveInt,
});
export type CompanyWorkDesignationEpochRef = z.infer<typeof CompanyWorkDesignationEpochRefSchema>;

export const CompanyWorkHostRefSchema = z.strictObject({
  id: uuidSchema,
  epoch: positiveInt,
  link: positiveInt,
});
export type CompanyWorkHostRef = z.infer<typeof CompanyWorkHostRefSchema>;

export const CompanyWorkEcP256JwkSchema = z.strictObject({
  kty: z.literal("EC"),
  crv: z.literal("P-256"),
  x: z.string().length(43).regex(BASE64URL_RE),
  y: z.string().length(43).regex(BASE64URL_RE),
});
export type CompanyWorkEcP256Jwk = z.infer<typeof CompanyWorkEcP256JwkSchema>;

// ---------------------------------------------------------------------------
// Capability profile (§10.4 & spec/mobile-native-api/v1.7)
// ---------------------------------------------------------------------------

/**
 * `allowOnce` is strictly `false` in v1 per binding Gate G-ACP HOLD decision.
 */
export const CompanyWorkCapabilityEntrySchema = z.strictObject({
  contract: z.literal(COMPANY_WORK_CONTRACT),
  entitled: z.boolean(),
  enabled: z.boolean(),
  allowOnce: z.literal(false),
});
export type CompanyWorkCapabilityEntry = z.infer<typeof CompanyWorkCapabilityEntrySchema>;

export const CompanyWorkCapabilitiesResponseSchema = z.strictObject({
  schemaVersion: z.literal(1),
  companies: z.record(uuidSchema, CompanyWorkCapabilityEntrySchema),
});
export type CompanyWorkCapabilitiesResponse = z.infer<typeof CompanyWorkCapabilitiesResponseSchema>;

export type CompanyCapabilitiesProfileInput = {
  companyWorkHeader: string | null;
  companyInvitesHeader: string | null;
  wireHeader: string | null;
  flagEnabled: boolean;
  /** Map of active company memberships for caller: companyId -> { entitled, enabled, lookupFailed? } */
  memberships: Readonly<
    Record<string, { entitled: boolean; enabled: boolean; lookupFailed?: boolean } | null>
  >;
};

export type CompanyCapabilitiesProfileResult =
  | { kind: "conflict_400"; status: 400; error: "company_work_invites_header_conflict" }
  | { kind: "legacy_unchanged" }
  | { kind: "company_work"; status: 200; body: CompanyWorkCapabilitiesResponse };

/**
 * Reference evaluator for §10.4 & §16 F-1..F-4 `GET /api/matrix/v1/company-capabilities`
 * header precedence and response rules.
 */
export function evaluateCompanyCapabilitiesProfile(
  input: CompanyCapabilitiesProfileInput,
): CompanyCapabilitiesProfileResult {
  if (input.companyWorkHeader === null) {
    return { kind: "legacy_unchanged" };
  }
  if (input.companyInvitesHeader !== null) {
    return {
      kind: "conflict_400",
      status: 400,
      error: "company_work_invites_header_conflict",
    };
  }
  if (input.companyWorkHeader !== COMPANY_WORK_CAPABILITY_HEADER_VALUE) {
    return { kind: "company_work", status: 200, body: { schemaVersion: 1, companies: {} } };
  }
  if (!input.flagEnabled) {
    return { kind: "company_work", status: 200, body: { schemaVersion: 1, companies: {} } };
  }
  const companies: Record<string, CompanyWorkCapabilityEntry> = {};
  for (const companyId of Object.keys(input.memberships).sort()) {
    const entry = input.memberships[companyId];
    if (!entry || entry.lookupFailed || !UUID_RE.test(companyId)
      || typeof entry.entitled !== "boolean" || typeof entry.enabled !== "boolean") continue;
    companies[companyId] = {
      contract: COMPANY_WORK_CONTRACT,
      entitled: entry.entitled,
      enabled: entry.enabled,
      allowOnce: false,
    };
  }
  return {
    kind: "company_work",
    status: 200,
    body: { schemaVersion: 1, companies },
  };
}

// ---------------------------------------------------------------------------
// Canonical Action Bytes (§6.2) — Reply, Deny, Stop + Reserved AllowOnce, Answer
// ---------------------------------------------------------------------------

const actionCommonFields = {
  actionId: uuidSchema,
  company: uuidSchema,
  designation: CompanyWorkDesignationRefSchema,
  host: CompanyWorkHostRefSchema,
  env: uuidSchema,
  cgen: safeInt,
  inc: positiveInt,
  thread: opaqueIdSchema,
  iat: safeInt,
  exp: safeInt,
};

function enforceActionLifetime(value: { iat: number; exp: number }, ctx: z.RefinementCtx): void {
  if (value.exp !== value.iat + COMPANY_WORK_LIMITS.ticketLifetimeSeconds) {
    ctx.addIssue({
      code: "custom",
      path: ["exp"],
      message: "exp must equal iat + 120",
    });
  }
}

export const CompanyWorkActionIdentityClientSchema = z.strictObject({
  id: uuidSchema,
  epoch: positiveInt,
  keyPurpose: z.literal("identity"),
  jkt: keyIdSchema,
});

export const CompanyWorkActionApprovalClientSchema = z.strictObject({
  id: uuidSchema,
  epoch: positiveInt,
  keyPurpose: z.literal("approval"),
  jkt: keyIdSchema,
});

export const CompanyWorkReplyActionSchema = z
  .strictObject({
    ...actionCommonFields,
    client: CompanyWorkActionIdentityClientSchema,
    messageId: uuidSchema,
    textSha256: sha256Schema,
  })
  .superRefine(enforceActionLifetime);
export type CompanyWorkReplyAction = z.infer<typeof CompanyWorkReplyActionSchema>;

export const CompanyWorkDenyActionSchema = z
  .strictObject({
    ...actionCommonFields,
    client: CompanyWorkActionIdentityClientSchema,
    request: opaqueIdSchema,
    evidenceSha256: sha256Schema.nullable(),
    cause: z.enum(["user", "prompt_cancelled"]).nullable(),
  })
  .superRefine(enforceActionLifetime);
export type CompanyWorkDenyAction = z.infer<typeof CompanyWorkDenyActionSchema>;

export const CompanyWorkStopActionSchema = z
  .strictObject({
    ...actionCommonFields,
    client: CompanyWorkActionIdentityClientSchema,
    run: opaqueIdSchema,
  })
  .superRefine(enforceActionLifetime);
export type CompanyWorkStopAction = z.infer<typeof CompanyWorkStopActionSchema>;

/**
 * RESERVED / NOT ENABLED in v1 per G-ACP HOLD (`kind_not_enabled` 403).
 * Uses `keyPurpose: "approval"` when enabled in v1.1+.
 */
export const CompanyWorkReservedAllowOnceActionSchema = z
  .strictObject({
    ...actionCommonFields,
    client: CompanyWorkActionApprovalClientSchema,
    request: opaqueIdSchema,
    evidenceSha256: sha256Schema,
    cause: z.literal("user").nullable(),
  })
  .superRefine(enforceActionLifetime);
export type CompanyWorkReservedAllowOnceAction = z.infer<
  typeof CompanyWorkReservedAllowOnceActionSchema
>;

/**
 * RESERVED / NOT ENABLED in v1 per G-ACP HOLD (`kind_not_enabled` 403).
 */
export const CompanyWorkReservedAnswerActionSchema = z
  .strictObject({
    ...actionCommonFields,
    client: CompanyWorkActionIdentityClientSchema,
    request: opaqueIdSchema,
    answersSha256: sha256Schema,
  })
  .superRefine(enforceActionLifetime);
export type CompanyWorkReservedAnswerAction = z.infer<
  typeof CompanyWorkReservedAnswerActionSchema
>;

const ACTION_SCHEMA_BY_KIND = {
  Reply: CompanyWorkReplyActionSchema,
  Deny: CompanyWorkDenyActionSchema,
  Stop: CompanyWorkStopActionSchema,
  AllowOnce: CompanyWorkReservedAllowOnceActionSchema,
  Answer: CompanyWorkReservedAnswerActionSchema,
} as const;

export function companyWorkActionBytes<K extends CompanyWorkActionKind>(
  kind: K,
  payload: z.input<(typeof ACTION_SCHEMA_BY_KIND)[K]>,
): { bytes: Uint8Array; utf8: string; sha256: string; enabled: boolean } {
  const parsed = ACTION_SCHEMA_BY_KIND[kind].parse(payload);
  assertAsciiOnlyValue(parsed, kind);
  const utf8 = `${COMPANY_WORK_SIGNED_DOMAIN_PREFIX}\u0000${kind}\u0000${companyWorkCanonicalJson(parsed)}`;
  const bytes = utf8Encoder.encode(utf8);
  return {
    bytes,
    utf8,
    sha256: sha256Hex(bytes),
    enabled: (COMPANY_WORK_ENABLED_ACTION_KINDS as readonly string[]).includes(kind),
  };
}

// ---------------------------------------------------------------------------
// Host Proof (§6.4)
// ---------------------------------------------------------------------------

export const CompanyWorkHostProofPayloadSchema = z.strictObject({
  op: CompanyWorkHostProofOpSchema,
  deviceServiceId: uuidSchema,
  enrollmentEpoch: positiveInt,
  designation: CompanyWorkDesignationEpochRefSchema,
  linkEpoch: positiveInt,
  bodySha256: sha256Schema,
  nonce: nonceSchema,
  iat: safeInt,
});
export type CompanyWorkHostProofPayload = z.infer<typeof CompanyWorkHostProofPayloadSchema>;

export const CompanyWorkHostProofEnvelopeSchema = z.strictObject({
  proof: CompanyWorkHostProofPayloadSchema,
  signature: p256SigSchema,
});
export type CompanyWorkHostProofEnvelope = z.infer<typeof CompanyWorkHostProofEnvelopeSchema>;

export function companyWorkHostProofBytes(
  payload: z.input<typeof CompanyWorkHostProofPayloadSchema>,
): { bytes: Uint8Array; utf8: string; sha256: string } {
  const parsed = CompanyWorkHostProofPayloadSchema.parse(payload);
  assertAsciiOnlyValue(parsed, "HostOp");
  const utf8 = `${COMPANY_WORK_SIGNED_DOMAIN_PREFIX}\u0000HostOp\u0000${companyWorkCanonicalJson(parsed)}`;
  const bytes = utf8Encoder.encode(utf8);
  return {
    bytes,
    utf8,
    sha256: sha256Hex(bytes),
  };
}

// ---------------------------------------------------------------------------
// Read Assertion & Ticket JWTs (§6.1, §6.3)
// ---------------------------------------------------------------------------

export const CompanyWorkJwtHeaderSchema = z.strictObject({
  alg: z.literal("EdDSA"),
  typ: z.literal(COMPANY_WORK_ASSERTION_TYP),
  kid: keyIdSchema,
});
export type CompanyWorkJwtHeader = z.infer<typeof CompanyWorkJwtHeaderSchema>;

export const CompanyWorkJwtClientSchema = z.strictObject({
  kind: CompanyWorkClientKindSchema,
  id: uuidSchema,
  epoch: positiveInt,
  jkt: keyIdSchema,
});
export type CompanyWorkJwtClient = z.infer<typeof CompanyWorkJwtClientSchema>;

export const CompanyWorkReadAssertionClaimsSchema = z
  .strictObject({
    iss: httpsOriginSchema,
    aud: z
      .string()
      .regex(/^atum-company-work:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u),
    sub: memberRefSchema,
    iat: safeInt,
    exp: safeInt,
    jti: uuidSchema,
    space: z.literal("company"),
    purpose: z.literal("read"),
    company: uuidSchema,
    cgen: safeInt,
    inc: positiveInt,
    host: CompanyWorkHostRefSchema,
    designation: CompanyWorkDesignationRefSchema,
    env: uuidSchema,
    authority: CompanyWorkAuthoritySchema,
    client: CompanyWorkJwtClientSchema,
  })
  .superRefine((value, ctx) => {
    if (value.aud !== `atum-company-work:${value.host.id}`) {
      ctx.addIssue({
        code: "custom",
        path: ["aud"],
        message: "aud must equal atum-company-work:<host.id>",
      });
    }
    if (
      value.exp <= value.iat
      || value.exp - value.iat > COMPANY_WORK_LIMITS.assertionLifetimeMaxSeconds
    ) {
      ctx.addIssue({
        code: "custom",
        path: ["exp"],
        message: "read assertion lifetime must be 1..60 seconds",
      });
    }
  });
export type CompanyWorkReadAssertionClaims = z.infer<typeof CompanyWorkReadAssertionClaimsSchema>;

export const CompanyWorkTicketActorSchema = z.strictObject({
  ref: memberRefSchema,
  role: CompanyWorkRoleSchema,
  authority: z.enum(["reply", "approve"]),
});
export type CompanyWorkTicketActor = z.infer<typeof CompanyWorkTicketActorSchema>;

// DER SubjectPublicKeyInfo prefix for id-ecPublicKey / prime256v1, uncompressed point.
// Key import and signature verification remain the responsibility of the verifier.
const p256SpkiPrefix = decodeBase64Url("MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE")!;
function ticketKeyMatches({ jwk, jkt }: { jwk: CompanyWorkEcP256Jwk; jkt: string }): boolean {
  const x = decodeBase64Url(jwk.x);
  const y = decodeBase64Url(jwk.y);
  return x?.length === 32 && y?.length === 32
    && companyWorkKeyId(new Uint8Array([...p256SpkiPrefix, ...x, ...y])) === jkt;
}

export const CompanyWorkTicketClaimsSchema = z
  .strictObject({
    iss: httpsOriginSchema,
    aud: z
      .string()
      .regex(/^atum-company-work:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u),
    sub: memberRefSchema,
    iat: safeInt,
    exp: safeInt,
    jti: uuidSchema,
    space: z.literal("company"),
    purpose: CompanyWorkEnabledActionKindSchema,
    company: uuidSchema,
    cgen: safeInt,
    inc: positiveInt,
    host: CompanyWorkHostRefSchema,
    designation: CompanyWorkDesignationRefSchema,
    env: uuidSchema,
    authority: z.enum(["reply", "approve"]),
    client: CompanyWorkJwtClientSchema,
    act: z.strictObject({
      ticket: uuidSchema,
      actionId: uuidSchema,
      digest: sha256Schema,
    }),
    actor: CompanyWorkTicketActorSchema,
    cnf: z.strictObject({
      purpose: z.literal("identity"),
      jkt: keyIdSchema,
      jwk: CompanyWorkEcP256JwkSchema,
    }),
    stampedAt: rfc3339Schema,
  })
  .superRefine((value, ctx) => {
    if (value.aud !== `atum-company-work:${value.host.id}`) {
      ctx.addIssue({
        code: "custom",
        path: ["aud"],
        message: "aud must equal atum-company-work:<host.id>",
      });
    }
    if (value.exp !== value.iat + COMPANY_WORK_LIMITS.ticketLifetimeSeconds) {
      ctx.addIssue({
        code: "custom",
        path: ["exp"],
        message: "ticket exp must equal iat + 120",
      });
    }
    if (!ticketKeyMatches(value.cnf)) {
      ctx.addIssue({ code: "custom", path: ["cnf", "jwk"], message: "JWK does not match its SPKI key ID" });
    }
    if (value.actor.authority !== value.authority) {
      ctx.addIssue({ code: "custom", path: ["actor", "authority"], message: "inconsistent ticket authority" });
    }
    if (value.cnf.jkt !== value.client.jkt) {
      ctx.addIssue({
        code: "custom",
        path: ["cnf", "jkt"],
        message: "cnf.jkt must equal client.jkt",
      });
    }
    if (value.actor.ref !== value.sub) {
      ctx.addIssue({
        code: "custom",
        path: ["actor", "ref"],
        message: "actor.ref must equal sub",
      });
    }
  });
export type CompanyWorkTicketClaims = z.infer<typeof CompanyWorkTicketClaimsSchema>;

// Structural conformance only. This does not establish authenticity, freshness,
// issuer trust, or the existence of a redeemable ticket on Platform.
function decodedCompanyClaims(token: string) {
  if (!JWT_COMPACT_RE.test(token)) return null;
  try {
    const [header, payload] = token.split(".");
    const decoder = new TextDecoder("utf-8", { fatal: true });
    const parse = (segment: string) => JSON.parse(decoder.decode(decodeBase64Url(segment)!));
    if (!CompanyWorkJwtHeaderSchema.safeParse(parse(header!)).success) return null;
    const claims = parse(payload!);
    const parsed = claims.purpose === "read"
      ? CompanyWorkReadAssertionClaimsSchema.safeParse(claims)
      : CompanyWorkTicketClaimsSchema.safeParse(claims);
    return parsed.success ? parsed.data : null;
  } catch {
    return null;
  }
}

function mintMatches(v: { assertion: string; expiresAt: number }): boolean {
  const c = decodedCompanyClaims(v.assertion);
  return c?.purpose === "read" && c.exp === v.expiresAt;
}

function issuedTicketMatches(v: { ticket: string; ticketId: string; actionId: string; digest: string; kind: string; expiresAt: number; stampedAt: string }): boolean {
  const c = decodedCompanyClaims(v.ticket);
  return !!c && c.purpose !== "read" && c.purpose === v.kind && c.act.ticket === v.ticketId
    && c.act.actionId === v.actionId && c.act.digest === v.digest && c.exp === v.expiresAt && c.stampedAt === v.stampedAt;
}

// A refinement can run after a continuable Zod issue (such as an out-of-range
// counter). Invalid JSON scalars must fail validation without throwing from safeParse.
function matchesCanonicalDigest(digest: string, value: unknown, domain?: CompanyWorkSignedDomain): boolean {
  try {
    return digest === sha256Hex(domain ? companyWorkSignedBytes(domain, value) : companyWorkCanonicalJson(value));
  } catch {
    return false;
  }
}

function doorTicketMatches(v: { ticket: string; action: CompanyWorkReplyAction | CompanyWorkDenyAction | CompanyWorkStopAction }): boolean {
  const c = decodedCompanyClaims(v.ticket);
  const a = v.action;
  const kind = "messageId" in a ? "Reply" : "run" in a ? "Stop" : "Deny";
  return c?.purpose === kind && c.act.actionId === a.actionId
    && matchesCanonicalDigest(c.act.digest, a, kind)
    && c.company === a.company && c.env === a.env && c.cgen === a.cgen && c.inc === a.inc
    && c.client.id === a.client.id && c.client.epoch === a.client.epoch && c.client.jkt === a.client.jkt
    && c.host.id === a.host.id && c.host.epoch === a.host.epoch && c.host.link === a.host.link
    && c.designation.id === a.designation.id && c.designation.epoch === a.designation.epoch
    && c.designation.agen === a.designation.agen;
}

export type CompanyWorkReadAssertionContext = {
  expectedIssuer: string;
  expectedCompany: string;
  expectedHostId: string;
  expectedHostEpoch: number;
  expectedHostLink: number;
  expectedEnv: string;
  syncedDesignationId: string;
  syncedDesignationEpoch: number;
  syncedAgen: number;
  /** Platform-time seconds derived from sync serverTime */
  platformNowSeconds: number;
  /** Age of last successful sync in seconds; null if never synced */
  lastSyncAgeSeconds: number | null;
};

export type CompanyWorkReadAssertionCheckResult =
  | { ok: true; claims: CompanyWorkReadAssertionClaims }
  | {
      ok: false;
      reason:
        | "invalid_header"
        | "invalid_claims"
        | "sync_stale"
        | "wrong_issuer"
        | "wrong_company"
        | "wrong_host"
        | "wrong_host_epoch"
        | "wrong_host_link"
        | "wrong_environment"
        | "wrong_designation"
        | "authority_changed"
        | "sync_required"
        | "expired"
        | "not_yet_valid";
    };

/**
 * Pure conformance evaluator for §6.1 Company Read Assertion rules (after EdDSA check):
 * - Host sync must be fresh (<= 90s); without a fresh sync nothing is served.
 * - ZERO tolerance past `exp` on Platform time (`platformNowSeconds >= claims.exp` -> expired).
 * - `iat` accepted at most 30s ahead (`claims.iat > platformNowSeconds + 30` -> not_yet_valid).
 * - Host compares `designation.id`, `designation.epoch`, and `agen` (NEVER `cgen`):
 *   lower -> `authority_changed`, higher -> `sync_required`.
 */
export function checkCompanyWorkReadAssertionConformance(
  headerInput: unknown,
  claimsInput: unknown,
  ctx: CompanyWorkReadAssertionContext,
): CompanyWorkReadAssertionCheckResult {
  if (
    !Number.isFinite(ctx.platformNowSeconds)
    || !Number.isFinite(ctx.lastSyncAgeSeconds)
    || ctx.lastSyncAgeSeconds === null
    || ctx.lastSyncAgeSeconds < 0
    || ctx.lastSyncAgeSeconds > COMPANY_WORK_LIMITS.hostSyncFreshnessMaxSeconds
  ) {
    return { ok: false, reason: "sync_stale" };
  }
  const header = CompanyWorkJwtHeaderSchema.safeParse(headerInput);
  if (!header.success) return { ok: false, reason: "invalid_header" };
  const parsed = CompanyWorkReadAssertionClaimsSchema.safeParse(claimsInput);
  if (!parsed.success) return { ok: false, reason: "invalid_claims" };
  const claims = parsed.data;
  if (claims.iss !== ctx.expectedIssuer) return { ok: false, reason: "wrong_issuer" };
  if (claims.company !== ctx.expectedCompany) return { ok: false, reason: "wrong_company" };
  if (claims.host.id !== ctx.expectedHostId) return { ok: false, reason: "wrong_host" };
  if (claims.host.epoch !== ctx.expectedHostEpoch) return { ok: false, reason: "wrong_host_epoch" };
  if (claims.host.link !== ctx.expectedHostLink) return { ok: false, reason: "wrong_host_link" };
  if (claims.env !== ctx.expectedEnv) return { ok: false, reason: "wrong_environment" };
  if (claims.designation.id !== ctx.syncedDesignationId) {
    return { ok: false, reason: "wrong_designation" };
  }
  if (!Number.isSafeInteger(ctx.syncedDesignationEpoch) || !Number.isSafeInteger(ctx.syncedAgen)) {
    return { ok: false, reason: "sync_stale" };
  }
  if (claims.designation.epoch < ctx.syncedDesignationEpoch) {
    return { ok: false, reason: "authority_changed" };
  }
  if (claims.designation.epoch > ctx.syncedDesignationEpoch) {
    return { ok: false, reason: "sync_required" };
  }
  if (claims.designation.agen < ctx.syncedAgen) {
    return { ok: false, reason: "authority_changed" };
  }
  if (claims.designation.agen > ctx.syncedAgen) {
    return { ok: false, reason: "sync_required" };
  }
  if (ctx.platformNowSeconds >= claims.exp) return { ok: false, reason: "expired" };
  if (claims.iat > ctx.platformNowSeconds + COMPANY_WORK_LIMITS.readIatFutureSkewMaxSeconds) {
    return { ok: false, reason: "not_yet_valid" };
  }
  return { ok: true, claims };
}

// ---------------------------------------------------------------------------
// Role & Permission Matrix (§5.1–§5.3)
// ---------------------------------------------------------------------------

export const COMPANY_WORK_MATRIX_ACTIONS = [
  "configure_work_and_spend",
  "designate_and_release_host",
  "set_member_authority",
  "change_project_audience",
  "see_host_card_and_project",
  "list_and_read_threads",
  "read_diff_desktop",
  "read_diff_ios",
  "reply",
  "deny_request",
  "stop_run",
  "allow_once",
  "answer_question",
  "host_only_controls",
  "create_remote_thread_or_project",
] as const;
export type CompanyWorkMatrixAction = (typeof COMPANY_WORK_MATRIX_ACTIONS)[number];

export type CompanyWorkCallerProfile = {
  principalKind: "human" | "agent";
  humanActive: boolean;
  companyOpen: boolean;
  membershipState: "active" | "invited" | "revoking" | "removed" | "none";
  role: CompanyWorkRole | null;
  onProject: boolean;
  designationActive: boolean;
  workSwitchOn: boolean;
  memberAuthority: CompanyWorkAuthority;
};

export type CompanyWorkActionVerdict =
  | { allowed: true; effectiveAuthority: CompanyWorkAuthority | null }
  | {
      allowed: false;
      reason:
        | "not_member"
        | "no_project"
        | "authority_denied"
        | "kind_not_enabled"
        | "host_only"
        | "not_in_v1"
        | "diff_forbidden"
        | "host_suspended";
    };

/**
 * Exact §5.1 effective authority computation (`atum_private.company_work_authority`).
 */
export function computeCompanyWorkEffectiveAuthority(
  caller: CompanyWorkCallerProfile,
): CompanyWorkAuthority | null {
  if (caller.principalKind !== "human" || !caller.humanActive || !caller.companyOpen) return null;
  if (caller.membershipState !== "active" || caller.role === null) return null;
  if (!caller.designationActive || !caller.workSwitchOn) return null;
  if (!caller.onProject) return null;
  if (caller.role === "owner" || caller.role === "admin") return "approve";
  return caller.memberAuthority;
}

/**
 * Exact §5.3 matrix evaluator (with `approve` inert = `reply` in v1 per G-ACP HOLD).
 */
export function evaluateCompanyWorkMatrixAction(
  caller: CompanyWorkCallerProfile,
  action: CompanyWorkMatrixAction,
): CompanyWorkActionVerdict {
  if (
    caller.principalKind !== "human"
    || !caller.humanActive
    || !caller.companyOpen
    || caller.membershipState !== "active"
    || caller.role === null
  ) {
    return { allowed: false, reason: "not_member" };
  }
  const isAdmin = caller.role === "owner" || caller.role === "admin";
  if (action === "configure_work_and_spend" || action === "set_member_authority" || action === "change_project_audience") {
    return isAdmin ? { allowed: true, effectiveAuthority: null } : { allowed: false, reason: "authority_denied" };
  }
  if (action === "designate_and_release_host") {
    if (!isAdmin) return { allowed: false, reason: "authority_denied" };
    if (!caller.onProject) return { allowed: false, reason: "no_project" };
    return { allowed: true, effectiveAuthority: null };
  }
  if (action === "allow_once" || action === "answer_question") {
    return { allowed: false, reason: "kind_not_enabled" };
  }
  if (action === "host_only_controls") {
    return { allowed: false, reason: "host_only" };
  }
  if (action === "create_remote_thread_or_project") {
    return { allowed: false, reason: "not_in_v1" };
  }
  if (!caller.onProject) {
    return { allowed: false, reason: "no_project" };
  }
  if (!caller.workSwitchOn || !caller.designationActive) {
    return { allowed: false, reason: "host_suspended" };
  }
  const eff = computeCompanyWorkEffectiveAuthority(caller);
  if (!eff) return { allowed: false, reason: "authority_denied" };
  if (action === "read_diff_ios") {
    return { allowed: false, reason: "diff_forbidden" };
  }
  if (action === "see_host_card_and_project" || action === "list_and_read_threads" || action === "read_diff_desktop") {
    return { allowed: true, effectiveAuthority: eff };
  }
  if ((action === "reply" || action === "deny_request" || action === "stop_run")
    && (eff === "reply" || eff === "approve")) {
    return { allowed: true, effectiveAuthority: eff };
  }
  return { allowed: false, reason: "authority_denied" };
}

// ---------------------------------------------------------------------------
// Platform Teammate Routes (§10.2)
// ---------------------------------------------------------------------------

export const CompanyWorkSpendSummarySchema = z.strictObject({
  state: CompanyWorkSpendStateSchema,
  fundingEnabled: z.boolean(),
  payerStopped: z.boolean(),
});

export const CompanyWorkHostCardSchema = z.strictObject({
  designationId: uuidSchema,
  designationEpoch: positiveInt,
  agen: safeInt,
  homeId: uuidSchema,
  companyProjectId: uuidSchema,
  projectName: z.string().min(1).max(256),
  state: CompanyWorkDesignationStateSchema,
  suspendReason: CompanyWorkSuspendReasonSchema.nullable(),
  eraseAuthorized: z.boolean(),
  memberAuthority: CompanyWorkAuthoritySchema,
  lastSyncAt: rfc3339Schema.nullable(),
  online: z.boolean(),
  endpoint: httpsOriginSchema.nullable(),
});

export const CompanyWorkSummaryResponseSchema = z.strictObject({
  companyId: uuidSchema,
  contract: z.literal(COMPANY_WORK_CONTRACT),
  workEnabled: z.boolean(),
  allowOnce: z.literal(false),
  callerRole: CompanyWorkRoleSchema,
  callerAuthority: CompanyWorkAuthoritySchema.nullable(),
  projectAccess: z.enum(["on_project", "none_for_you"]),
  spend: CompanyWorkSpendSummarySchema.nullable(),
  host: CompanyWorkHostCardSchema.nullable(),
}).refine(summaryVisible, "host, authority or spend is outside caller scope").meta(invariant("summary_scope"));

function summaryVisible(value: { callerRole: string; spend: unknown; projectAccess: string; host: z.infer<typeof CompanyWorkHostCardSchema> | null; callerAuthority: string | null; workEnabled: boolean }): boolean {
  if (value.callerRole === "member" && value.spend !== null) return false;
  if (value.projectAccess === "none_for_you" && value.host !== null) return false;
  if (value.callerAuthority === null) return true;
  return value.workEnabled && value.host?.state === "active"
    && value.callerAuthority === (value.callerRole === "member" ? value.host.memberAuthority : "approve");
}
export type CompanyWorkSummaryResponse = z.infer<typeof CompanyWorkSummaryResponseSchema>;

export const CompanyWorkSettingsRequestSchema = z.strictObject({
  enabled: z.boolean(),
});
export type CompanyWorkSettingsRequest = z.infer<typeof CompanyWorkSettingsRequestSchema>;

export const CompanyWorkSettingsResponseSchema = z.strictObject({
  companyId: uuidSchema,
  enabled: z.boolean(),
  revision: positiveInt,
  setAt: rfc3339Schema,
});
export type CompanyWorkSettingsResponse = z.infer<typeof CompanyWorkSettingsResponseSchema>;

export const CompanyWorkHostAuthorityRequestSchema = z.strictObject({
  memberAuthority: CompanyWorkAuthoritySchema,
});
export type CompanyWorkHostAuthorityRequest = z.infer<typeof CompanyWorkHostAuthorityRequestSchema>;

export const CompanyWorkHostAuthorityResponseSchema = z.strictObject({
  designationId: uuidSchema,
  designationEpoch: positiveInt,
  agen: positiveInt,
  memberAuthority: CompanyWorkAuthoritySchema,
  updatedAt: rfc3339Schema,
});
export type CompanyWorkHostAuthorityResponse = z.infer<
  typeof CompanyWorkHostAuthorityResponseSchema
>;

export const CompanyWorkHostReleaseResponseSchema = z.strictObject({
  designationId: uuidSchema,
  designationEpoch: positiveInt,
  state: z.literal("released"),
  transition: positiveInt,
  cleanupKind: z.literal("seal"),
  releasedAt: rfc3339Schema,
});
export type CompanyWorkHostReleaseResponse = z.infer<typeof CompanyWorkHostReleaseResponseSchema>;

export const CompanyWorkHostAbandonRequestSchema = z.strictObject({
  designationId: uuidSchema,
});
export type CompanyWorkHostAbandonRequest = z.infer<typeof CompanyWorkHostAbandonRequestSchema>;

export const CompanyWorkHostAbandonResponseSchema = z.strictObject({
  designationId: uuidSchema,
  designationEpoch: positiveInt,
  state: z.literal("abandoned"),
  eraseAuthorized: z.literal(true),
  transition: positiveInt,
  cleanupKind: z.literal("erase"),
  abandonedAt: rfc3339Schema,
});
export type CompanyWorkHostAbandonResponse = z.infer<typeof CompanyWorkHostAbandonResponseSchema>;

export const CompanyWorkHostEraseRequestSchema = z.strictObject({
  designationId: uuidSchema,
});
export type CompanyWorkHostEraseRequest = z.infer<typeof CompanyWorkHostEraseRequestSchema>;

export const CompanyWorkHostEraseResponseSchema = z.strictObject({
  designationId: uuidSchema,
  designationEpoch: positiveInt,
  state: z.enum(["released", "suspended"]),
  eraseAuthorized: z.literal(true),
  eraseAuthorizedAt: rfc3339Schema,
  transition: positiveInt,
  cleanupKind: z.literal("erase"),
});
export type CompanyWorkHostEraseResponse = z.infer<typeof CompanyWorkHostEraseResponseSchema>;

export const CompanyWorkMintBodySchema = z.strictObject({
  company: uuidSchema,
  designation: uuidSchema,
  client: z.strictObject({
    id: uuidSchema,
    epoch: positiveInt,
  }),
  iat: safeInt,
  nonce: nonceSchema,
});
export type CompanyWorkMintBody = z.infer<typeof CompanyWorkMintBodySchema>;

export const CompanyWorkMintRequestSchema = z.strictObject({
  body: CompanyWorkMintBodySchema,
  sig: p256SigSchema,
});
export type CompanyWorkMintRequest = z.infer<typeof CompanyWorkMintRequestSchema>;

export const CompanyWorkMintResponseSchema = z.strictObject({
  assertion: jwtCompactSchema,
  expiresAt: safeInt,
  endpoint: httpsOriginSchema,
}).refine(mintMatches, "invalid company read assertion").meta(invariant("mint_claims"));
export type CompanyWorkMintResponse = z.infer<typeof CompanyWorkMintResponseSchema>;

export const CompanyWorkTicketIssueRequestSchema = z.union([
  z.strictObject({
    kind: z.literal("Reply"),
    action: CompanyWorkReplyActionSchema,
    sig: p256SigSchema,
  }),
  z.strictObject({
    kind: z.literal("Deny"),
    action: CompanyWorkDenyActionSchema,
    sig: p256SigSchema,
  }),
  z.strictObject({
    kind: z.literal("Stop"),
    action: CompanyWorkStopActionSchema,
    sig: p256SigSchema,
  }),
]);
export type CompanyWorkTicketIssueRequest = z.infer<typeof CompanyWorkTicketIssueRequestSchema>;

export const CompanyWorkTicketIssueResponseSchema = z.strictObject({
  ticket: jwtCompactSchema,
  ticketId: uuidSchema,
  actionId: uuidSchema,
  kind: CompanyWorkEnabledActionKindSchema,
  digest: sha256Schema,
  expiresAt: safeInt,
  stampedAt: rfc3339Schema,
  endpoint: httpsOriginSchema,
}).refine(issuedTicketMatches, "inconsistent issued ticket").meta(invariant("issued_ticket"));
export type CompanyWorkTicketIssueResponse = z.infer<typeof CompanyWorkTicketIssueResponseSchema>;

export const CompanyWorkActionAttributionEntrySchema = z.strictObject({
  ticketId: uuidSchema,
  actionId: uuidSchema,
  kind: CompanyWorkEnabledActionKindSchema,
  actorRef: memberRefSchema.nullable(),
  actorErased: z.boolean(),
  role: CompanyWorkRoleSchema,
  authority: CompanyWorkAuthoritySchema,
  clientKind: CompanyWorkClientKindSchema,
  state: CompanyWorkTicketStateSchema,
  issuedAt: rfc3339Schema,
  redeemedAt: rfc3339Schema.nullable(),
  settledAt: rfc3339Schema.nullable(),
  hostReportedOutcome: z
    .enum([
      "started",
      "queued",
      "denied",
      "stopped",
      "already_resolved",
      "not_executed",
      "failed",
      "unknown",
    ])
    .nullable(),
  hostReportedAt: rfc3339Schema.nullable(),
}).refine((v) => v.actorErased === (v.actorRef === null), "erased actor reference mismatch")
  .meta(invariant("actor_erasure"));
export type CompanyWorkActionAttributionEntry = z.infer<
  typeof CompanyWorkActionAttributionEntrySchema
>;

export const CompanyWorkActionsListResponseSchema = z.strictObject({
  companyId: uuidSchema,
  thread: opaqueIdSchema,
  actions: z.array(CompanyWorkActionAttributionEntrySchema).max(200),
});
export type CompanyWorkActionsListResponse = z.infer<typeof CompanyWorkActionsListResponseSchema>;

export const CompanyWorkJwksKeySchema = z.strictObject({
  kty: z.literal("OKP"),
  crv: z.literal("Ed25519"),
  x: z.string().length(43).regex(BASE64URL_RE),
  kid: keyIdSchema,
  alg: z.literal("EdDSA"),
  use: z.literal("sig"),
});

export const CompanyWorkJwksResponseSchema = z.strictObject({
  keys: z.array(CompanyWorkJwksKeySchema).min(1).max(8),
});
export type CompanyWorkJwksResponse = z.infer<typeof CompanyWorkJwksResponseSchema>;

/**
 * Versioned Personal floor refusal (`Atum-Work-Floor: 1`, §4.4, §10.2, spec/work-route/v1.8).
 */
export const CompanyWorkPersonalFloorRefusalResponseSchema = z.strictObject({
  error: z.literal("fresh_acceptance_required"),
  details: z.strictObject({
    reason: z.literal("fresh_acceptance_required"),
    minimumAcceptanceEpoch: positiveInt,
  }),
});
export type CompanyWorkPersonalFloorRefusalResponse = z.infer<
  typeof CompanyWorkPersonalFloorRefusalResponseSchema
>;

export const CompanyWorkPlatformSimpleRefusalCodeSchema = z.enum([
  "capability_off",
  "contract_unsupported",
  "not_member",
  "no_project",
  "authority_denied",
  "kind_not_enabled",
  "host_unknown",
  "host_suspended",
  "host_released",
  "host_unavailable",
  "device_not_registered",
  "bad_signature",
  "bad_host_proof",
  "stale_binding",
  "resume_conflict",
  "erase_authorized",
  "cleanup_required",
  "cleanup_superseded",
  "grant_superseded",
  "funding_unavailable",
  "payer_stopped",
  "daily_limit",
  "ticket_void",
  "ticket_expired",
  "idempotency_conflict",
  "rate_limited",
  "unavailable",
]);

export const CompanyWorkPlatformErrorResponseSchema = z.union([
  CompanyWorkPersonalFloorRefusalResponseSchema,
  z.strictObject({ error: CompanyWorkPlatformSimpleRefusalCodeSchema }),
]);
export type CompanyWorkPlatformErrorResponse = z.infer<
  typeof CompanyWorkPlatformErrorResponseSchema
>;

// ---------------------------------------------------------------------------
// Eleven Device-Services POST Operations (spec/work-route/v1.8, §4.2, §4.4, §4.5, §6.3, §7.3, §9.5)
// ---------------------------------------------------------------------------

// 1. work_floor_read (Personal read, owner bearer only, exempt from rollout per R4-2)
export const CompanyWorkFloorReadRequestSchema = z.strictObject({
  deviceServiceId: uuidSchema,
});
export type CompanyWorkFloorReadRequest = z.infer<typeof CompanyWorkFloorReadRequestSchema>;

export const CompanyWorkFloorReadResponseSchema = z.strictObject({
  deviceServiceId: uuidSchema,
  routeEpoch: positiveInt,
  minimumAcceptanceEpoch: positiveInt.nullable(),
  acceptance: z.enum(["none", "current"]),
  cutoffPending: z.boolean(),
  companyHost: z.boolean(),
}).refine(floorConsistent, "company hosts and below-floor routes cannot have current acceptance")
  .meta(invariant("personal_floor"));

function floorConsistent(v: { companyHost: boolean; routeEpoch: number; minimumAcceptanceEpoch: number | null; acceptance: string }) {
  if (v.companyHost && v.minimumAcceptanceEpoch === null) return false;
  return v.acceptance === "none" || (!v.companyHost && (v.minimumAcceptanceEpoch === null || v.routeEpoch >= v.minimumAcceptanceEpoch));
}
export type CompanyWorkFloorReadResponse = z.infer<typeof CompanyWorkFloorReadResponseSchema>;

// 2. company_work_host_designate (first designation & in-place resume, §4.2)
export const CompanyWorkDesignateRequestPayloadSchema = z.strictObject({
  requestId: uuidSchema,
  company: uuidSchema,
  companyProject: uuidSchema,
  deviceServiceId: uuidSchema,
  enrollmentEpoch: positiveInt,
  environmentId: uuidSchema,
  environmentKeySha256: sha256Schema,
  workProjectId: opaqueIdSchema,
  workspaceDigest: sha256Schema,
  rootDigest: sha256Schema,
  homeId: uuidSchema,
  resume: z.strictObject({ designation: uuidSchema }).nullable(),
  custodyAttestation: z.literal(COMPANY_WORK_CUSTODY_ATTESTATION),
  nonce: nonceSchema,
  iat: safeInt,
});
export type CompanyWorkDesignateRequestPayload = z.infer<
  typeof CompanyWorkDesignateRequestPayloadSchema
>;

export const CompanyWorkHostDesignateRequestSchema = z.strictObject({
  request: CompanyWorkDesignateRequestPayloadSchema,
  signature: p256SigSchema,
});
export type CompanyWorkHostDesignateRequest = z.infer<
  typeof CompanyWorkHostDesignateRequestSchema
>;

export const CompanyWorkHostDesignateResponseSchema = z.strictObject({
  designation: z.strictObject({
    id: uuidSchema,
    epoch: positiveInt,
    agen: safeInt,
    homeId: uuidSchema,
    company: uuidSchema,
    companyProject: uuidSchema,
    state: z.literal("active"),
    memberAuthority: CompanyWorkAuthoritySchema,
  }),
  resumed: z.boolean(),
  recordedAt: rfc3339Schema,
});
export type CompanyWorkHostDesignateResponse = z.infer<
  typeof CompanyWorkHostDesignateResponseSchema
>;

// 3. company_work_host_statement_set (§4.2)
export const CompanyWorkHostStatementSchema = z
  .strictObject({
    deviceServiceId: uuidSchema,
    enrollmentEpoch: positiveInt,
    company: uuidSchema,
    designation: CompanyWorkDesignationEpochRefSchema,
    linkEpoch: positiveInt,
    environmentId: uuidSchema,
    environmentKeyPem: pemPublicKeySchema,
    endpoint: httpsOriginSchema,
    doorContract: z.literal(COMPANY_WORK_CONTRACT),
    homeId: uuidSchema,
    rootDigest: sha256Schema,
    profileDigest: sha256Schema,
    custodyAttestation: z.literal(COMPANY_WORK_CUSTODY_ATTESTATION),
    issuedAt: safeInt,
    expiresAt: safeInt,
  })
  .superRefine((value, ctx) => {
    if (value.expiresAt <= value.issuedAt) {
      ctx.addIssue({
        code: "custom",
        path: ["expiresAt"],
        message: "expiresAt must follow issuedAt",
      });
    }
    if (value.expiresAt - value.issuedAt > COMPANY_WORK_LIMITS.hostStatementTtlMs) {
      ctx.addIssue({
        code: "custom",
        path: ["expiresAt"],
        message: "statement lifetime must not exceed 900,000 ms (15 minutes)",
      });
    }
  });
export type CompanyWorkHostStatement = z.infer<typeof CompanyWorkHostStatementSchema>;

// The host signs the digest of the complete request minus the proof envelope.
// Never trust the sender's digest, or select a different device/link from the body.
function hostBodyMatches({ hostProof, ...body }: { hostProof: CompanyWorkHostProofEnvelope; [name: string]: unknown }): boolean {
  const proof = hostProof.proof;
  if (body.linkEpoch !== undefined && body.linkEpoch !== proof.linkEpoch) return false;
  if (body.statement) {
    const statement = body.statement as CompanyWorkHostStatement;
    if (statement.deviceServiceId !== proof.deviceServiceId || statement.enrollmentEpoch !== proof.enrollmentEpoch
      || statement.linkEpoch !== proof.linkEpoch || statement.designation.id !== proof.designation.id
      || statement.designation.epoch !== proof.designation.epoch) return false;
  }
  return matchesCanonicalDigest(proof.bodySha256, body);
}

export const CompanyWorkHostStatementSetRequestSchema = z
  .strictObject({
    statement: CompanyWorkHostStatementSchema,
    ttlMs: z.number().int().min(1).max(COMPANY_WORK_LIMITS.hostStatementTtlMs),
    signature: p256SigSchema,
    environmentSig: ed25519SignatureSchema,
    hostProof: CompanyWorkHostProofEnvelopeSchema,
  })
  .superRefine((value, ctx) => {
    if (value.statement.expiresAt - value.statement.issuedAt !== value.ttlMs) {
      ctx.addIssue({
        code: "custom",
        path: ["ttlMs"],
        message: "ttlMs must equal statement.expiresAt - statement.issuedAt",
      });
    }
    if (value.hostProof.proof.op !== "company_work_host_statement_set") {
      ctx.addIssue({
        code: "custom",
        path: ["hostProof", "proof", "op"],
        message: "hostProof.proof.op must be company_work_host_statement_set",
      });
    }
  }).refine(hostBodyMatches, "HostOp proof does not bind this request");
export type CompanyWorkHostStatementSetRequest = z.infer<
  typeof CompanyWorkHostStatementSetRequestSchema
>;

export const CompanyWorkHostStatementSetResponseSchema = z.strictObject({
  designationId: uuidSchema,
  designationEpoch: positiveInt,
  deviceServiceId: uuidSchema,
  enrollmentEpoch: positiveInt,
  environmentId: uuidSchema,
  expiresAt: safeInt,
  recordedAt: safeInt,
});
export type CompanyWorkHostStatementSetResponse = z.infer<
  typeof CompanyWorkHostStatementSetResponseSchema
>;

// 4. company_work_host_sync (§4.5, §9.4)
export const CompanyWorkSyncChangeSchema = z.union([
  z.strictObject({
    seq: positiveInt,
    kind: z.literal("authority_changed"),
    memberRef: z.null(),
    at: rfc3339Schema,
  }),
  z.strictObject({
    seq: positiveInt,
    kind: z.literal("member_erased"),
    memberRef: memberRefSchema,
    at: rfc3339Schema,
  }),
]);

export const CompanyWorkHostSyncRequestSchema = z
  .strictObject({
    linkEpoch: positiveInt,
    lastAppliedSeq: safeInt,
    hostProof: CompanyWorkHostProofEnvelopeSchema,
  })
  .superRefine((value, ctx) => {
    if (value.hostProof.proof.op !== "company_work_host_sync") {
      ctx.addIssue({
        code: "custom",
        path: ["hostProof", "proof", "op"],
        message: "hostProof.proof.op must be company_work_host_sync",
      });
    }
  }).refine(hostBodyMatches, "HostOp proof does not bind this request");
export type CompanyWorkHostSyncRequest = z.infer<typeof CompanyWorkHostSyncRequestSchema>;

export const CompanyWorkHostSyncResponseSchema = z.strictObject({
  designation: z.strictObject({
    id: uuidSchema,
    epoch: positiveInt,
    state: CompanyWorkDesignationStateSchema,
    suspendReason: CompanyWorkSuspendReasonSchema.nullable(),
  }),
  agen: safeInt,
  switchRevision: safeInt,
  fundingState: CompanyWorkFundingStateSchema,
  changes: z.array(CompanyWorkSyncChangeSchema).max(128),
  serverTime: safeInt,
});
export type CompanyWorkHostSyncResponse = z.infer<typeof CompanyWorkHostSyncResponseSchema>;

// 5. company_work_ticket_redeem (§6.3, §6.5)
export const CompanyWorkTicketRedeemRequestSchema = z
  .strictObject({
    ticketId: uuidSchema,
    actionDigest: sha256Schema,
    recover: z.boolean(),
    hostProof: CompanyWorkHostProofEnvelopeSchema,
  })
  .superRefine((value, ctx) => {
    if (value.hostProof.proof.op !== "company_work_ticket_redeem") {
      ctx.addIssue({
        code: "custom",
        path: ["hostProof", "proof", "op"],
        message: "hostProof.proof.op must be company_work_ticket_redeem",
      });
    }
  }).refine(hostBodyMatches, "HostOp proof does not bind this request");
export type CompanyWorkTicketRedeemRequest = z.infer<typeof CompanyWorkTicketRedeemRequestSchema>;

export const CompanyWorkTicketRedeemResponseSchema = z.strictObject({
  outcome: z.enum(["redeemed", "go", "abandoned"]),
  ticketId: uuidSchema,
  actionId: uuidSchema,
  kind: CompanyWorkEnabledActionKindSchema,
  actor: CompanyWorkTicketActorSchema,
  redeemedAt: rfc3339Schema,
});
export type CompanyWorkTicketRedeemResponse = z.infer<typeof CompanyWorkTicketRedeemResponseSchema>;

// 6. company_work_ticket_settle (§6.3 step 7)
export const CompanyWorkHostReportedOutcomeSchema = z.enum([
  "started",
  "queued",
  "denied",
  "stopped",
  "already_resolved",
  "not_executed",
  "failed",
  "unknown",
]);

export const CompanyWorkTicketSettleRequestSchema = z
  .strictObject({
    ticketId: uuidSchema,
    hostReportedOutcome: CompanyWorkHostReportedOutcomeSchema,
    hostReportedAt: rfc3339Schema,
    hostProof: CompanyWorkHostProofEnvelopeSchema,
  })
  .superRefine((value, ctx) => {
    if (value.hostProof.proof.op !== "company_work_ticket_settle") {
      ctx.addIssue({
        code: "custom",
        path: ["hostProof", "proof", "op"],
        message: "hostProof.proof.op must be company_work_ticket_settle",
      });
    }
  }).refine(hostBodyMatches, "HostOp proof does not bind this request");
export type CompanyWorkTicketSettleRequest = z.infer<typeof CompanyWorkTicketSettleRequestSchema>;

export const CompanyWorkTicketSettleResponseSchema = z.strictObject({
  ticketId: uuidSchema,
  settled: z.literal(true),
  settledAt: rfc3339Schema,
  hostReportedOutcome: CompanyWorkHostReportedOutcomeSchema,
  hostReportedAt: rfc3339Schema,
});
export type CompanyWorkTicketSettleResponse = z.infer<typeof CompanyWorkTicketSettleResponseSchema>;

// 7. company_work_run_open (§7.3)
export const CompanyWorkRunOriginSchema = z.union([
  z.strictObject({ kind: z.literal("ticket"), ticketId: uuidSchema }),
  z.strictObject({ kind: z.literal("host_local") }),
]);

export const CompanyWorkRunOpenRequestSchema = z
  .strictObject({
    thread: opaqueIdSchema,
    run: opaqueIdSchema,
    origin: CompanyWorkRunOriginSchema,
    ceilingMicroProtons: positiveInt,
    hostProof: CompanyWorkHostProofEnvelopeSchema,
  })
  .superRefine((value, ctx) => {
    if (value.hostProof.proof.op !== "company_work_run_open") {
      ctx.addIssue({
        code: "custom",
        path: ["hostProof", "proof", "op"],
        message: "hostProof.proof.op must be company_work_run_open",
      });
    }
  }).refine(hostBodyMatches, "HostOp proof does not bind this request");
export type CompanyWorkRunOpenRequest = z.infer<typeof CompanyWorkRunOpenRequestSchema>;

export const CompanyWorkRunOpenResponseSchema = z.union([
  z.strictObject({
    reservationId: uuidSchema,
    ceilingMicroProtons: positiveInt,
    state: z.literal("open"),
    grant: grantTokenSchema,
    grantGeneration: positiveInt,
    expiresAt: rfc3339Schema,
  }),
  z.strictObject({
    reservationId: uuidSchema,
    ceilingMicroProtons: positiveInt,
    state: z.enum(["closing", "settled", "superseded"]),
    grant: z.null(),
    grantGeneration: positiveInt,
    expiresAt: rfc3339Schema,
  }),
]);
export type CompanyWorkRunOpenResponse = z.infer<typeof CompanyWorkRunOpenResponseSchema>;

// 8. company_work_run_close (§7.3)
export const CompanyWorkRunCloseRequestSchema = z
  .strictObject({
    reservationId: uuidSchema,
    reason: z.enum(["completed", "stopped", "failed", "withdrawn", "host_shutdown"]),
    hostProof: CompanyWorkHostProofEnvelopeSchema,
  })
  .superRefine((value, ctx) => {
    if (value.hostProof.proof.op !== "company_work_run_close") {
      ctx.addIssue({
        code: "custom",
        path: ["hostProof", "proof", "op"],
        message: "hostProof.proof.op must be company_work_run_close",
      });
    }
  }).refine(hostBodyMatches, "HostOp proof does not bind this request");
export type CompanyWorkRunCloseRequest = z.infer<typeof CompanyWorkRunCloseRequestSchema>;

export const CompanyWorkRunCloseResponseSchema = z.union([
  z.strictObject({
    reservationId: uuidSchema,
    state: z.literal("closing"),
    callDeadline: rfc3339Schema,
    chargedMicroProtons: z.null(),
    releasedMicroProtons: z.null(),
    settledAt: z.null(),
  }),
  z.strictObject({
    reservationId: uuidSchema,
    state: z.literal("settled"),
    callDeadline: rfc3339Schema,
    chargedMicroProtons: safeInt,
    releasedMicroProtons: safeInt,
    settledAt: rfc3339Schema,
  }),
]);
export type CompanyWorkRunCloseResponse = z.infer<typeof CompanyWorkRunCloseResponseSchema>;

// 9. company_work_cleanup_claim (§9.5, exempt from rollout flag)
export const CompanyWorkCleanupClaimPayloadSchema = z.strictObject({
  homeId: uuidSchema,
  designation: uuidSchema,
  transition: positiveInt,
  kind: CompanyWorkCleanupKindSchema,
  claimant: z.strictObject({
    deviceServiceId: uuidSchema,
    enrollmentEpoch: positiveInt,
  }),
  nonce: nonceSchema,
  iat: safeInt,
});
export type CompanyWorkCleanupClaimPayload = z.infer<typeof CompanyWorkCleanupClaimPayloadSchema>;

export const CompanyWorkCleanupClaimRequestSchema = z.strictObject({
  claim: CompanyWorkCleanupClaimPayloadSchema,
  signature: p256SigSchema,
});
export type CompanyWorkCleanupClaimRequest = z.infer<typeof CompanyWorkCleanupClaimRequestSchema>;

export const CompanyWorkCleanupClaimResponseSchema = z.union([
  z.strictObject({
    claimId: uuidSchema,
    homeId: uuidSchema,
    designation: uuidSchema,
    transition: positiveInt,
    kind: z.literal("seal"),
    eraseAuthorized: z.literal(false),
    state: z.literal("claimed"),
    claimedAt: rfc3339Schema,
  }),
  z.strictObject({
    claimId: uuidSchema,
    homeId: uuidSchema,
    designation: uuidSchema,
    transition: positiveInt,
    kind: z.literal("erase"),
    eraseAuthorized: z.literal(true),
    state: z.literal("claimed"),
    claimedAt: rfc3339Schema,
  }),
]);
export type CompanyWorkCleanupClaimResponse = z.infer<typeof CompanyWorkCleanupClaimResponseSchema>;

// 10. company_work_cleanup_receipt (§9.5 + §20 Amendment R4-1, exempt from rollout flag)
export const CompanyWorkCleanupReceiptPayloadSchema = z.union([
  z.strictObject({
    claimId: uuidSchema,
    homeId: uuidSchema,
    designation: uuidSchema,
    transition: positiveInt,
    kind: z.literal("seal"),
    result: z.literal("sealed"),
    digest: sha256Schema,
    iat: safeInt,
  }),
  z.strictObject({
    claimId: uuidSchema,
    homeId: uuidSchema,
    designation: uuidSchema,
    transition: positiveInt,
    kind: z.literal("erase"),
    result: z.literal("erased"),
    digest: sha256Schema,
    iat: safeInt,
  }),
]);
export type CompanyWorkCleanupReceiptPayload = z.infer<
  typeof CompanyWorkCleanupReceiptPayloadSchema
>;

export const CompanyWorkCleanupReceiptRequestSchema = z.strictObject({
  receipt: CompanyWorkCleanupReceiptPayloadSchema,
  signature: p256SigSchema,
});
export type CompanyWorkCleanupReceiptRequest = z.infer<
  typeof CompanyWorkCleanupReceiptRequestSchema
>;

/**
 * Per §9.5 & §20 Amendment R4-1:
 * - Only a confirmed `erase` receipt sets `custodyReleased: true` and discharges
 *   earlier superseded/historical obligation rows for that home (`dischargedTransitions`).
 * - A `seal` confirmation ALWAYS keeps `custodyReleased: false` and `dischargedTransitions: []`.
 */
export const CompanyWorkCleanupReceiptResponseSchema = z.union([
  z.strictObject({
    claimId: uuidSchema,
    homeId: uuidSchema,
    designation: uuidSchema,
    transition: positiveInt,
    kind: z.literal("seal"),
    result: z.literal("sealed"),
    custodyReleased: z.literal(false),
    dischargedTransitions: z.array(positiveInt).max(0),
    confirmedAt: rfc3339Schema,
  }),
  z.strictObject({
    claimId: uuidSchema,
    homeId: uuidSchema,
    designation: uuidSchema,
    transition: positiveInt,
    kind: z.literal("erase"),
    result: z.literal("erased"),
    custodyReleased: z.literal(true),
    dischargedTransitions: z.array(positiveInt).min(1),
    confirmedAt: rfc3339Schema,
  }).refine(dischargeConsistent, "erase must discharge the current transition and only unique earlier transitions")
    .meta(invariant("erase_discharge")),
]);
export type CompanyWorkCleanupReceiptResponse = z.infer<
  typeof CompanyWorkCleanupReceiptResponseSchema
>;

function dischargeConsistent(v: { transition: number; dischargedTransitions: number[] }): boolean {
  const rows = v.dischargedTransitions;
  return rows.includes(v.transition) && rows.every((n) => n <= v.transition) && new Set(rows).size === rows.length;
}

// 11. company_work_cleanup_status (§9.5, content-free, exempt from rollout flag)
export const CompanyWorkCleanupStatusRequestSchema = z.strictObject({
  homeId: uuidSchema,
});
export type CompanyWorkCleanupStatusRequest = z.infer<typeof CompanyWorkCleanupStatusRequestSchema>;

export const CompanyWorkCleanupStatusResponseSchema = z.union([
  z.strictObject({
    homeId: uuidSchema,
    status: z.literal("resumable"),
    pendingTransition: positiveInt.nullable(),
    pendingKind: z.literal("seal").nullable(),
  }),
  z.strictObject({
    homeId: uuidSchema,
    status: z.literal("erase_required"),
    pendingTransition: positiveInt,
    pendingKind: z.literal("erase"),
  }),
  z.strictObject({
    homeId: uuidSchema,
    status: z.literal("none"),
    pendingTransition: z.null(),
    pendingKind: z.null(),
  }),
]);
export type CompanyWorkCleanupStatusResponse = z.infer<
  typeof CompanyWorkCleanupStatusResponseSchema
>;

// ---------------------------------------------------------------------------
// Company Door Wire Shapes (/atum/company/v1/*, §8, §11.2)
// ---------------------------------------------------------------------------

export const CompanyWorkViewRevisionSchema = z.strictObject({
  processEpoch: uuidSchema,
  settingsGen: safeInt,
  scopeGen: safeInt,
  chainDigest: sha256Schema,
  rev: safeInt,
});
export type CompanyWorkViewRevision = z.infer<typeof CompanyWorkViewRevisionSchema>;

export const CompanyWorkActorStampSchema = z.strictObject({
  ref: memberRefSchema.nullable(),
  role: CompanyWorkRoleSchema,
  authority: CompanyWorkAuthoritySchema,
  via: CompanyWorkClientKindSchema,
  ticket: uuidSchema,
  stampedAt: rfc3339Schema,
});
export type CompanyWorkActorStamp = z.infer<typeof CompanyWorkActorStampSchema>;

export const CompanyWorkResolverSchema = z.union([
  z.strictObject({ ref: memberRefSchema.nullable(), role: CompanyWorkRoleSchema }),
  z.strictObject({ via: z.literal("host_local") }),
  z.literal("unknown"),
]);
export type CompanyWorkResolver = z.infer<typeof CompanyWorkResolverSchema>;

export const CompanyWorkStatusResponseSchema = z.strictObject({
  contract: z.literal(COMPANY_WORK_CONTRACT),
  company: uuidSchema,
  designation: CompanyWorkDesignationRefSchema,
  env: uuidSchema,
  view: viewTokenSchema,
  authority: CompanyWorkAuthoritySchema,
  allowOnce: z.literal(false),
  serverTime: safeInt,
});
export type CompanyWorkStatusResponse = z.infer<typeof CompanyWorkStatusResponseSchema>;

export const CompanyWorkThreadsListQuerySchema = z.strictObject({
  group: z.enum(["needs_you", "running", "recent"]),
  cursor: cursorTokenSchema.optional(),
});

export const CompanyWorkRowDiffSchema = z.strictObject({
  files: safeInt,
  additions: safeInt,
  deletions: safeInt,
});

export const CompanyWorkRowPendingSchema = z.strictObject({
  id: opaqueIdSchema,
  kind: z.enum(["approval", "question"]),
  createdAt: rfc3339Schema,
});

export const CompanyWorkRowSchema = z.union([
  z.strictObject({
    id: opaqueIdSchema,
    title: z.string().max(512),
    project: z.string().min(1).max(256),
    branch: z.string().min(1).max(256).nullable(),
    state: z.literal("needs_you"),
    steps: safeInt,
    elapsedMs: safeInt,
    updatedAt: rfc3339Schema,
    diff: CompanyWorkRowDiffSchema.nullable(),
    pending: CompanyWorkRowPendingSchema,
    pendingCount: positiveInt,
  }),
  z.strictObject({
    id: opaqueIdSchema,
    title: z.string().max(512),
    project: z.string().min(1).max(256),
    branch: z.string().min(1).max(256).nullable(),
    state: z.enum(["running", "failed", "idle"]),
    steps: safeInt,
    elapsedMs: safeInt,
    updatedAt: rfc3339Schema,
    diff: CompanyWorkRowDiffSchema.nullable(),
    pending: z.null(),
    pendingCount: z.literal(0),
  }),
]);

export const CompanyWorkThreadsFirstPageResponseSchema = z.strictObject({
  view: viewTokenSchema,
  counts: z.strictObject({
    needs_you: safeInt,
    running: safeInt,
    recent: safeInt,
  }),
  threads: z.array(CompanyWorkRowSchema).max(COMPANY_WORK_LIMITS.listPageSize),
  next: cursorTokenSchema.nullable(),
});

export const CompanyWorkThreadsNextPageResponseSchema = z.strictObject({
  view: viewTokenSchema,
  threads: z.array(CompanyWorkRowSchema).max(COMPANY_WORK_LIMITS.listPageSize),
  next: cursorTokenSchema.nullable(),
});

export const CompanyWorkMessageItemSchema = z.union([
  z.strictObject({
    id: opaqueIdSchema,
    at: rfc3339Schema,
    type: z.literal("message"),
    role: z.enum(["owner", "assistant"]),
    text: z.string().max(65_536),
  }),
  z.strictObject({
    id: opaqueIdSchema,
    at: rfc3339Schema,
    type: z.literal("message"),
    role: z.literal("member"),
    actor: CompanyWorkActorStampSchema,
    text: z.string().max(65_536),
  }),
]);

export const CompanyWorkQueuedReplyItemSchema = z.strictObject({
  id: opaqueIdSchema,
  at: rfc3339Schema,
  type: z.literal("queued_reply"),
  state: z.enum(["queued", "withdrawn"]),
  actor: CompanyWorkActorStampSchema,
  text: z.string().max(16_384),
});

export const CompanyWorkWorkItemSchema = z.strictObject({
  id: opaqueIdSchema,
  at: rfc3339Schema,
  type: z.literal("work"),
  kind: z.enum([
    "command",
    "file_change",
    "file_read",
    "search",
    "tool",
    "plan",
    "subagent",
    "other",
  ]),
  status: z.enum(["running", "done", "failed"]),
});

/**
 * Per §11.2 item 5 & G-ACP HOLD:
 * `remote.allow` and `remote.answer` are ALWAYS `false` with reason `"review_on_host"`
 * (or `"not_granted"` when the viewer lacks `reply` authority; `null` when settled).
 */
export const CompanyWorkRequestItemSchema = z.union([
  // 1. Pending approval where actor has reply/approve -> Deny available, Allow always false (review_on_host)
  z.strictObject({
    id: opaqueIdSchema,
    at: rfc3339Schema,
    type: z.literal("request"),
    kind: z.literal("approval"),
    status: z.literal("pending"),
    decision: z.null(),
    resolver: z.null(),
    delivery: z.null(),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(true),
      answer: z.literal(false),
      reason: z.literal("review_on_host"),
    }),
  }),
  // 2. Pending approval where actor only has read -> not_granted
  z.strictObject({
    id: opaqueIdSchema,
    at: rfc3339Schema,
    type: z.literal("request"),
    kind: z.literal("approval"),
    status: z.literal("pending"),
    decision: z.null(),
    resolver: z.null(),
    delivery: z.null(),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(false),
      answer: z.literal(false),
      reason: z.literal("not_granted"),
    }),
  }),
  // 3. Pending question -> ALWAYS host-only in v1 (review_on_host)
  z.strictObject({
    id: opaqueIdSchema,
    at: rfc3339Schema,
    type: z.literal("request"),
    kind: z.literal("question"),
    status: z.literal("pending"),
    decision: z.null(),
    resolver: z.null(),
    delivery: z.null(),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(false),
      answer: z.literal(false),
      reason: z.literal("review_on_host"),
    }),
  }),
  // 4. Settled approval or question
  z.strictObject({
    id: opaqueIdSchema,
    at: rfc3339Schema,
    type: z.literal("request"),
    kind: z.enum(["approval", "question"]),
    status: z.enum(["resolved", "expired", "cancelled"]),
    decision: z.enum(["allow_once", "deny", "other"]).nullable(),
    resolver: CompanyWorkResolverSchema.nullable(),
    delivery: z.enum(["pending", "delivered", "failed", "unknown"]).nullable(),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(false),
      answer: z.literal(false),
      reason: z.null(),
    }),
  }),
]);

export const CompanyWorkItemSchema = z.union([
  CompanyWorkMessageItemSchema,
  CompanyWorkQueuedReplyItemSchema,
  CompanyWorkWorkItemSchema,
  CompanyWorkRequestItemSchema,
]);

export const CompanyWorkThreadDetailResponseSchema = z.strictObject({
  view: viewTokenSchema,
  companyBinding: z.strictObject({
    designation: uuidSchema,
    homeId: uuidSchema,
  }),
  row: CompanyWorkRowSchema,
  activeRunId: opaqueIdSchema.nullable(),
  items: z.array(CompanyWorkItemSchema).max(200),
  older: cursorTokenSchema.nullable(),
  events: cursorTokenSchema,
});

export const CompanyWorkDiffResponseSchema = z.strictObject({
  thread: opaqueIdSchema,
  ordinal: positiveInt,
  view: viewTokenSchema,
  byteLength: z.number().int().min(0).max(COMPANY_WORK_LIMITS.diffMaxBytes),
  files: z
    .array(
      z.strictObject({
        path: z.string().min(1).max(1024),
        additions: safeInt,
        deletions: safeInt,
      }),
    )
    .max(512),
  diffText: z.string().max(COMPANY_WORK_LIMITS.diffMaxBytes),
}).refine((v) => utf8Encoder.encode(v.diffText).length === v.byteLength, "incorrect UTF-8 diff length")
  .meta(invariant("diff_bytes"));

const cursorBase = {
  contract: z.literal(COMPANY_WORK_CONTRACT),
  company: uuidSchema,
  actorRef: memberRefSchema,
  inc: positiveInt,
  host: uuidSchema,
  designation: CompanyWorkDesignationRefSchema,
  view: CompanyWorkViewRevisionSchema,
};

export const CompanyWorkCursorPayloadSchema = z.union([
  z.strictObject({
    ...cursorBase,
    kind: z.literal("list"),
    group: z.enum(["needs_you", "running", "recent"]),
    offset: safeInt,
  }),
  z.strictObject({
    ...cursorBase,
    kind: z.literal("history"),
    thread: opaqueIdSchema,
    beforeSeq: positiveInt,
  }),
  z.strictObject({
    ...cursorBase,
    kind: z.literal("events"),
    thread: opaqueIdSchema,
    afterSeq: safeInt,
  }),
]);

export const CompanyWorkAcceptedPrunedUnknownResponseSchema = z.strictObject({
  outcome: z.literal("unknown"),
  committed: z.literal(true),
  reason: z.literal("events_pruned"),
});

export const CompanyWorkDoorReplyRequestSchema = z.strictObject({
  ticket: jwtCompactSchema,
  action: CompanyWorkReplyActionSchema,
  sig: p256SigSchema,
  text: z
    .string()
    .min(1)
    .max(COMPANY_WORK_LIMITS.replyTextMaxUtf8Bytes),
}).refine(doorTicketMatches, "ticket does not match reply").refine(replyTextMatches, "reply bytes do not match action or exceed the UTF-8 limit")
  .meta({ "x-atum-invariants": [{ id: "cw_reply_bytes", op: "reply_bytes" }, { id: "cw_door_ticket", op: "door_ticket" }] });

function replyTextMatches(v: { text: string; action: { textSha256: string } }): boolean {
  try { assertUnicodeScalars(v.text); } catch { return false; }
  const bytes = utf8Encoder.encode(v.text);
  return bytes.length <= COMPANY_WORK_LIMITS.replyTextMaxUtf8Bytes && sha256Hex(bytes) === v.action.textSha256;
}

export const CompanyWorkDoorReplyResponseSchema = z.union([
  z.strictObject({
    recorded: z.strictObject({
      state: z.enum(["started", "queued"]),
      messageId: uuidSchema,
      runId: opaqueIdSchema,
      at: rfc3339Schema,
    }),
  }),
  CompanyWorkAcceptedPrunedUnknownResponseSchema,
]);

export const CompanyWorkDoorDenyRequestSchema = z.strictObject({
  ticket: jwtCompactSchema,
  action: CompanyWorkDenyActionSchema,
  sig: p256SigSchema,
}).refine(doorTicketMatches, "ticket does not match action").meta(invariant("door_ticket"));

export const CompanyWorkDoorDenyResponseSchema = z.union([
  z.strictObject({
    recorded: z.strictObject({
      decision: z.literal("deny"),
      request: opaqueIdSchema,
      at: rfc3339Schema,
    }),
    delivery: z.literal("pending"),
  }),
  CompanyWorkAcceptedPrunedUnknownResponseSchema,
]);

export const CompanyWorkDoorStopRequestSchema = z.strictObject({
  ticket: jwtCompactSchema,
  action: CompanyWorkStopActionSchema,
  sig: p256SigSchema,
}).refine(doorTicketMatches, "ticket does not match action").meta(invariant("door_ticket"));

export const CompanyWorkDoorStopResponseSchema = z.union([
  z.strictObject({
    recorded: z.strictObject({
      run: opaqueIdSchema,
      stopped: z.literal(true),
      at: rfc3339Schema,
    }),
  }),
  CompanyWorkAcceptedPrunedUnknownResponseSchema,
]);

export const CompanyWorkDoorAlreadyResolvedErrorSchema = z.strictObject({
  error: z.literal("already_resolved"),
  decision: z.enum(["allow_once", "deny", "other"]),
  resolver: CompanyWorkResolverSchema,
});

export const CompanyWorkDoorSimpleRefusalCodeSchema = z.enum([
  "authority_changed",
  "authority_unavailable",
  "not_available",
  "cursor_stale",
  "view_changed",
  "visibility_unavailable",
  "run_changed",
  "queue_full",
  "bad_signature",
  "idempotency_conflict",
  "body_too_large",
  "contract_unsupported",
  "diff_forbidden",
  "unavailable",
]);

export const CompanyWorkDoorErrorResponseSchema = z.union([
  CompanyWorkDoorAlreadyResolvedErrorSchema,
  z.strictObject({ error: CompanyWorkDoorSimpleRefusalCodeSchema }),
]);

// ---------------------------------------------------------------------------
// RD-7 Boundary Refusal Fixtures (B4, §3 & §20 R4-1)
// ---------------------------------------------------------------------------

export const CompanyWorkRd7BoundaryRefusalSchema = z.union([
  z.strictObject({
    boundaryId: z.literal("B4-company-host"),
    rd7Rule: z.literal("C1"),
    deviceServiceId: uuidSchema,
    environmentId: uuidSchema,
    projectId: opaqueIdSchema,
    workspaceDigest: sha256Schema,
    designationState: z.enum(["active", "suspended", "released", "abandoned"]),
    confirmedSealOnly: z.boolean(),
    classificationRecord: z.strictObject({
      classification: z.literal("restricted"),
      basis: z.literal("company_host"),
    }),
    rd7PlatformMintRefusal: z.strictObject({
      status: z.literal(403),
      body: z.strictObject({ error: z.literal("host_restricted") }),
    }),
    rd7DoorRefusal: z.strictObject({
      status: z.literal(404),
      body: z.strictObject({ error: z.literal("not_available") }),
    }),
    personalScopeAdmitted: z.literal(false),
  }),
  z.strictObject({
    boundaryId: z.literal("B4-claimed-project"),
    rd7Rule: z.literal("C3"),
    deviceServiceId: uuidSchema,
    environmentId: uuidSchema,
    projectId: opaqueIdSchema,
    workspaceDigest: sha256Schema,
    companyId: uuidSchema,
    companyProjectId: uuidSchema,
    classificationRecord: z.strictObject({
      classification: z.literal("company"),
      basis: z.literal("company_claim"),
    }),
    rd7DoorRefusal: z.strictObject({
      status: z.literal(404),
      body: z.strictObject({ error: z.literal("not_available") }),
    }),
    personalScopeAdmitted: z.literal(false),
  }),
]);
export type CompanyWorkRd7BoundaryRefusal = z.infer<typeof CompanyWorkRd7BoundaryRefusalSchema>;

// ---------------------------------------------------------------------------
// Ajv 2020 declarative x-atum-invariants evaluator (for schemas.json)
// ---------------------------------------------------------------------------

type CompanyWorkSemanticRule = "mint_claims" | "issued_ticket" | "door_ticket"
  | "utc_timestamp" | "https_origin" | "summary_scope" | "actor_erasure"
  | "personal_floor" | "discharge_history" | "erase_discharge" | "diff_bytes" | "reply_bytes" | "host_body" | "ticket_key";

export type CompanyWorkSchemaInvariantRule =
  | WorkPhoneSchemaInvariantRule
  | { id: string; op: CompanyWorkSemanticRule }
  | { id: string; op: "same" | "prefixed_same"; left: string; right: string; prefix?: string }
  | {
      id: string;
      op: "const_eq";
      left: string;
      value: string | number | boolean | null;
    };

function lookupDottedPath(root: unknown, dotted: string): unknown {
  let cur: unknown = root;
  for (const segment of dotted.split(".")) {
    if (
      cur === null
      || typeof cur !== "object"
      || !(segment in (cur as Record<string, unknown>))
    ) {
      return undefined;
    }
    cur = (cur as Record<string, unknown>)[segment];
  }
  return cur;
}

export function evaluateCompanyWorkSchemaInvariants(
  rules: readonly CompanyWorkSchemaInvariantRule[],
  data: unknown,
): boolean {
  if (!Array.isArray(rules)) return false;
  // Ajv can call a keyword before structural validation, including on malformed data.
  try {
    return rules.every((rule) => {
      switch (rule.op) {
        case "difference_bounds":
        case "eq_sum": return evaluateWorkPhoneSchemaInvariants([rule], data);
        case "const_eq": return lookupDottedPath(data, rule.left) === rule.value;
        case "same":
        case "prefixed_same": {
          const right = lookupDottedPath(data, rule.right);
          return right !== undefined && lookupDottedPath(data, rule.left) ===
            (rule.op === "same" ? right : rule.prefix! + String(right));
        }
        case "mint_claims": return mintMatches(data as CompanyWorkMintResponse);
        case "issued_ticket": return issuedTicketMatches(data as CompanyWorkTicketIssueResponse);
        case "door_ticket": return doorTicketMatches(data as Parameters<typeof doorTicketMatches>[0]);
        case "utc_timestamp": return utcTimestamp.safeParse(data).success;
        case "https_origin": return typeof data === "string" && isOrigin(data);
        case "summary_scope": return summaryVisible(data as CompanyWorkSummaryResponse);
        case "actor_erasure": {
          const v = data as CompanyWorkActionAttributionEntry;
          return v.actorErased === (v.actorRef === null);
        }
        case "personal_floor": return floorConsistent(data as CompanyWorkFloorReadResponse);
        case "discharge_history": {
          const { history, receipt } = data as { history: number[]; receipt: CompanyWorkCleanupReceiptResponse };
          return history.every((n) => n < receipt.transition && receipt.dischargedTransitions.includes(n))
            && receipt.dischargedTransitions.length === history.length + 1;
        }
        case "erase_discharge": return dischargeConsistent(data as Parameters<typeof dischargeConsistent>[0]);
        case "diff_bytes": {
          const v = data as z.infer<typeof CompanyWorkDiffResponseSchema>;
          return utf8Encoder.encode(v.diffText).length === v.byteLength;
        }
        case "reply_bytes": return replyTextMatches(data as z.infer<typeof CompanyWorkDoorReplyRequestSchema>);
        case "host_body": return hostBodyMatches(data as Parameters<typeof hostBodyMatches>[0]);
        case "ticket_key": return ticketKeyMatches((data as CompanyWorkTicketClaims).cnf);
        default: return false;
      }
    });
  } catch {
    return false;
  }
}
