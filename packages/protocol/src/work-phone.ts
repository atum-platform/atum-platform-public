import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex } from "@noble/hashes/utils.js";
import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

// Mirror of spec/work-phone/v1 (atum.work-phone/1), spec/mobile-native-api/v1.6,
// and spec/work-route/v1.7 for RD-7 Mobile Work v1 (Rev 3 Final + Astra R3 notes).

export const WORK_PHONE_CONTRACT = "atum.work-phone/1" as const;
export const WORK_PHONE_MOBILE_NATIVE_API_CONTRACT = "atum.mobile-native-api/1.6" as const;
export const WORK_PHONE_WORK_ROUTE_CONTRACT = "atum.work-route/1.7" as const;

export const WORK_PHONE_CONTRACT_HEADER = "x-atum-work-phone-contract" as const;
export const WORK_PHONE_CONTRACT_HEADER_VALUE = "1" as const;
export const WORK_PHONE_CAPABILITIES_HEADER = "x-atum-capabilities" as const;
export const WORK_PHONE_CAPABILITIES_HEADER_VALUE = "1" as const;

export const WORK_PHONE_AUTH_SCHEME = "AtumWorkPhone" as const;
export const WORK_PHONE_ASSERTION_TYP = "atum-work-phone+jwt" as const;
export const WORK_PHONE_DOOR_PREFIX = "/atum/phone/v1" as const;
export const WORK_PHONE_SIGNED_DOMAIN_PREFIX = "atum.work-phone.v1" as const;

export const WORK_PHONE_SIGNED_DOMAINS = [
  "RegisterPhone",
  "MintRequest",
  "HostStatement",
  "ProjectAttestation",
  "Reply",
  "Answer",
  "Decision",
] as const;
export type WorkPhoneSignedDomain = (typeof WORK_PHONE_SIGNED_DOMAINS)[number];

export const WORK_PHONE_PURPOSES = ["read", "reply", "decide"] as const;
export type WorkPhonePurpose = (typeof WORK_PHONE_PURPOSES)[number];

export const WORK_PHONE_THREAD_GROUPS = ["needs_you", "running", "recent"] as const;
export type WorkPhoneThreadGroup = (typeof WORK_PHONE_THREAD_GROUPS)[number];

export const WORK_PHONE_ROW_STATES = ["needs_you", "running", "failed", "idle"] as const;
export type WorkPhoneRowState = (typeof WORK_PHONE_ROW_STATES)[number];

export const WORK_PHONE_WORK_ITEM_KINDS = [
  "command",
  "file_change",
  "file_read",
  "search",
  "tool",
  "plan",
  "subagent",
  "other",
] as const;
export type WorkPhoneWorkItemKind = (typeof WORK_PHONE_WORK_ITEM_KINDS)[number];

export const WORK_PHONE_WORK_ITEM_STATUSES = ["running", "done", "failed"] as const;
export type WorkPhoneWorkItemStatus = (typeof WORK_PHONE_WORK_ITEM_STATUSES)[number];

export const WORK_PHONE_REQUEST_KINDS = ["approval", "question"] as const;
export type WorkPhoneRequestKind = (typeof WORK_PHONE_REQUEST_KINDS)[number];

export const WORK_PHONE_REQUEST_STATUSES = ["pending", "resolved", "expired", "cancelled"] as const;
export type WorkPhoneRequestStatus = (typeof WORK_PHONE_REQUEST_STATUSES)[number];

export const WORK_PHONE_DECISIONS = ["allow_once", "deny"] as const;
export type WorkPhoneDecision = (typeof WORK_PHONE_DECISIONS)[number];

export const WORK_PHONE_ITEM_DECISIONS = ["allow_once", "deny", "other"] as const;
export type WorkPhoneItemDecision = (typeof WORK_PHONE_ITEM_DECISIONS)[number];

export const WORK_PHONE_DECISION_CAUSES = ["user", "prompt_cancelled"] as const;
export type WorkPhoneDecisionCause = (typeof WORK_PHONE_DECISION_CAUSES)[number];

export const WORK_PHONE_RESOLVERS = ["this_phone", "elsewhere"] as const;
export type WorkPhoneResolver = (typeof WORK_PHONE_RESOLVERS)[number];

export const WORK_PHONE_DELIVERY_STATES = ["pending", "delivered", "failed", "unknown"] as const;
export type WorkPhoneDeliveryState = (typeof WORK_PHONE_DELIVERY_STATES)[number];

export const WORK_PHONE_CHALLENGE_STATES = ["live", "consumed", "expired", "voided"] as const;
export type WorkPhoneChallengeState = (typeof WORK_PHONE_CHALLENGE_STATES)[number];

export const WORK_PHONE_HOST_WORK_STATES = ["ready", "not_set_up", "needs_update"] as const;
export type WorkPhoneHostWorkState = (typeof WORK_PHONE_HOST_WORK_STATES)[number];

export const WORK_PHONE_HOST_ACCESS_STATES = [
  "ready",
  "needs_setup_on_mac",
  "restricted",
  "unavailable",
] as const;
export type WorkPhoneHostAccessState = (typeof WORK_PHONE_HOST_ACCESS_STATES)[number];

export const WORK_PHONE_CLASSIFICATIONS = ["personal", "company", "restricted"] as const;
export type WorkPhoneClassification = (typeof WORK_PHONE_CLASSIFICATIONS)[number];

export const WORK_PHONE_CLASSIFICATION_BASES = [
  "company_host",
  "managed_mac",
  "company_claim",
  "owner_attested",
] as const;
export type WorkPhoneClassificationBasis = (typeof WORK_PHONE_CLASSIFICATION_BASES)[number];

export const WORK_PHONE_MAC_OPERATIONS = [
  "work_phone_host_set",
  "work_phone_host_clear",
  "work_phone_directory_read",
  "work_project_classify",
  "work_project_classification_clear",
  "work_project_classifications_read",
] as const;
export type WorkPhoneMacOperation = (typeof WORK_PHONE_MAC_OPERATIONS)[number];

export const WORK_PHONE_PLATFORM_REFUSAL_STATUS = Object.freeze({
  capability_off: 403,
  contract_unsupported: 426,
  phone_unknown: 404,
  phone_revoked: 403,
  bad_signature: 400,
  host_unknown: 404,
  host_revoked: 403,
  host_restricted: 403,
  host_unavailable: 503,
  not_paired: 403,
  rate_limited: 429,
  unavailable: 503,
} as const);

export const WORK_PHONE_PLATFORM_REFUSAL_CODES = [
  "capability_off",
  "contract_unsupported",
  "phone_unknown",
  "phone_revoked",
  "bad_signature",
  "host_unknown",
  "host_revoked",
  "host_restricted",
  "host_unavailable",
  "not_paired",
  "rate_limited",
  "unavailable",
] as const;
export type WorkPhonePlatformRefusalCode = (typeof WORK_PHONE_PLATFORM_REFUSAL_CODES)[number];

export const WORK_PHONE_DOOR_REFUSAL_STATUS = Object.freeze({
  not_available: 404,
  cursor_stale: 409,
  view_changed: 409,
  visibility_unavailable: 503,
  grant_revoked: 403,
  purpose_denied: 403,
  bad_signature: 400,
  invalid_answer: 400,
  answer_unsupported: 409,
  challenge_expired: 410,
  evidence_changed: 409,
  evidence_required: 409,
  already_resolved: 409,
  idempotency_conflict: 409,
  body_too_large: 413,
  contract_unsupported: 426,
  unavailable: 503,
} as const);

export const WORK_PHONE_DOOR_REFUSAL_CODES = [
  "not_available",
  "cursor_stale",
  "view_changed",
  "visibility_unavailable",
  "grant_revoked",
  "purpose_denied",
  "bad_signature",
  "invalid_answer",
  "answer_unsupported",
  "challenge_expired",
  "evidence_changed",
  "evidence_required",
  "already_resolved",
  "idempotency_conflict",
  "body_too_large",
  "contract_unsupported",
  "unavailable",
] as const;
export type WorkPhoneDoorRefusalCode = (typeof WORK_PHONE_DOOR_REFUSAL_CODES)[number];

export const WORK_PHONE_LIMITS = Object.freeze({
  maxActivePhonesPerOwner: 8,
  displayNameMinCodePoints: 1,
  displayNameMaxCodePoints: 64,
  doorRequestMaxBytes: 65_536,
  doorResponseMaxBytes: 262_144,
  replyTextMaxUtf8Bytes: 16_384,
  listPageSize: 30,
  eventsWaitMinSeconds: 0,
  eventsWaitMaxSeconds: 25,
  eventsReplayMaxEvents: 128,
  eventsReplayMaxBytes: 1_048_576,
  assertionLifetimeMaxSeconds: 60,
  clockSkewToleranceSeconds: 30,
  mintRequestIatWindowSeconds: 60,
  mutationEnvelopeIatWindowSeconds: 120,
  challengeTtlSeconds: 120,
  challengeRandomBytes: 32,
  hostStatementTtlMs: 900_000,
  hostStatementRenewMs: 300_000,
  phoneViewMaxAgeSeconds: 90,
  pairingCodeDigits: 6,
  pairingCodeModulus: 1_000_000,
  actionRecordMinRetentionDays: 7,
  visibilityChainMaxDepth: 32,
  admissionCacheMaxMs: 1_000,
  jwksCacheMaxMs: 600_000,
} as const);

/**
 * Approval key presence semantics (§9.6): `.privateKeyUsage` + `.userPresence`
 * accepts biometrics OR device passcode; nothing requires Face ID specifically.
 */
export const WORK_PHONE_USER_PRESENCE_POLICY = Object.freeze({
  allowOnceKey: "approval" as const,
  denyKey: "identity" as const,
  requiresUserPresence: true as const,
  acceptsBiometricsOrPasscode: true as const,
  faceIdOnly: false as const,
});

// ---------------------------------------------------------------------------
// Primitive helpers & pure canonical / crypto / pairing / evidence utilities
// ---------------------------------------------------------------------------

const utf8Encoder = new TextEncoder();
const utf8DecoderFatal = new TextDecoder("utf-8", { fatal: true });

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const SHA256_HEX_RE = /^[0-9a-f]{64}$/u;
const BASE64URL_RE = /^[A-Za-z0-9_-]+$/u;
const RFC3339_RE = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z$/u;
const HTTPS_ORIGIN_RE = /^https:\/\/[a-z0-9][a-z0-9.-]{0,251}[a-z0-9](?::[0-9]{1,5})?$/u;
const OPAQUE_ID_RE = /^[A-Za-z0-9:._-]{1,256}$/u;
const CURSOR_TOKEN_RE = /^[A-Za-z0-9_-]{8,2048}\.[A-Za-z0-9_-]{43}$/u;
const VIEW_TOKEN_RE = /^[A-Za-z0-9._:-]{1,256}$/u;
const CONTROL_CHAR_RE = /[\u0000-\u001F\u007F-\u009F]/u;
const PEM_PUBLIC_KEY_RE = /^-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=\n]+\n-----END PUBLIC KEY-----$/u;
const JWT_COMPACT_RE = /^[A-Za-z0-9_-]{10,4096}\.[A-Za-z0-9_-]{10,8192}\.[A-Za-z0-9_-]{10,1024}$/u;
const PAIRING_CODE_RE = /^[0-9]{6}$/u;

const B64URL_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
const B64URL_LOOKUP = new Int16Array(128).fill(-1);
for (let i = 0; i < B64URL_ALPHABET.length; i += 1) {
  B64URL_LOOKUP[B64URL_ALPHABET.charCodeAt(i)] = i;
}

export function encodeBase64Url(bytes: Uint8Array): string {
  let out = "";
  let i = 0;
  for (; i + 2 < bytes.length; i += 3) {
    const n = (bytes[i]! << 16) | (bytes[i + 1]! << 8) | bytes[i + 2]!;
    out += B64URL_ALPHABET[(n >>> 18) & 63];
    out += B64URL_ALPHABET[(n >>> 12) & 63];
    out += B64URL_ALPHABET[(n >>> 6) & 63];
    out += B64URL_ALPHABET[n & 63];
  }
  const rem = bytes.length - i;
  if (rem === 1) {
    const n = bytes[i]! << 16;
    out += B64URL_ALPHABET[(n >>> 18) & 63];
    out += B64URL_ALPHABET[(n >>> 12) & 63];
  } else if (rem === 2) {
    const n = (bytes[i]! << 16) | (bytes[i + 1]! << 8);
    out += B64URL_ALPHABET[(n >>> 18) & 63];
    out += B64URL_ALPHABET[(n >>> 12) & 63];
    out += B64URL_ALPHABET[(n >>> 6) & 63];
  }
  return out;
}

export function decodeBase64Url(value: string): Uint8Array | null {
  if (!BASE64URL_RE.test(value)) return null;
  const rem = value.length % 4;
  if (rem === 1) return null;
  const byteLen = Math.floor((value.length * 3) / 4);
  const out = new Uint8Array(byteLen);
  let outIndex = 0;
  let i = 0;
  for (; i + 3 < value.length; i += 4) {
    const a = B64URL_LOOKUP[value.charCodeAt(i)] ?? -1;
    const b = B64URL_LOOKUP[value.charCodeAt(i + 1)] ?? -1;
    const c = B64URL_LOOKUP[value.charCodeAt(i + 2)] ?? -1;
    const d = B64URL_LOOKUP[value.charCodeAt(i + 3)] ?? -1;
    if ((a | b | c | d) < 0) return null;
    const n = (a << 18) | (b << 12) | (c << 6) | d;
    out[outIndex++] = (n >>> 16) & 0xff;
    out[outIndex++] = (n >>> 8) & 0xff;
    out[outIndex++] = n & 0xff;
  }
  if (rem === 2) {
    const a = B64URL_LOOKUP[value.charCodeAt(i)] ?? -1;
    const b = B64URL_LOOKUP[value.charCodeAt(i + 1)] ?? -1;
    if ((a | b) < 0 || (b & 0x0f) !== 0) return null;
    out[outIndex++] = (a << 2) | (b >>> 4);
  } else if (rem === 3) {
    const a = B64URL_LOOKUP[value.charCodeAt(i)] ?? -1;
    const b = B64URL_LOOKUP[value.charCodeAt(i + 1)] ?? -1;
    const c = B64URL_LOOKUP[value.charCodeAt(i + 2)] ?? -1;
    if ((a | b | c) < 0 || (c & 0x03) !== 0) return null;
    out[outIndex++] = (a << 2) | (b >>> 4);
    out[outIndex++] = ((b & 0x0f) << 4) | (c >>> 2);
  }
  return out;
}

export function sha256Hex(input: Uint8Array | string): string {
  const bytes = typeof input === "string" ? utf8Encoder.encode(input) : input;
  return bytesToHex(sha256(bytes));
}

export function sha256Base64Url(input: Uint8Array | string): string {
  const bytes = typeof input === "string" ? utf8Encoder.encode(input) : input;
  return encodeBase64Url(sha256(bytes));
}

export function workPhoneKeyId(spkiDer: Uint8Array): string {
  return sha256Base64Url(spkiDer);
}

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

/**
 * Deterministic sorted-key JSON with no whitespace and NO Unicode normalization.
 * Matches Swift `JSONEncoder` (`.sortedKeys`, `.withoutEscapingSlashes`) and
 * Python `json.dumps(..., sort_keys=True, separators=(",", ":"), ensure_ascii=False)`.
 */
export function workPhoneSortedJson(value: unknown): string {
  if (value === null || typeof value === "boolean") {
    return JSON.stringify(value);
  }
  if (typeof value === "number") {
    if (!Number.isSafeInteger(value)) {
      throw new TypeError("workPhoneSortedJson permits safe integers only");
    }
    return JSON.stringify(value);
  }
  if (typeof value === "string") {
    assertUnicodeScalars(value);
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) {
    return `[${value.map((item) => workPhoneSortedJson(item)).join(",")}]`;
  }
  if (typeof value === "object") {
    const record = value as Record<string, unknown>;
    const keys = Object.keys(record).filter((key) => record[key] !== undefined).sort();
    for (const key of keys) assertUnicodeScalars(key);
    return `{${keys.map((key) => `${JSON.stringify(key)}:${workPhoneSortedJson(record[key])}`).join(",")}}`;
  }
  throw new TypeError("unsupported value in workPhoneSortedJson");
}

/**
 * Exact signed-bytes construction for every `atum.work-phone/1` signature domain (§4, §7.1, §8.4, §9.5):
 * `"atum.work-phone.v1\0<Domain>\0"` + sorted-key JSON.
 */
export function workPhoneSignedBytes(domain: WorkPhoneSignedDomain, payload: unknown): Uint8Array {
  const prefix = `${WORK_PHONE_SIGNED_DOMAIN_PREFIX}\u0000${domain}\u0000`;
  return utf8Encoder.encode(`${prefix}${workPhoneSortedJson(payload)}`);
}

function uuidTo16Bytes(uuid: string): Uint8Array {
  if (!UUID_RE.test(uuid)) {
    throw new TypeError(`invalid lowercase UUID: ${uuid}`);
  }
  const hex = uuid.replace(/-/g, "");
  const out = new Uint8Array(16);
  for (let i = 0; i < 16; i += 1) {
    out[i] = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

/**
 * Fixed-width 6-digit zero-padded pairing display (`uint32 mod 1,000,000`, §7.2).
 */
export function formatWorkPhonePairingCode(uint32Value: number): string {
  if (!Number.isInteger(uint32Value) || uint32Value < 0 || uint32Value > 0xffffffff) {
    throw new RangeError("uint32Value must be an unsigned 32-bit integer");
  }
  const mod = uint32Value % WORK_PHONE_LIMITS.pairingCodeModulus;
  return String(mod).padStart(WORK_PHONE_LIMITS.pairingCodeDigits, "0");
}

/**
 * Cross-language pairing code formula (§7.2):
 * `d = SHA-256("atum.work-phone.v1\0PairingCode\0" || phoneIdentitySpki || phoneApprovalSpki || macIdentitySpki || uuid16(deviceServiceId) || uint32be(enrollmentEpoch))`
 * `code = formatWorkPhonePairingCode(uint32_be(d[0..4]))`
 */
export function computeWorkPhonePairingCode(input: {
  phoneIdentitySpki: Uint8Array;
  phoneApprovalSpki: Uint8Array;
  macIdentitySpki: Uint8Array;
  deviceServiceId: string;
  enrollmentEpoch: number;
}): { code: string; digestHex: string; uint32Be: number } {
  if (
    !Number.isInteger(input.enrollmentEpoch)
    || input.enrollmentEpoch < 0
    || input.enrollmentEpoch > 0xffffffff
  ) {
    throw new RangeError("enrollmentEpoch must be a uint32");
  }
  const prefix = utf8Encoder.encode(`${WORK_PHONE_SIGNED_DOMAIN_PREFIX}\u0000PairingCode\u0000`);
  const uuidBytes = uuidTo16Bytes(input.deviceServiceId);
  const epochBytes = new Uint8Array(4);
  new DataView(epochBytes.buffer).setUint32(0, input.enrollmentEpoch, false);

  const totalLen =
    prefix.length
    + input.phoneIdentitySpki.length
    + input.phoneApprovalSpki.length
    + input.macIdentitySpki.length
    + uuidBytes.length
    + epochBytes.length;
  const preimage = new Uint8Array(totalLen);
  let offset = 0;
  for (const part of [
    prefix,
    input.phoneIdentitySpki,
    input.phoneApprovalSpki,
    input.macIdentitySpki,
    uuidBytes,
    epochBytes,
  ]) {
    preimage.set(part, offset);
    offset += part.length;
  }

  const digest = sha256(preimage);
  const uint32Be = new DataView(digest.buffer, digest.byteOffset, 4).getUint32(0, false);
  return {
    code: formatWorkPhonePairingCode(uint32Be),
    digestHex: bytesToHex(digest),
    uint32Be,
  };
}

// ---------------------------------------------------------------------------
// Shared Zod primitives
// ---------------------------------------------------------------------------

const safeInt = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positiveInt = safeInt.min(1);
const uuidSchema = z.string().regex(UUID_RE);
const sha256Schema = z.string().regex(SHA256_HEX_RE);
const base64UrlSchema = z.string().min(1).regex(BASE64URL_RE);
const keyIdSchema = z.string().length(43).regex(BASE64URL_RE);
const p256SigSchema = z.string().length(86).regex(BASE64URL_RE);
const rfc3339Schema = z.string().regex(RFC3339_RE);
const httpsOriginSchema = z.string().regex(HTTPS_ORIGIN_RE);
const opaqueIdSchema = z.string().regex(OPAQUE_ID_RE);
const cursorTokenSchema = z.string().regex(CURSOR_TOKEN_RE);
const pemPublicKeySchema = z.string().check(utf16Min(64)).check(utf16Max(4096)).regex(PEM_PUBLIC_KEY_RE);

function codePointLength(value: string): number {
  let count = 0;
  for (const _cp of value) count += 1;
  return count;
}

const displayNameSchema = z
  .string()
  .refine(
    (value) => {
      const len = codePointLength(value);
      return len >= WORK_PHONE_LIMITS.displayNameMinCodePoints
        && len <= WORK_PHONE_LIMITS.displayNameMaxCodePoints;
    },
    "displayName must be 1..64 Unicode code points",
  )
  .refine((value) => !CONTROL_CHAR_RE.test(value), "displayName must not contain control characters");

// ---------------------------------------------------------------------------
// 5-part View Revision (§6.4, Astra R2 P1-1) — NO ifView / unchanged
// ---------------------------------------------------------------------------

export const WorkPhoneViewRevisionSchema = z.strictObject({
  processEpoch: uuidSchema,
  settingsGen: safeInt,
  scopeGen: safeInt,
  chainDigest: sha256Schema,
  rev: safeInt,
});
export type WorkPhoneViewRevision = z.infer<typeof WorkPhoneViewRevisionSchema>;

/** Opaque wire token on responses; the phone compares it for equality only (§9). */
export const WorkPhoneViewTokenSchema = z.string().regex(VIEW_TOKEN_RE);
export type WorkPhoneViewToken = z.infer<typeof WorkPhoneViewTokenSchema>;

export function encodeWorkPhoneView(view: WorkPhoneViewRevision): string {
  const parsed = WorkPhoneViewRevisionSchema.parse(view);
  return `v1:${parsed.processEpoch}:${parsed.settingsGen}:${parsed.scopeGen}:${parsed.rev}:${parsed.chainDigest}`;
}

export function parseWorkPhoneView(token: string): WorkPhoneViewRevision | null {
  const parts = token.split(":");
  if (parts.length !== 6 || parts[0] !== "v1") return null;
  const settingsGen = Number(parts[2]);
  const scopeGen = Number(parts[3]);
  const rev = Number(parts[4]);
  if (
    String(settingsGen) !== parts[2]
    || String(scopeGen) !== parts[3]
    || String(rev) !== parts[4]
  ) {
    return null;
  }
  const parsed = WorkPhoneViewRevisionSchema.safeParse({
    processEpoch: parts[1],
    settingsGen,
    scopeGen,
    rev,
    chainDigest: parts[5],
  });
  return parsed.success ? parsed.data : null;
}

export function workPhoneViewsEqual(a: WorkPhoneViewRevision, b: WorkPhoneViewRevision): boolean {
  return (
    a.processEpoch === b.processEpoch
    && a.settingsGen === b.settingsGen
    && a.scopeGen === b.scopeGen
    && a.chainDigest === b.chainDigest
    && a.rev === b.rev
  );
}

// ---------------------------------------------------------------------------
// P-0: /api/matrix/v1/me capability negotiation (spec/mobile-native-api/v1.6)
// ---------------------------------------------------------------------------

export const WorkPhoneCapabilityEntrySchema = z.strictObject({
  contract: z.literal(WORK_PHONE_CONTRACT),
  entitled: z.boolean(),
});
export type WorkPhoneCapabilityEntry = z.infer<typeof WorkPhoneCapabilityEntrySchema>;

/** Personal-only v1: `company_work` is strictly absent (§3, §8.1). */
export const MobileMeAccountCapabilitiesSchema = z.strictObject({
  work_relay: WorkPhoneCapabilityEntrySchema.optional(),
});

export const MobileMeCapabilitiesSchema = z.strictObject({
  revision: z.string().check(utf16Min(1)).check(utf16Max(128)).regex(/^[A-Za-z0-9._:-]+$/u),
  account: MobileMeAccountCapabilitiesSchema,
  companies: z.strictObject({}),
});
export type MobileMeCapabilities = z.infer<typeof MobileMeCapabilitiesSchema>;

export const MobileMeV16BrowserResponseSchema = z.strictObject({
  issuer: z.string().check(utf16Min(1)).check(utf16Max(512)),
  subject: z.string().check(utf16Min(1)).check(utf16Max(256)),
  principal: uuidSchema,
});
export type MobileMeV16BrowserResponse = z.infer<typeof MobileMeV16BrowserResponseSchema>;

export const MobileMeV16NativeResponseSchema = z.strictObject({
  issuer: z.string().check(utf16Min(1)).check(utf16Max(512)),
  subject: z.string().check(utf16Min(1)).check(utf16Max(256)),
  principal: uuidSchema,
  betaFeatures: z.boolean(),
  capabilities: MobileMeCapabilitiesSchema.optional(),
});
export type MobileMeV16NativeResponse = z.infer<typeof MobileMeV16NativeResponseSchema>;

export const MobileMeV16ResponseSchema = z.union([
  MobileMeV16NativeResponseSchema,
  MobileMeV16BrowserResponseSchema,
]);

/**
 * Reference evaluator for §8.1 & §15 B-1..B-6 `/me` block-presence rules.
 */
export function evaluateMobileMeResponse(input: {
  caller: "native" | "browser";
  capabilitiesHeaderPresent: boolean;
  flagEnabled: boolean;
  audience: "internal" | "public" | "lookup_failed";
  targetAudience: "internal" | "public";
  issuer: string;
  subject: string;
  principal: string;
  revision: string;
}): MobileMeV16BrowserResponse | MobileMeV16NativeResponse {
  const base = {
    issuer: input.issuer,
    subject: input.subject,
    principal: input.principal,
  };
  if (input.caller === "browser") {
    return base;
  }
  const betaFeatures = input.audience === "internal";
  if (!input.capabilitiesHeaderPresent) {
    return { ...base, betaFeatures };
  }
  const account: z.infer<typeof MobileMeAccountCapabilitiesSchema> = {};
  if (input.flagEnabled && input.audience !== "lookup_failed") {
    account.work_relay = {
      contract: WORK_PHONE_CONTRACT,
      entitled: input.audience === "internal" || input.targetAudience === "public",
    };
  }
  return {
    ...base,
    betaFeatures,
    capabilities: {
      revision: input.revision,
      account,
      companies: {},
    },
  };
}

// ---------------------------------------------------------------------------
// P-1: Platform phone routes & Ed25519 assertion (§8.3, §8.4, §14.1)
// ---------------------------------------------------------------------------

export const WorkPhonePurposeSchema = z.enum(WORK_PHONE_PURPOSES);
export const WorkPhonePlatformRefusalCodeSchema = z.enum(WORK_PHONE_PLATFORM_REFUSAL_CODES);
export const WorkPhoneDoorRefusalCodeSchema = z.enum(WORK_PHONE_DOOR_REFUSAL_CODES);

export const WorkPhoneRegisterBodySchema = z.strictObject({
  phoneId: uuidSchema,
  displayName: displayNameSchema,
  identityKey: base64UrlSchema,
  approvalKey: base64UrlSchema,
  epoch: positiveInt,
  issuedAt: safeInt,
  previousApprovalKid: keyIdSchema.optional(),
});
export type WorkPhoneRegisterBody = z.infer<typeof WorkPhoneRegisterBodySchema>;

export const WorkPhoneRegisterRequestSchema = z
  .strictObject({
    body: WorkPhoneRegisterBodySchema,
    sigs: z.strictObject({
      identity: p256SigSchema,
      approval: p256SigSchema,
      previousApproval: p256SigSchema.optional(),
    }),
  })
  .superRefine((value, ctx) => {
    const hasPrevKid = value.body.previousApprovalKid !== undefined;
    const hasPrevSig = value.sigs.previousApproval !== undefined;
    if (hasPrevKid !== hasPrevSig) {
      ctx.addIssue({
        code: "custom",
        path: ["sigs", "previousApproval"],
        message: "previousApprovalKid and previousApproval signature must be present together",
      });
    }
    if (value.body.identityKey === value.body.approvalKey) {
      ctx.addIssue({
        code: "custom",
        path: ["body", "approvalKey"],
        message: "identityKey and approvalKey must be distinct keys",
      });
    }
  });
export type WorkPhoneRegisterRequest = z.infer<typeof WorkPhoneRegisterRequestSchema>;

export const WorkPhoneRegisterResponseSchema = z.strictObject({
  phoneId: uuidSchema,
  epoch: positiveInt,
  state: z.literal("active"),
  identityKeyId: keyIdSchema,
  approvalKeyId: keyIdSchema,
});
export type WorkPhoneRegisterResponse = z.infer<typeof WorkPhoneRegisterResponseSchema>;

export const WorkPhoneRevokeResponseSchema = z.strictObject({
  phoneId: uuidSchema,
  state: z.literal("revoked"),
});
export type WorkPhoneRevokeResponse = z.infer<typeof WorkPhoneRevokeResponseSchema>;

export const WorkPhoneHostLivenessSchema = z.strictObject({
  state: z.enum(["online", "sleeping", "offline"]),
  lastSeenAt: rfc3339Schema.nullable(),
});

export const WorkPhoneHostEntrySchema = z
  .strictObject({
    deviceServiceId: uuidSchema,
    displayName: displayNameSchema,
    enrollmentEpoch: positiveInt,
    identityKey: base64UrlSchema,
    liveness: WorkPhoneHostLivenessSchema,
    work: z.enum(WORK_PHONE_HOST_WORK_STATES),
    access: z.enum(WORK_PHONE_HOST_ACCESS_STATES),
    purposes: z.array(WorkPhonePurposeSchema).max(WORK_PHONE_PURPOSES.length),
  })
  .superRefine((value, ctx) => {
    if (new Set(value.purposes).size !== value.purposes.length) {
      ctx.addIssue({ code: "custom", path: ["purposes"], message: "purposes must be unique" });
    }
    if (value.access !== "ready" && value.purposes.length > 0) {
      ctx.addIssue({
        code: "custom",
        path: ["purposes"],
        message: "non-ready host must carry empty purposes",
      });
    }
    if (
      (value.purposes.includes("reply") || value.purposes.includes("decide"))
      && !value.purposes.includes("read")
    ) {
      ctx.addIssue({
        code: "custom",
        path: ["purposes"],
        message: "read purpose is required whenever reply or decide is granted",
      });
    }
  });
export type WorkPhoneHostEntry = z.infer<typeof WorkPhoneHostEntrySchema>;

export const WorkPhoneHostsResponseSchema = z.strictObject({
  revision: safeInt,
  hosts: z.array(WorkPhoneHostEntrySchema).max(64),
});
export type WorkPhoneHostsResponse = z.infer<typeof WorkPhoneHostsResponseSchema>;

export const WorkPhoneMintRequestSchema = z.strictObject({
  deviceServiceId: uuidSchema,
  purpose: WorkPhonePurposeSchema,
  iat: safeInt,
  nonce: z.string().check(utf16Min(16)).check(utf16Max(128)).regex(BASE64URL_RE),
  sig: p256SigSchema,
});
export type WorkPhoneMintRequest = z.infer<typeof WorkPhoneMintRequestSchema>;

export const WorkPhoneMintResponseSchema = z.strictObject({
  assertion: z.string().regex(JWT_COMPACT_RE),
  expiresAt: safeInt,
  endpoint: httpsOriginSchema,
});
export type WorkPhoneMintResponse = z.infer<typeof WorkPhoneMintResponseSchema>;

export const WorkPhoneJwksKeySchema = z.strictObject({
  kty: z.literal("OKP"),
  crv: z.literal("Ed25519"),
  x: z.string().length(43).regex(BASE64URL_RE),
  kid: keyIdSchema,
  alg: z.literal("EdDSA"),
  use: z.literal("sig"),
});

export const WorkPhoneJwksResponseSchema = z.strictObject({
  keys: z.array(WorkPhoneJwksKeySchema).min(1).max(8),
});
export type WorkPhoneJwksResponse = z.infer<typeof WorkPhoneJwksResponseSchema>;

export const WorkPhonePlatformErrorResponseSchema = z.strictObject({
  error: WorkPhonePlatformRefusalCodeSchema,
});
export type WorkPhonePlatformErrorResponse = z.infer<typeof WorkPhonePlatformErrorResponseSchema>;

// ---------------------------------------------------------------------------
// Assertion JWT Header & Claims (§8.3, §14.1)
// ---------------------------------------------------------------------------

export const WorkPhoneAssertionHeaderSchema = z.strictObject({
  alg: z.literal("EdDSA"),
  typ: z.literal(WORK_PHONE_ASSERTION_TYP),
  kid: keyIdSchema,
});
export type WorkPhoneAssertionHeader = z.infer<typeof WorkPhoneAssertionHeaderSchema>;

export const WorkPhoneAssertionClaimsSchema = z
  .strictObject({
    iss: httpsOriginSchema,
    aud: z
      .string()
      .regex(/^atum-work-phone:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u),
    sub: uuidSchema,
    iat: safeInt,
    exp: safeInt,
    jti: uuidSchema,
    space: z.literal("personal"),
    purpose: WorkPhonePurposeSchema,
    mac: z.strictObject({
      id: uuidSchema,
      epoch: positiveInt,
      route: positiveInt,
    }),
    env: uuidSchema,
    phone: z.strictObject({
      id: uuidSchema,
      epoch: positiveInt,
    }),
    cnf: z.strictObject({
      jkt: keyIdSchema,
    }),
    grant_gen: positiveInt,
    cls_gen: safeInt,
  })
  .superRefine((value, ctx) => {
    if (value.aud !== `atum-work-phone:${value.mac.id}`) {
      ctx.addIssue({
        code: "custom",
        path: ["aud"],
        message: "aud must equal atum-work-phone:<mac.id>",
      });
    }
    if (value.exp <= value.iat || value.exp - value.iat > WORK_PHONE_LIMITS.assertionLifetimeMaxSeconds) {
      ctx.addIssue({
        code: "custom",
        path: ["exp"],
        message: "assertion lifetime must be 1..60 seconds",
      });
    }
  });
export type WorkPhoneAssertionClaims = z.infer<typeof WorkPhoneAssertionClaimsSchema>;

export type WorkPhoneAssertionConformanceContext = {
  expectedIssuer: string;
  expectedOwner: string;
  expectedMacId: string;
  expectedMacEpoch: number;
  expectedMacRoute: number;
  expectedEnv: string;
  expectedPhoneId: string;
  expectedPhoneEpoch: number;
  expectedPhoneKeyId: string;
  expectedPurpose: WorkPhonePurpose;
  expectedGrantGen: number;
  expectedClsGen: number;
  nowSeconds: number;
};

export type WorkPhoneAssertionConformanceResult =
  | { ok: true; claims: WorkPhoneAssertionClaims }
  | {
      ok: false;
      reason:
        | "invalid_header"
        | "invalid_claims"
        | "wrong_issuer"
        | "wrong_owner"
        | "wrong_mac"
        | "wrong_mac_epoch"
        | "wrong_mac_route"
        | "wrong_environment"
        | "wrong_phone"
        | "wrong_phone_epoch"
        | "wrong_phone_key"
        | "wrong_purpose"
        | "wrong_grant_gen"
        | "wrong_cls_gen"
        | "expired"
        | "not_yet_valid";
    };

/**
 * Pure conformance evaluator for §7.3 & §14.1 assertion rules (after EdDSA signature check).
 */
export function checkWorkPhoneAssertionConformance(
  headerInput: unknown,
  claimsInput: unknown,
  ctx: WorkPhoneAssertionConformanceContext,
): WorkPhoneAssertionConformanceResult {
  const header = WorkPhoneAssertionHeaderSchema.safeParse(headerInput);
  if (!header.success) return { ok: false, reason: "invalid_header" };
  const parsed = WorkPhoneAssertionClaimsSchema.safeParse(claimsInput);
  if (!parsed.success) return { ok: false, reason: "invalid_claims" };
  const claims = parsed.data;
  if (claims.iss !== ctx.expectedIssuer) return { ok: false, reason: "wrong_issuer" };
  if (claims.sub !== ctx.expectedOwner) return { ok: false, reason: "wrong_owner" };
  if (claims.mac.id !== ctx.expectedMacId) return { ok: false, reason: "wrong_mac" };
  if (claims.mac.epoch !== ctx.expectedMacEpoch) return { ok: false, reason: "wrong_mac_epoch" };
  if (claims.mac.route !== ctx.expectedMacRoute) return { ok: false, reason: "wrong_mac_route" };
  if (claims.env !== ctx.expectedEnv) return { ok: false, reason: "wrong_environment" };
  if (claims.phone.id !== ctx.expectedPhoneId) return { ok: false, reason: "wrong_phone" };
  if (claims.phone.epoch !== ctx.expectedPhoneEpoch) return { ok: false, reason: "wrong_phone_epoch" };
  if (claims.cnf.jkt !== ctx.expectedPhoneKeyId) return { ok: false, reason: "wrong_phone_key" };
  if (claims.purpose !== ctx.expectedPurpose) return { ok: false, reason: "wrong_purpose" };
  if (claims.grant_gen !== ctx.expectedGrantGen) return { ok: false, reason: "wrong_grant_gen" };
  if (claims.cls_gen !== ctx.expectedClsGen) return { ok: false, reason: "wrong_cls_gen" };
  const skew = WORK_PHONE_LIMITS.clockSkewToleranceSeconds;
  if (ctx.nowSeconds > claims.exp + skew) return { ok: false, reason: "expired" };
  if (ctx.nowSeconds + skew < claims.iat) return { ok: false, reason: "not_yet_valid" };
  return { ok: true, claims };
}

// ---------------------------------------------------------------------------
// Mac operations (spec/work-route/v1.7, §4, §7.1, §8.4)
// ---------------------------------------------------------------------------

export const WorkPhoneHostGrantSchema = z.strictObject({
  phoneId: uuidSchema,
  phoneEpoch: positiveInt,
  purpose: WorkPhonePurposeSchema,
  generation: positiveInt,
});
export type WorkPhoneHostGrant = z.infer<typeof WorkPhoneHostGrantSchema>;

export const WorkPhoneHostStatementSchema = z
  .strictObject({
    deviceServiceId: uuidSchema,
    enrollmentEpoch: positiveInt,
    routeEpoch: positiveInt,
    owner: uuidSchema,
    environmentId: uuidSchema,
    environmentKeyPem: pemPublicKeySchema,
    endpoint: httpsOriginSchema,
    doorContract: z.literal(WORK_PHONE_CONTRACT),
    managed: z.boolean(),
    grants: z.array(WorkPhoneHostGrantSchema).max(24),
    classGen: safeInt,
    issuedAt: safeInt,
    expiresAt: safeInt,
  })
  .superRefine((value, ctx) => {
    if (value.expiresAt <= value.issuedAt) {
      ctx.addIssue({ code: "custom", path: ["expiresAt"], message: "expiresAt must follow issuedAt" });
    }
    if (value.expiresAt - value.issuedAt > WORK_PHONE_LIMITS.hostStatementTtlMs) {
      ctx.addIssue({
        code: "custom",
        path: ["expiresAt"],
        message: "statement lifetime must not exceed 900,000 ms (15 minutes)",
      });
    }
    const seen = new Set<string>();
    for (const grant of value.grants) {
      const key = `${grant.phoneId}:${grant.phoneEpoch}:${grant.purpose}`;
      if (seen.has(key)) {
        ctx.addIssue({ code: "custom", path: ["grants"], message: "duplicate grant tuple" });
      }
      seen.add(key);
    }
  });
export type WorkPhoneHostStatement = z.infer<typeof WorkPhoneHostStatementSchema>;

export const WorkPhoneHostSetRequestSchema = z
  .strictObject({
    statement: WorkPhoneHostStatementSchema,
    ttlMs: z.number().int().min(1).max(WORK_PHONE_LIMITS.hostStatementTtlMs),
    signature: p256SigSchema,
    environmentSig: base64UrlSchema,
  })
  .superRefine((value, ctx) => {
    if (value.statement.expiresAt - value.statement.issuedAt !== value.ttlMs) {
      ctx.addIssue({
        code: "custom",
        path: ["ttlMs"],
        message: "ttlMs must equal statement.expiresAt - statement.issuedAt",
      });
    }
  });
export type WorkPhoneHostSetRequest = z.infer<typeof WorkPhoneHostSetRequestSchema>;

export type WorkPhoneSchemaInvariantRule =
  | {
      id: string;
      op: "difference_bounds";
      left: string;
      right: string;
      min?: number;
      minExclusive?: number;
      max?: number;
      maxExclusive?: number;
    }
  | {
      id: string;
      op: "eq_sum";
      left: string;
      right: readonly string[];
      offset?: number;
    };

function lookupDottedPath(root: unknown, dotted: string): unknown {
  let cur: unknown = root;
  for (const segment of dotted.split(".")) {
    if (cur === null || typeof cur !== "object" || !(segment in (cur as Record<string, unknown>))) {
      return undefined;
    }
    cur = (cur as Record<string, unknown>)[segment];
  }
  return cur;
}

/**
 * Evaluates declarative `x-atum-invariants` rules embedded in published JSON Schema 2020-12
 * (`spec/work-route/v1.7/schemas.json`). Register directly as an Ajv 2020 keyword validator:
 * `ajv.addKeyword({ keyword: "x-atum-invariants", validate: evaluateWorkPhoneSchemaInvariants })`.
 */
export function evaluateWorkPhoneSchemaInvariants(
  rules: readonly WorkPhoneSchemaInvariantRule[],
  data: unknown,
): boolean {
  if (!Array.isArray(rules)) return false;
  for (const rule of rules) {
    if (rule.op === "difference_bounds") {
      const left = lookupDottedPath(data, rule.left);
      const right = lookupDottedPath(data, rule.right);
      if (typeof left !== "number" || typeof right !== "number" || !Number.isSafeInteger(left) || !Number.isSafeInteger(right)) {
        return false;
      }
      const diff = left - right;
      if (!Number.isSafeInteger(diff)) return false;
      if (rule.min !== undefined && diff < rule.min) return false;
      if (rule.minExclusive !== undefined && diff <= rule.minExclusive) return false;
      if (rule.max !== undefined && diff > rule.max) return false;
      if (rule.maxExclusive !== undefined && diff >= rule.maxExclusive) return false;
    } else if (rule.op === "eq_sum") {
      const left = lookupDottedPath(data, rule.left);
      if (typeof left !== "number" || !Number.isSafeInteger(left)) return false;
      let sum = rule.offset ?? 0;
      for (const path of rule.right) {
        const value = lookupDottedPath(data, path);
        if (typeof value !== "number" || !Number.isSafeInteger(value)) return false;
        sum += value;
        if (!Number.isSafeInteger(sum)) return false;
      }
      if (left !== sum) return false;
    } else {
      return false;
    }
  }
  return true;
}

export const WorkPhoneHostSetResponseSchema = z.strictObject({
  deviceServiceId: uuidSchema,
  enrollmentEpoch: positiveInt,
  routeEpoch: positiveInt,
  environmentId: uuidSchema,
  expiresAt: safeInt,
  recordedAt: safeInt,
});
export type WorkPhoneHostSetResponse = z.infer<typeof WorkPhoneHostSetResponseSchema>;

export const WorkPhoneHostClearRequestSchema = z.strictObject({
  deviceServiceId: uuidSchema,
});
export type WorkPhoneHostClearRequest = z.infer<typeof WorkPhoneHostClearRequestSchema>;

export const WorkPhoneHostClearResponseSchema = z.strictObject({
  deviceServiceId: uuidSchema,
  cleared: z.literal(true),
});
export type WorkPhoneHostClearResponse = z.infer<typeof WorkPhoneHostClearResponseSchema>;

export const WorkPhoneDirectoryReadRequestSchema = z.strictObject({});
export type WorkPhoneDirectoryReadRequest = z.infer<typeof WorkPhoneDirectoryReadRequestSchema>;

export const WorkPhoneDirectoryEntrySchema = z.strictObject({
  phoneId: uuidSchema,
  displayName: displayNameSchema,
  identityKey: base64UrlSchema,
  identityKeyId: keyIdSchema,
  approvalKey: base64UrlSchema,
  approvalKeyId: keyIdSchema,
  epoch: positiveInt,
  state: z.literal("active"),
  registeredAt: rfc3339Schema,
});
export type WorkPhoneDirectoryEntry = z.infer<typeof WorkPhoneDirectoryEntrySchema>;

export const WorkPhoneDirectoryReadResponseSchema = z.strictObject({
  phones: z.array(WorkPhoneDirectoryEntrySchema).max(WORK_PHONE_LIMITS.maxActivePhonesPerOwner),
});
export type WorkPhoneDirectoryReadResponse = z.infer<typeof WorkPhoneDirectoryReadResponseSchema>;

export const WorkPhoneProjectAttestationSchema = z.strictObject({
  deviceServiceId: uuidSchema,
  enrollmentEpoch: positiveInt,
  owner: uuidSchema,
  environmentId: uuidSchema,
  projectId: opaqueIdSchema,
  workspaceDigest: sha256Schema,
  managed: z.boolean(),
  attestation: z.literal("owner_personal"),
  attestedAt: safeInt,
});
export type WorkPhoneProjectAttestation = z.infer<typeof WorkPhoneProjectAttestationSchema>;

export const WorkPhoneProjectClassifyRequestSchema = z.strictObject({
  attestation: WorkPhoneProjectAttestationSchema,
  signature: p256SigSchema,
});
export type WorkPhoneProjectClassifyRequest = z.infer<typeof WorkPhoneProjectClassifyRequestSchema>;

const projectClassificationBase = {
  deviceServiceId: uuidSchema,
  environmentId: uuidSchema,
  projectId: opaqueIdSchema,
  workspaceDigest: sha256Schema,
  generation: positiveInt,
  updatedAt: rfc3339Schema,
};

export const WorkPhoneProjectClassificationRecordSchema = z.union([
  z.strictObject({
    ...projectClassificationBase,
    classification: z.literal("restricted"),
    basis: z.enum(["company_host", "managed_mac"]),
    attestedAt: rfc3339Schema.nullable(),
  }),
  z.strictObject({
    ...projectClassificationBase,
    classification: z.literal("company"),
    basis: z.literal("company_claim"),
    attestedAt: rfc3339Schema.nullable(),
  }),
  z.strictObject({
    ...projectClassificationBase,
    classification: z.literal("personal"),
    basis: z.literal("owner_attested"),
    attestedAt: rfc3339Schema,
  }),
]);
export type WorkPhoneProjectClassificationRecord = z.infer<typeof WorkPhoneProjectClassificationRecordSchema>;

export const WorkPhoneProjectClassifyResponseSchema = z.strictObject({
  record: WorkPhoneProjectClassificationRecordSchema,
});
export type WorkPhoneProjectClassifyResponse = z.infer<typeof WorkPhoneProjectClassifyResponseSchema>;

export const WorkPhoneProjectClassificationClearRequestSchema = z.strictObject({
  deviceServiceId: uuidSchema,
  environmentId: uuidSchema,
  projectId: opaqueIdSchema,
});
export type WorkPhoneProjectClassificationClearRequest = z.infer<
  typeof WorkPhoneProjectClassificationClearRequestSchema
>;

export const WorkPhoneProjectClassificationClearResponseSchema = z.strictObject({
  deviceServiceId: uuidSchema,
  environmentId: uuidSchema,
  projectId: opaqueIdSchema,
  cleared: z.literal(true),
  generation: positiveInt,
});
export type WorkPhoneProjectClassificationClearResponse = z.infer<
  typeof WorkPhoneProjectClassificationClearResponseSchema
>;

export const WorkPhoneProjectClassificationsReadRequestSchema = z.strictObject({
  deviceServiceId: uuidSchema,
  environmentId: uuidSchema.optional(),
});
export type WorkPhoneProjectClassificationsReadRequest = z.infer<
  typeof WorkPhoneProjectClassificationsReadRequestSchema
>;

export const WorkPhoneProjectClassificationsReadResponseSchema = z.strictObject({
  deviceServiceId: uuidSchema,
  generation: safeInt,
  records: z.array(WorkPhoneProjectClassificationRecordSchema).max(512),
});
export type WorkPhoneProjectClassificationsReadResponse = z.infer<
  typeof WorkPhoneProjectClassificationsReadResponseSchema
>;

// ---------------------------------------------------------------------------
// Approval Evidence canonical bytes & 3 proven callbacks (§6.6)
// ---------------------------------------------------------------------------

export const WorkPhoneCanonicalEvidenceSchema = z
  .strictObject({
    v: z.literal(1),
    request: opaqueIdSchema,
    provider: z.enum(["codex", "claude"]),
    form: z.enum(["line", "argv"]),
    line: z.string().min(1).nullable(),
    argv: z.array(z.string()).min(1).nullable(),
    cwd: z.string().nullable(),
    timeoutMs: positiveInt.nullable(),
    background: z.boolean().nullable(),
    reason: z.string().nullable(),
  })
  .superRefine((value, ctx) => {
    if (value.form === "line" && (value.line === null || value.argv !== null)) {
      ctx.addIssue({
        code: "custom",
        path: ["line"],
        message: "form=line requires non-empty line and null argv",
      });
    }
    if (value.form === "argv" && (value.argv === null || value.line !== null)) {
      ctx.addIssue({
        code: "custom",
        path: ["argv"],
        message: "form=argv requires non-empty argv and null line",
      });
    }
  });
export type WorkPhoneCanonicalEvidence = z.infer<typeof WorkPhoneCanonicalEvidenceSchema>;

/**
 * Exact §6.6 fixed-key-order canonical JSON serializer for approval evidence.
 * Strings are NEVER trimmed, joined, re-quoted, or Unicode-normalized.
 */
export function canonicalizeWorkPhoneApprovalEvidence(input: WorkPhoneCanonicalEvidence): string {
  const e = WorkPhoneCanonicalEvidenceSchema.parse(input);
  for (const s of [e.request, e.line, e.cwd, e.reason, ...(e.argv ?? [])]) {
    if (typeof s === "string") assertUnicodeScalars(s);
  }
  const fields: Array<[string, string]> = [
    ["v", "1"],
    ["request", JSON.stringify(e.request)],
    ["provider", JSON.stringify(e.provider)],
    ["form", JSON.stringify(e.form)],
    ["line", e.line === null ? "null" : JSON.stringify(e.line)],
    ["argv", e.argv === null ? "null" : `[${e.argv.map((arg) => JSON.stringify(arg)).join(",")}]`],
    ["cwd", e.cwd === null ? "null" : JSON.stringify(e.cwd)],
    ["timeoutMs", e.timeoutMs === null ? "null" : String(e.timeoutMs)],
    ["background", e.background === null ? "null" : String(e.background)],
    ["reason", e.reason === null ? "null" : JSON.stringify(e.reason)],
  ];
  return `{${fields.map(([k, v]) => `"${k}":${v}`).join(",")}}`;
}

export function buildWorkPhoneApprovalEvidence(input: WorkPhoneCanonicalEvidence): {
  canonical: string;
  canonicalB64: string;
  sha256: string;
} {
  const canonical = canonicalizeWorkPhoneApprovalEvidence(input);
  const bytes = utf8Encoder.encode(canonical);
  return {
    canonical,
    canonicalB64: encodeBase64Url(bytes),
    sha256: sha256Hex(bytes),
  };
}

export const WorkPhoneApprovalEvidenceWireSchema = z.strictObject({
  canonicalB64: base64UrlSchema,
  sha256: sha256Schema,
});
export type WorkPhoneApprovalEvidenceWire = z.infer<typeof WorkPhoneApprovalEvidenceWireSchema>;

export function verifyWorkPhoneApprovalEvidence(
  wire: WorkPhoneApprovalEvidenceWire,
):
  | { ok: true; canonical: string; evidence: WorkPhoneCanonicalEvidence }
  | {
      ok: false;
      reason:
        | "invalid_base64url"
        | "invalid_utf8"
        | "sha256_mismatch"
        | "invalid_json"
        | "invalid_schema"
        | "non_canonical_bytes";
    } {
  const decoded = decodeBase64Url(wire.canonicalB64);
  if (decoded === null) return { ok: false, reason: "invalid_base64url" };
  if (sha256Hex(decoded) !== wire.sha256) return { ok: false, reason: "sha256_mismatch" };
  let text: string;
  try {
    text = utf8DecoderFatal.decode(decoded);
  } catch {
    return { ok: false, reason: "invalid_utf8" };
  }
  let parsedJson: unknown;
  try {
    parsedJson = JSON.parse(text);
  } catch {
    return { ok: false, reason: "invalid_json" };
  }
  const parsed = WorkPhoneCanonicalEvidenceSchema.safeParse(parsedJson);
  if (!parsed.success) return { ok: false, reason: "invalid_schema" };
  const expected = canonicalizeWorkPhoneApprovalEvidence(parsed.data);
  if (expected !== text) return { ok: false, reason: "non_canonical_bytes" };
  return { ok: true, canonical: text, evidence: parsed.data };
}

export type WorkPhoneApprovalCallbackInput =
  | {
      callback: "codex_modern";
      request: string;
      kind?: string | null;
      command?: string | null;
      cwd?: string | null;
      reason?: string | null;
      networkApprovalContext?: unknown;
    }
  | {
      callback: "codex_legacy";
      request: string;
      command?: readonly string[] | null;
      cwd?: string | null;
      reason?: string | null;
    }
  | {
      callback: "claude_tool";
      request: string;
      toolName: string;
      toolInput: Record<string, unknown>;
      cwd?: string | null;
    };

const CLAUDE_BASH_ALLOWED_KEYS = new Set(["command", "description", "timeout", "run_in_background"]);

/**
 * Exact §6.6 3-callback allowlist for proven command approval evidence.
 * Returns `null` for every non-proven callback (forcing Deny-only on the phone).
 */
export function extractProvenCommandApprovalEvidence(
  input: WorkPhoneApprovalCallbackInput,
): { canonical: string; canonicalB64: string; sha256: string; evidence: WorkPhoneCanonicalEvidence } | null {
  if (!OPAQUE_ID_RE.test(input.request)) return null;

  if (input.callback === "codex_modern") {
    if (input.kind !== undefined && input.kind !== null && input.kind !== "command") return null;
    if (input.networkApprovalContext !== undefined && input.networkApprovalContext !== null) return null;
    if (typeof input.command !== "string" || input.command.length === 0) return null;
    const evidence: WorkPhoneCanonicalEvidence = {
      v: 1,
      request: input.request,
      provider: "codex",
      form: "line",
      line: input.command,
      argv: null,
      cwd: input.cwd ?? null,
      timeoutMs: null,
      background: null,
      reason: input.reason ?? null,
    };
    return { ...buildWorkPhoneApprovalEvidence(evidence), evidence };
  }

  if (input.callback === "codex_legacy") {
    if (!Array.isArray(input.command) || input.command.length === 0) return null;
    if (!input.command.every((part) => typeof part === "string")) return null;
    const evidence: WorkPhoneCanonicalEvidence = {
      v: 1,
      request: input.request,
      provider: "codex",
      form: "argv",
      line: null,
      argv: [...input.command],
      cwd: input.cwd ?? null,
      timeoutMs: null,
      background: null,
      reason: input.reason ?? null,
    };
    return { ...buildWorkPhoneApprovalEvidence(evidence), evidence };
  }

  // claude_tool
  if (input.toolName !== "bash") return null;
  if (!input.toolInput || typeof input.toolInput !== "object" || Array.isArray(input.toolInput)) return null;
  for (const key of Object.keys(input.toolInput)) {
    if (!CLAUDE_BASH_ALLOWED_KEYS.has(key)) return null;
  }
  const command = input.toolInput.command;
  if (typeof command !== "string" || command.length === 0) return null;
  const description = input.toolInput.description;
  if (description !== undefined && description !== null && typeof description !== "string") return null;
  const timeout = input.toolInput.timeout;
  if (
    timeout !== undefined
    && timeout !== null
    && (!Number.isInteger(timeout) || (timeout as number) < 1 || (timeout as number) > Number.MAX_SAFE_INTEGER)
  ) {
    return null;
  }
  const runInBackground = input.toolInput.run_in_background;
  if (runInBackground !== undefined && runInBackground !== null && typeof runInBackground !== "boolean") {
    return null;
  }

  const evidence: WorkPhoneCanonicalEvidence = {
    v: 1,
    request: input.request,
    provider: "claude",
    form: "line",
    line: command,
    argv: null,
    cwd: input.cwd ?? null,
    timeoutMs: (timeout as number | null | undefined) ?? null,
    background: (runInBackground as boolean | null | undefined) ?? null,
    reason: (description as string | null | undefined) ?? null,
  };
  return { ...buildWorkPhoneApprovalEvidence(evidence), evidence };
}

// ---------------------------------------------------------------------------
// Door wire contract: reads, rows, items, questions, cursors (§9.1–§9.4)
// ---------------------------------------------------------------------------

export const WorkPhoneStatusResponseSchema = z.strictObject({
  door: z.literal(WORK_PHONE_CONTRACT),
  visibility: z.enum(["verified", "unavailable"]),
  projects: safeInt,
  granted: z.strictObject({
    reply: z.boolean(),
    decide: z.boolean(),
  }),
});
export type WorkPhoneStatusResponse = z.infer<typeof WorkPhoneStatusResponseSchema>;

/** Query parameters for `GET /threads`. Strictly forbids `ifView` (Astra R2 P1-2). */
export const WorkPhoneThreadsListQuerySchema = z.strictObject({
  group: z.enum(WORK_PHONE_THREAD_GROUPS),
  cursor: cursorTokenSchema.optional(),
});
export type WorkPhoneThreadsListQuery = z.infer<typeof WorkPhoneThreadsListQuerySchema>;

export const WorkPhoneRowDiffSchema = z.strictObject({
  files: safeInt,
  additions: safeInt,
  deletions: safeInt,
});

export const WorkPhoneRowPendingSchema = z.strictObject({
  id: opaqueIdSchema,
  kind: z.enum(WORK_PHONE_REQUEST_KINDS),
  createdAt: rfc3339Schema,
});

export const WorkPhoneRowSchema = z
  .strictObject({
    id: opaqueIdSchema,
    title: z.string().check(utf16Max(512)),
    project: z.string().check(utf16Min(1)).check(utf16Max(256)),
    branch: z.string().check(utf16Min(1)).check(utf16Max(256)).nullable(),
    state: z.enum(WORK_PHONE_ROW_STATES),
    steps: safeInt,
    elapsedMs: safeInt,
    updatedAt: rfc3339Schema,
    diff: WorkPhoneRowDiffSchema.nullable(),
    pending: WorkPhoneRowPendingSchema.nullable(),
    pendingCount: safeInt,
  })
  .superRefine((value, ctx) => {
    const hasBlockingPending = value.pendingCount > 0;
    if (hasBlockingPending && value.pending === null) {
      ctx.addIssue({
        code: "custom",
        path: ["pending"],
        message: "pendingCount > 0 requires oldest blocking pending request",
      });
    }
    if (!hasBlockingPending && value.pending !== null) {
      ctx.addIssue({
        code: "custom",
        path: ["pending"],
        message: "pendingCount === 0 requires pending === null",
      });
    }
    if (hasBlockingPending !== (value.state === "needs_you")) {
      ctx.addIssue({
        code: "custom",
        path: ["state"],
        message: "state === needs_you iff pendingCount >= 1",
      });
    }
  });
export type WorkPhoneRow = z.infer<typeof WorkPhoneRowSchema>;

export const WorkPhoneThreadsCountsSchema = z.strictObject({
  needs_you: safeInt,
  running: safeInt,
  recent: safeInt,
});

/** First-page list response. Strictly forbids `unchanged` (Astra R2 P1-2). */
export const WorkPhoneThreadsFirstPageResponseSchema = z.strictObject({
  view: WorkPhoneViewTokenSchema,
  counts: WorkPhoneThreadsCountsSchema,
  threads: z.array(WorkPhoneRowSchema).max(WORK_PHONE_LIMITS.listPageSize),
  next: cursorTokenSchema.nullable(),
});
export type WorkPhoneThreadsFirstPageResponse = z.infer<typeof WorkPhoneThreadsFirstPageResponseSchema>;

export const WorkPhoneThreadsNextPageResponseSchema = z.strictObject({
  view: WorkPhoneViewTokenSchema,
  threads: z.array(WorkPhoneRowSchema).max(WORK_PHONE_LIMITS.listPageSize),
  next: cursorTokenSchema.nullable(),
});
export type WorkPhoneThreadsNextPageResponse = z.infer<typeof WorkPhoneThreadsNextPageResponseSchema>;

export const WorkPhoneQuestionOptionSchema = z.strictObject({
  index: safeInt,
  label: z.string().check(utf16Min(1)).check(utf16Max(512)),
  description: z.string().check(utf16Max(1024)),
});
export type WorkPhoneQuestionOption = z.infer<typeof WorkPhoneQuestionOptionSchema>;

export const WorkPhoneQuestionSchema = z
  .strictObject({
    id: opaqueIdSchema,
    header: z.string().check(utf16Max(256)),
    prompt: z.string().check(utf16Min(1)).check(utf16Max(4096)),
    multiSelect: z.boolean(),
    required: z.boolean(),
    allowCustom: z.boolean(),
    options: z.array(WorkPhoneQuestionOptionSchema).max(32),
  })
  .superRefine((value, ctx) => {
    for (let i = 0; i < value.options.length; i += 1) {
      if (value.options[i]!.index !== i) {
        ctx.addIssue({
          code: "custom",
          path: ["options", i, "index"],
          message: "option indices must be contiguous starting at 0",
        });
      }
    }
  });
export type WorkPhoneQuestion = z.infer<typeof WorkPhoneQuestionSchema>;

export const WorkPhoneRemoteActionsSchema = z.strictObject({
  allow: z.boolean(),
  deny: z.boolean(),
  answer: z.boolean(),
  reason: z.enum(["review_on_mac", "not_granted"]).nullable(),
});
export type WorkPhoneRemoteActions = z.infer<typeof WorkPhoneRemoteActionsSchema>;

export const WorkPhoneMessageItemSchema = z.strictObject({
  id: opaqueIdSchema,
  at: rfc3339Schema,
  type: z.literal("message"),
  role: z.enum(["owner", "assistant"]),
  text: z.string(),
});

export const WorkPhoneWorkItemSchema = z.strictObject({
  id: opaqueIdSchema,
  at: rfc3339Schema,
  type: z.literal("work"),
  kind: z.enum(WORK_PHONE_WORK_ITEM_KINDS),
  status: z.enum(WORK_PHONE_WORK_ITEM_STATUSES),
});

const settledRequestStatusSchema = z.enum(["resolved", "expired", "cancelled"]);
const requestBase = {
  id: opaqueIdSchema,
  at: rfc3339Schema,
  type: z.literal("request"),
};

export const WorkPhoneRequestItemSchema = z.union([
  // Pending approval with proven evidence & Allow+Deny granted
  z.strictObject({
    ...requestBase,
    kind: z.literal("approval"),
    status: z.literal("pending"),
    decision: z.null(),
    resolver: z.null(),
    delivery: z.null(),
    evidence: WorkPhoneApprovalEvidenceWireSchema,
    questions: z.null(),
    remote: z.strictObject({
      allow: z.literal(true),
      deny: z.literal(true),
      answer: z.literal(false),
      reason: z.null(),
    }),
  }),
  // Pending approval without proven evidence (Deny-only; review_on_mac)
  z.strictObject({
    ...requestBase,
    kind: z.literal("approval"),
    status: z.literal("pending"),
    decision: z.null(),
    resolver: z.null(),
    delivery: z.null(),
    evidence: z.null(),
    questions: z.null(),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(true),
      answer: z.literal(false),
      reason: z.literal("review_on_mac"),
    }),
  }),
  // Pending approval without decide grant (not_granted)
  z.strictObject({
    ...requestBase,
    kind: z.literal("approval"),
    status: z.literal("pending"),
    decision: z.null(),
    resolver: z.null(),
    delivery: z.null(),
    evidence: WorkPhoneApprovalEvidenceWireSchema.nullable(),
    questions: z.null(),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(false),
      answer: z.literal(false),
      reason: z.literal("not_granted"),
    }),
  }),
  // Settled approval (resolved / expired / cancelled)
  z.strictObject({
    ...requestBase,
    kind: z.literal("approval"),
    status: settledRequestStatusSchema,
    decision: z.enum(WORK_PHONE_ITEM_DECISIONS).nullable(),
    resolver: z.enum(WORK_PHONE_RESOLVERS).nullable(),
    delivery: z.enum(WORK_PHONE_DELIVERY_STATES).nullable(),
    evidence: WorkPhoneApprovalEvidenceWireSchema.nullable(),
    questions: z.null(),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(false),
      answer: z.literal(false),
      reason: z.null(),
    }),
  }),
  // Pending answerable question (reason must be null)
  z.strictObject({
    ...requestBase,
    kind: z.literal("question"),
    status: z.literal("pending"),
    decision: z.null(),
    resolver: z.null(),
    delivery: z.null(),
    evidence: z.null(),
    questions: z.array(WorkPhoneQuestionSchema).min(1).max(16),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(false),
      answer: z.literal(true),
      reason: z.null(),
    }),
  }),
  // Pending non-answerable question (review_on_mac or not_granted)
  z.strictObject({
    ...requestBase,
    kind: z.literal("question"),
    status: z.literal("pending"),
    decision: z.null(),
    resolver: z.null(),
    delivery: z.null(),
    evidence: z.null(),
    questions: z.array(WorkPhoneQuestionSchema).min(1).max(16),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(false),
      answer: z.literal(false),
      reason: z.enum(["review_on_mac", "not_granted"]),
    }),
  }),
  // Settled question (resolved / expired / cancelled)
  z.strictObject({
    ...requestBase,
    kind: z.literal("question"),
    status: settledRequestStatusSchema,
    decision: z.enum(WORK_PHONE_ITEM_DECISIONS).nullable(),
    resolver: z.enum(WORK_PHONE_RESOLVERS).nullable(),
    delivery: z.enum(WORK_PHONE_DELIVERY_STATES).nullable(),
    evidence: z.null(),
    questions: z.array(WorkPhoneQuestionSchema).min(1).max(16),
    remote: z.strictObject({
      allow: z.literal(false),
      deny: z.literal(false),
      answer: z.literal(false),
      reason: z.null(),
    }),
  }),
]);

export const WorkPhoneItemSchema = z.union([
  WorkPhoneMessageItemSchema,
  WorkPhoneWorkItemSchema,
  WorkPhoneRequestItemSchema,
]);
export type WorkPhoneItem = z.infer<typeof WorkPhoneItemSchema>;

export const WorkPhoneThreadDetailResponseSchema = z.strictObject({
  view: WorkPhoneViewTokenSchema,
  thread: WorkPhoneRowSchema,
  items: z.array(WorkPhoneItemSchema),
  history: cursorTokenSchema.nullable(),
  events: cursorTokenSchema,
  partial: z.boolean(),
});
export type WorkPhoneThreadDetailResponse = z.infer<typeof WorkPhoneThreadDetailResponseSchema>;

export const WorkPhoneThreadHistoryResponseSchema = z.strictObject({
  view: WorkPhoneViewTokenSchema,
  items: z.array(WorkPhoneItemSchema),
  history: cursorTokenSchema.nullable(),
});
export type WorkPhoneThreadHistoryResponse = z.infer<typeof WorkPhoneThreadHistoryResponseSchema>;

export const WorkPhoneEventSchema = z.union([
  z.strictObject({ seq: positiveInt, item: WorkPhoneItemSchema }),
  z.strictObject({ seq: positiveInt, row: WorkPhoneRowSchema }),
]);
export type WorkPhoneEvent = z.infer<typeof WorkPhoneEventSchema>;

export const WorkPhoneEventsResponseSchema = z.union([
  z.strictObject({
    view: WorkPhoneViewTokenSchema,
    events: z.array(WorkPhoneEventSchema).max(WORK_PHONE_LIMITS.eventsReplayMaxEvents),
    cursor: cursorTokenSchema,
  }),
  z.strictObject({ withdrawn: z.literal(true) }),
  z.strictObject({ replaced: z.literal(true) }),
]);
export type WorkPhoneEventsResponse = z.infer<typeof WorkPhoneEventsResponseSchema>;

// ---------------------------------------------------------------------------
// Cursors (§9.4): always bind the full 5-part view revision
// ---------------------------------------------------------------------------

const cursorBase = {
  contract: z.literal(WORK_PHONE_CONTRACT),
  mac: uuidSchema,
  phone: uuidSchema,
  grantGen: positiveInt,
  view: WorkPhoneViewRevisionSchema,
};

export const WorkPhoneListCursorPayloadSchema = z.strictObject({
  kind: z.literal("list"),
  ...cursorBase,
  group: z.enum(WORK_PHONE_THREAD_GROUPS),
  offset: safeInt,
});

export const WorkPhoneHistoryCursorPayloadSchema = z.strictObject({
  kind: z.literal("history"),
  ...cursorBase,
  thread: opaqueIdSchema,
  beforeSeq: safeInt,
});

export const WorkPhoneEventsCursorPayloadSchema = z.strictObject({
  kind: z.literal("events"),
  ...cursorBase,
  thread: opaqueIdSchema,
  afterSeq: safeInt,
});

export const WorkPhoneCursorPayloadSchema = z.discriminatedUnion("kind", [
  WorkPhoneListCursorPayloadSchema,
  WorkPhoneHistoryCursorPayloadSchema,
  WorkPhoneEventsCursorPayloadSchema,
]);
export type WorkPhoneCursorPayload = z.infer<typeof WorkPhoneCursorPayloadSchema>;

// ---------------------------------------------------------------------------
// Door wire contract: signed mutations, answers, decisions, recovery (§6.8, §6.9, §9.5, §9.6)
// ---------------------------------------------------------------------------

const mutationEnvelopeBase = {
  owner: uuidSchema,
  mac: z.strictObject({
    id: uuidSchema,
    epoch: positiveInt,
    route: positiveInt,
  }),
  env: uuidSchema,
  phone: z.strictObject({
    id: uuidSchema,
    epoch: positiveInt,
  }),
  thread: opaqueIdSchema,
};

/**
 * Accepted-but-pruned action outcome (Astra R3 nonblocking note #1, §6.8 step 3).
 * Returned ONLY when the native command receipt proves `status === "accepted"`
 * (so the operation committed and MUST NOT be repeated), but its stored events
 * aged out before step 3 derived the detailed outcome. Distinct from delivery uncertainty.
 */
export const WorkPhoneAcceptedPrunedUnknownResponseSchema = z.strictObject({
  outcome: z.literal("unknown"),
  committed: z.literal(true),
  reason: z.literal("events_pruned"),
});
export type WorkPhoneAcceptedPrunedUnknownResponse = z.infer<
  typeof WorkPhoneAcceptedPrunedUnknownResponseSchema
>;

// --- Reply (§6.8, §9.5) ---

export const WorkPhoneReplyEnvelopeSchema = z.strictObject({
  ...mutationEnvelopeBase,
  messageId: uuidSchema,
  textSha256: sha256Schema,
  iat: safeInt,
});
export type WorkPhoneReplyEnvelope = z.infer<typeof WorkPhoneReplyEnvelopeSchema>;

export const WorkPhoneReplyRequestSchema = z
  .strictObject({
    envelope: WorkPhoneReplyEnvelopeSchema,
    sig: p256SigSchema,
    text: z
      .string()
      .min(1)
      .refine(
        (value) => utf8Encoder.encode(value).byteLength <= WORK_PHONE_LIMITS.replyTextMaxUtf8Bytes,
        "reply text must not exceed 16,384 UTF-8 bytes",
      ),
  })
  .superRefine((value, ctx) => {
    if (sha256Hex(value.text) !== value.envelope.textSha256) {
      ctx.addIssue({
        code: "custom",
        path: ["envelope", "textSha256"],
        message: "textSha256 must match exact UTF-8 bytes of text",
      });
    }
  });
export type WorkPhoneReplyRequest = z.infer<typeof WorkPhoneReplyRequestSchema>;

export const WorkPhoneReplyRecordedResponseSchema = z.strictObject({
  recorded: z.strictObject({
    state: z.enum(["started", "queued"]),
    messageId: uuidSchema,
    at: rfc3339Schema,
  }),
});

export const WorkPhoneReplyResponseSchema = z.union([
  WorkPhoneReplyRecordedResponseSchema,
  WorkPhoneAcceptedPrunedUnknownResponseSchema,
]);
export type WorkPhoneReplyResponse = z.infer<typeof WorkPhoneReplyResponseSchema>;

// --- Answer (§6.9, §9.5, A-9, D-8) ---

/** Strictly one of `selected`, `custom`, or `skipped: true` — mixed shapes rejected. */
export const WorkPhoneAnswerValueSchema = z.union([
  z.strictObject({
    selected: z
      .array(safeInt)
      .min(1)
      .max(32)
      .refine((indices) => new Set(indices).size === indices.length, "selected indices must be unique"),
  }),
  z.strictObject({
    custom: z.string().min(1).check(utf16Max(16_384)),
  }),
  z.strictObject({
    skipped: z.literal(true),
  }),
]);
export type WorkPhoneAnswerValue = z.infer<typeof WorkPhoneAnswerValueSchema>;

export const WorkPhoneAnswersMapSchema = z
  .record(opaqueIdSchema, WorkPhoneAnswerValueSchema)
  .refine((map) => Object.keys(map).length >= 1 && Object.keys(map).length <= 16, "1..16 question answers");

export const WorkPhoneAnswerEnvelopeSchema = z.strictObject({
  ...mutationEnvelopeBase,
  request: opaqueIdSchema,
  answersSha256: sha256Schema,
  iat: safeInt,
});
export type WorkPhoneAnswerEnvelope = z.infer<typeof WorkPhoneAnswerEnvelopeSchema>;

export const WorkPhoneAnswerRequestSchema = z.strictObject({
  envelope: WorkPhoneAnswerEnvelopeSchema,
  sig: p256SigSchema,
  answers: WorkPhoneAnswersMapSchema,
});
export type WorkPhoneAnswerRequest = z.infer<typeof WorkPhoneAnswerRequestSchema>;

export const WorkPhoneAnswerRecordedResponseSchema = z.strictObject({
  recorded: z.strictObject({
    at: rfc3339Schema,
  }),
  delivery: z.literal("pending"),
});

export const WorkPhoneAnswerResponseSchema = z.union([
  WorkPhoneAnswerRecordedResponseSchema,
  WorkPhoneAcceptedPrunedUnknownResponseSchema,
]);
export type WorkPhoneAnswerResponse = z.infer<typeof WorkPhoneAnswerResponseSchema>;

export type WorkPhoneNativeQuestionMeta = {
  id: string;
  multiSelect: boolean;
  required: boolean;
  allowCustomAnswer?: boolean;
  options: ReadonlyArray<{ label: string; value?: string }>;
};

export type WorkPhoneNativeAnswerDraft = {
  selectedOptionValues: string[];
  customAnswer: string;
};

/**
 * Pure reference conversion matching §6.9 & §9.5 (A-9):
 * - index maps to `option.value ?? option.label` in exact tap order
 * - `custom` requires `allowCustomAnswer !== false`
 * - `skipped` allowed ONLY when `required === false && options.length === 0`
 * - unknown question ID, duplicate index, out-of-range index, >1 on single-select,
 *   or missing required answer returns `{ ok: false, error: "invalid_answer" }`
 */
export function convertWorkPhoneAnswersToDrafts(
  questions: ReadonlyArray<WorkPhoneNativeQuestionMeta>,
  answers: Record<string, WorkPhoneAnswerValue>,
):
  | { ok: true; drafts: Record<string, WorkPhoneNativeAnswerDraft> }
  | { ok: false; error: "invalid_answer"; detail: string } {
  const byId = new Map(questions.map((q) => [q.id, q]));
  for (const questionId of Object.keys(answers)) {
    if (!byId.has(questionId)) {
      return { ok: false, error: "invalid_answer", detail: `unknown question ${questionId}` };
    }
  }
  const drafts: Record<string, WorkPhoneNativeAnswerDraft> = {};
  for (const question of questions) {
    const entry = answers[question.id];
    const allowCustom = question.allowCustomAnswer !== false;
    if (!entry) {
      if (question.required) {
        return { ok: false, error: "invalid_answer", detail: `missing required question ${question.id}` };
      }
      drafts[question.id] = { selectedOptionValues: [], customAnswer: "" };
      continue;
    }
    const parsed = WorkPhoneAnswerValueSchema.safeParse(entry);
    if (!parsed.success) {
      return { ok: false, error: "invalid_answer", detail: `malformed answer for ${question.id}` };
    }
    const val = parsed.data;
    if ("selected" in val) {
      if (question.options.length === 0) {
        return { ok: false, error: "invalid_answer", detail: `question ${question.id} has no options` };
      }
      if (!question.multiSelect && val.selected.length !== 1) {
        return { ok: false, error: "invalid_answer", detail: `single-select ${question.id} requires 1 index` };
      }
      const values: string[] = [];
      for (const idx of val.selected) {
        if (idx < 0 || idx >= question.options.length) {
          return { ok: false, error: "invalid_answer", detail: `index ${idx} out of range for ${question.id}` };
        }
        const opt = question.options[idx]!;
        values.push(opt.value ?? opt.label);
      }
      drafts[question.id] = { selectedOptionValues: values, customAnswer: "" };
    } else if ("custom" in val) {
      if (!allowCustom) {
        return { ok: false, error: "invalid_answer", detail: `custom text disallowed for ${question.id}` };
      }
      drafts[question.id] = { selectedOptionValues: [], customAnswer: val.custom };
    } else {
      // skipped: true
      if (question.required || question.options.length > 0) {
        return {
          ok: false,
          error: "invalid_answer",
          detail: `skip only allowed for optional option-less question (${question.id})`,
        };
      }
      drafts[question.id] = { selectedOptionValues: [], customAnswer: "" };
    }
  }
  return { ok: true, drafts };
}

// --- Challenge & Decision (§9.5, §9.6) ---

export const WorkPhoneChallengeRequestSchema = z.strictObject({});

export const WorkPhoneChallengeResponseSchema = z.strictObject({
  challenge: z.string().length(43).regex(BASE64URL_RE),
  evidenceSha256: sha256Schema.nullable(),
  expiresAt: safeInt,
});
export type WorkPhoneChallengeResponse = z.infer<typeof WorkPhoneChallengeResponseSchema>;

export const WorkPhoneDecisionEnvelopeSchema = z
  .strictObject({
    ...mutationEnvelopeBase,
    request: opaqueIdSchema,
    challenge: z.string().length(43).regex(BASE64URL_RE),
    evidenceSha256: sha256Schema.nullable(),
    decision: z.enum(WORK_PHONE_DECISIONS),
    cause: z.enum(WORK_PHONE_DECISION_CAUSES).nullable(),
    iat: safeInt,
    exp: safeInt,
  })
  .superRefine((value, ctx) => {
    if (value.decision === "allow_once" && value.evidenceSha256 === null) {
      ctx.addIssue({
        code: "custom",
        path: ["evidenceSha256"],
        message: "allow_once requires non-null evidenceSha256",
      });
    }
    if (value.cause === "prompt_cancelled" && value.decision !== "deny") {
      ctx.addIssue({
        code: "custom",
        path: ["cause"],
        message: "prompt_cancelled cause is valid only with decision=deny",
      });
    }
    if (value.exp <= value.iat || value.exp - value.iat > WORK_PHONE_LIMITS.challengeTtlSeconds) {
      ctx.addIssue({
        code: "custom",
        path: ["exp"],
        message: "decision envelope lifetime must be 1..120 seconds",
      });
    }
  });
export type WorkPhoneDecisionEnvelope = z.infer<typeof WorkPhoneDecisionEnvelopeSchema>;

export const WorkPhoneDecisionRequestSchema = z.strictObject({
  envelope: WorkPhoneDecisionEnvelopeSchema,
  sig: p256SigSchema,
});
export type WorkPhoneDecisionRequest = z.infer<typeof WorkPhoneDecisionRequestSchema>;

export const WorkPhoneDecisionRecordedResponseSchema = z.strictObject({
  recorded: z.strictObject({
    decision: z.enum(WORK_PHONE_DECISIONS),
    at: rfc3339Schema,
  }),
  delivery: z.literal("pending"),
});

export const WorkPhoneDecisionResponseSchema = z.union([
  WorkPhoneDecisionRecordedResponseSchema,
  WorkPhoneAcceptedPrunedUnknownResponseSchema,
]);
export type WorkPhoneDecisionResponse = z.infer<typeof WorkPhoneDecisionResponseSchema>;

// --- Door errors & Concurrent resolution (§9.6 + Astra R3 note #1) ---

export const WorkPhoneAlreadyResolvedErrorResponseSchema = z.strictObject({
  error: z.literal("already_resolved"),
  decision: z.enum(WORK_PHONE_ITEM_DECISIONS),
  resolver: z.enum(WORK_PHONE_RESOLVERS),
});
export type WorkPhoneAlreadyResolvedErrorResponse = z.infer<
  typeof WorkPhoneAlreadyResolvedErrorResponseSchema
>;

export const WorkPhoneDoorSimpleRefusalCodeSchema = z.enum([
  "not_available",
  "cursor_stale",
  "view_changed",
  "visibility_unavailable",
  "grant_revoked",
  "purpose_denied",
  "bad_signature",
  "invalid_answer",
  "answer_unsupported",
  "challenge_expired",
  "evidence_changed",
  "evidence_required",
  "idempotency_conflict",
  "body_too_large",
  "contract_unsupported",
  "unavailable",
]);

export const WorkPhoneDoorErrorResponseSchema = z.union([
  WorkPhoneAlreadyResolvedErrorResponseSchema,
  z.strictObject({ error: WorkPhoneDoorSimpleRefusalCodeSchema }),
]);
export type WorkPhoneDoorErrorResponse = z.infer<typeof WorkPhoneDoorErrorResponseSchema>;

/**
 * Native receipt recovery outcome contract (Astra R3 nonblocking note #1, §6.8 step 1a/3):
 * - `receiptStatus: "rejected"` ALWAYS yields a refusal and NEVER credits `this_phone`.
 * - `receiptStatus: "accepted"` with pruned events yields `outcome: "unknown", committed: true, reason: "events_pruned"`
 *   (distinct from delivery uncertainty).
 */
export const WorkPhoneReceiptRecoveryVectorSchema = z.union([
  z.strictObject({
    caseId: opaqueIdSchema,
    actionKind: z.enum(["reply", "answer", "decision"]),
    receiptStatus: z.literal("accepted"),
    eventsAvailable: z.literal(true),
    reDispatched: z.literal(false),
    creditedToPhone: z.literal(true),
    response: z.union([
      WorkPhoneReplyRecordedResponseSchema,
      WorkPhoneAnswerRecordedResponseSchema,
      WorkPhoneDecisionRecordedResponseSchema,
    ]),
  }),
  z.strictObject({
    caseId: opaqueIdSchema,
    actionKind: z.enum(["reply", "answer", "decision"]),
    receiptStatus: z.literal("accepted"),
    eventsAvailable: z.literal(false),
    reDispatched: z.literal(false),
    creditedToPhone: z.literal(true),
    response: WorkPhoneAcceptedPrunedUnknownResponseSchema,
  }),
  z.strictObject({
    caseId: opaqueIdSchema,
    actionKind: z.enum(["reply", "answer", "decision"]),
    receiptStatus: z.literal("rejected"),
    eventsAvailable: z.boolean(),
    reDispatched: z.literal(false),
    creditedToPhone: z.literal(false),
    refusalStatus: z.number().int().min(400).max(599),
    response: WorkPhoneDoorErrorResponseSchema.refine(
      (res) => res.error !== "already_resolved" || res.resolver !== "this_phone",
      "rejected native receipt must never credit this_phone as resolver",
    ),
  }),
]);
export type WorkPhoneReceiptRecoveryVector = z.infer<typeof WorkPhoneReceiptRecoveryVectorSchema>;
