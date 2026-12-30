import { createCipheriv, createDecipheriv, createHash, randomBytes, randomUUID, timingSafeEqual } from "node:crypto";

/**
 * atum.claims/1 wire helpers.
 *
 * Pure and dependency-free on purpose: the routes own transport and database
 * access, this module owns the parts the spec pins byte-for-byte (profile
 * name, strict request shapes, error class, token entropy, request digest, and
 * the encrypted possession binding).
 */
export const CLAIM_PROFILE = "atum.claims/1";
export const BOUND_CLAIM_PROFILE = "atum.claims/2";

export const CLAIM_TOKEN_PATTERN = /^[A-Za-z0-9_-]{43,128}$/u;
export const OPAQUE_DIGEST_PATTERN = /^[A-Za-z0-9_-]{43}$/u;
export const IDEMPOTENCY_KEY_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._:-]*$/u;
export const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;

const BINDING_KEY_PATTERN = /^[A-Za-z0-9_-]{43}$/u;

export type ClaimErrorCode =
  | "invalid_request"
  | "unauthorized"
  | "insufficient_scope"
  | "unsupported_claim_profile"
  | "app_claims_disabled"
  | "return_uri_not_allowed"
  | "claim_not_found"
  | "claim_not_pending"
  | "claim_expired"
  | "claim_revoked"
  | "claim_superseded"
  | "claim_already_redeemed"
  | "link_conflict"
  | "membership_inactive"
  | "rate_limited"
  | "idempotency_conflict"
  | "temporarily_unavailable";

type ClaimErrorShape = { status: number; retryable: boolean; message: string };

// The message is display-safe and deliberately non-enumerating: it never says
// whether another Atum user, another app, or a local account exists.
const CLAIM_ERRORS: Readonly<Record<ClaimErrorCode, ClaimErrorShape>> = Object.freeze({
  invalid_request: { status: 400, retryable: false, message: "The request could not be accepted." },
  unauthorized: { status: 401, retryable: false, message: "Authentication is required." },
  insufficient_scope: { status: 403, retryable: false, message: "This operation is not permitted." },
  unsupported_claim_profile: { status: 426, retryable: false, message: "This claim profile is not supported." },
  app_claims_disabled: { status: 403, retryable: false, message: "Account linking is unavailable for this app." },
  return_uri_not_allowed: { status: 400, retryable: false, message: "The return address is not registered." },
  claim_not_found: { status: 404, retryable: false, message: "This link request is no longer usable." },
  claim_not_pending: { status: 409, retryable: false, message: "This link request is no longer usable." },
  claim_expired: { status: 410, retryable: false, message: "This link request has expired." },
  claim_revoked: { status: 410, retryable: false, message: "This link request was cancelled." },
  claim_superseded: { status: 410, retryable: false, message: "This link request was replaced by a newer one." },
  claim_already_redeemed: { status: 409, retryable: false, message: "This link request has already been used." },
  link_conflict: { status: 409, retryable: false, message: "This account is already connected elsewhere." },
  membership_inactive: { status: 403, retryable: false, message: "This Atum account cannot link apps yet." },
  rate_limited: { status: 429, retryable: true, message: "Too many attempts. Try again shortly." },
  idempotency_conflict: { status: 409, retryable: false, message: "This idempotency key was reused with a different request." },
  temporarily_unavailable: { status: 503, retryable: true, message: "Account linking is temporarily unavailable." },
});

export const CLAIM_RESPONSE_HEADERS = Object.freeze({
  "cache-control": "private, no-store",
  "referrer-policy": "no-referrer",
});

export function claimErrorBody(error: ClaimErrorCode, requestId = randomUUID()) {
  const shape = CLAIM_ERRORS[error];
  return {
    status: shape.status,
    body: {
      profile: CLAIM_PROFILE,
      error,
      message: shape.message,
      retryable: shape.retryable,
      request_id: requestId,
    },
  };
}

/**
 * Database exceptions are mapped centrally so a route can never leak a raw
 * Postgres message, and so an unmapped failure degrades to the retryable
 * transient class rather than to something more specific than we know.
 */
export function claimErrorFromDatabase(message: string | undefined | null): ClaimErrorCode {
  const text = message ?? "";
  if (text.includes("link_initiation_")) return "invalid_request";
  if (text.includes("account_membership_inactive")) return "membership_inactive";
  if (text.includes("claim_idempotency_conflict")) return "idempotency_conflict";
  if (text.includes("claim_already_redeemed")) return "claim_already_redeemed";
  if (text.includes("claim_return_uri_not_allowed")) return "return_uri_not_allowed";
  if (text.includes("claim_app_disabled")) return "app_claims_disabled";
  if (text.includes("claim_not_found")) return "claim_not_found";
  if (text.includes("claim_expired")) return "claim_expired";
  if (text.includes("claim_revoked")) return "claim_revoked";
  if (text.includes("claim_superseded")) return "claim_superseded";
  if (text.includes("claim_not_pending")) return "claim_not_pending";
  if (text.includes("claim_invalid_request")) return "invalid_request";
  if (
    text.includes("external_account_already_linked")
    || text.includes("installation_link_conflict")
    || text.includes("app_account_link_is_terminal")
  ) return "link_conflict";
  return "temporarily_unavailable";
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

// Unknown fields stay rejected: the schema has no extension point yet, so an
// accepted stray field would silently become part of the compatibility surface.
function exactKeys(value: Record<string, unknown>, allowed: readonly string[]) {
  const keys = Object.keys(value);
  return keys.length === allowed.length && keys.every((key) => allowed.includes(key));
}

export type ClaimCreateRequest = {
  external_account_ref_hash: string;
  idempotency_key: string;
  ttl_seconds: number;
  return_uri: string;
  link_attempt?: string;
};

export function parseClaimCreateRequest(value: unknown): ClaimCreateRequest | ClaimErrorCode {
  if (!isPlainObject(value)) return "invalid_request";
  if (value.profile !== CLAIM_PROFILE && value.profile !== BOUND_CLAIM_PROFILE) return "unsupported_claim_profile";
  const bound = value.profile === BOUND_CLAIM_PROFILE;
  if (!exactKeys(value, ["profile", "external_account_ref_hash", "idempotency_key", "ttl_seconds", "return_uri", ...(bound ? ["link_attempt"] : [])])) {
    return "invalid_request";
  }
  const ref = value.external_account_ref_hash;
  const key = value.idempotency_key;
  const ttl = value.ttl_seconds;
  const returnUri = value.return_uri;
  if (typeof ref !== "string" || !OPAQUE_DIGEST_PATTERN.test(ref)) return "invalid_request";
  if (typeof key !== "string" || key.length < 8 || key.length > 200 || !IDEMPOTENCY_KEY_PATTERN.test(key)) {
    return "invalid_request";
  }
  if (typeof ttl !== "number" || !Number.isInteger(ttl) || ttl < 60 || ttl > 900) return "invalid_request";
  if (typeof returnUri !== "string" || returnUri.length > 2048) return "invalid_request";
  let parsed: URL;
  try {
    parsed = new URL(returnUri);
  } catch {
    return "return_uri_not_allowed";
  }
  if (parsed.protocol !== "https:" || parsed.username || parsed.password || parsed.hash) {
    return "return_uri_not_allowed";
  }
  // Compared as the exact registered string, not as a parsed URL, so no
  // normalization can widen the allowlist.
  if (parsed.toString() !== returnUri) return "return_uri_not_allowed";
  if (bound && (typeof value.link_attempt !== "string" || !OPAQUE_DIGEST_PATTERN.test(value.link_attempt))) return "invalid_request";
  return { external_account_ref_hash: ref, idempotency_key: key, ttl_seconds: ttl, return_uri: returnUri,
    ...(bound ? { link_attempt: value.link_attempt as string } : {}) };
}

export function parseClaimInspectRequest(value: unknown): { claim_token: string } | ClaimErrorCode {
  if (!isPlainObject(value)) return "invalid_request";
  if (value.profile !== CLAIM_PROFILE) return "unsupported_claim_profile";
  if (!exactKeys(value, ["profile", "claim_token"])) return "invalid_request";
  const token = value.claim_token;
  if (typeof token !== "string" || !CLAIM_TOKEN_PATTERN.test(token)) return "invalid_request";
  return { claim_token: token };
}

export type ClaimRedeemRequest = { claim_id: string; idempotency_key: string };

export function parseClaimRedeemRequest(value: unknown): ClaimRedeemRequest | ClaimErrorCode {
  if (!isPlainObject(value)) return "invalid_request";
  if (value.profile !== CLAIM_PROFILE) return "unsupported_claim_profile";
  if (!exactKeys(value, ["profile", "claim_id", "confirmation", "idempotency_key"])) return "invalid_request";
  const claimId = value.claim_id;
  const key = value.idempotency_key;
  // Consent is an explicit literal true, never a truthy value.
  if (value.confirmation !== true) return "invalid_request";
  if (typeof claimId !== "string" || !UUID_PATTERN.test(claimId)) return "invalid_request";
  if (typeof key !== "string" || key.length < 8 || key.length > 200 || !IDEMPOTENCY_KEY_PATTERN.test(key)) {
    return "invalid_request";
  }
  return { claim_id: claimId, idempotency_key: key };
}

export type ClaimRevokeRequest = { claim_id: string; idempotency_key: string; reason: string };

const REVOKE_REASONS = ["user_cancelled", "account_closed", "suspected_compromise"] as const;

export function parseClaimRevokeRequest(value: unknown): ClaimRevokeRequest | ClaimErrorCode {
  if (!isPlainObject(value)) return "invalid_request";
  if (value.profile !== CLAIM_PROFILE) return "unsupported_claim_profile";
  if (!exactKeys(value, ["profile", "claim_id", "idempotency_key", "reason"])) return "invalid_request";
  const claimId = value.claim_id;
  const key = value.idempotency_key;
  const reason = value.reason;
  if (typeof claimId !== "string" || !UUID_PATTERN.test(claimId)) return "invalid_request";
  if (typeof key !== "string" || key.length < 8 || key.length > 200 || !IDEMPOTENCY_KEY_PATTERN.test(key)) {
    return "invalid_request";
  }
  if (typeof reason !== "string" || !REVOKE_REASONS.includes(reason as (typeof REVOKE_REASONS)[number])) {
    return "invalid_request";
  }
  return { claim_id: claimId, idempotency_key: key, reason };
}

/** 256 bits of entropy, unpadded base64url. Returned exactly once, by create. */
export function mintClaimToken() {
  const token = randomBytes(32).toString("base64url");
  return { token, tokenHash: claimTokenHash(token) };
}

export function claimTokenHash(token: string) {
  return createHash("sha256").update(token, "utf8").digest("hex");
}

/**
 * Canonical digest of the semantically meaningful request fields. Reusing an
 * idempotency key with any different field is a conflict, so the digest must
 * be independent of key order and of anything the transport added.
 */
export function claimRequestDigest(operation: string, fields: Readonly<Record<string, string | number>>) {
  const canonical = Object.keys(fields)
    .sort()
    .map((key) => `${key} ${String(fields[key])}`)
    .join("");
  return createHash("sha256").update(`${CLAIM_PROFILE} ${operation} ${canonical}`, "utf8").digest("hex");
}

export function decodeBindingKey(rawKey: string | undefined) {
  if (!rawKey || !BINDING_KEY_PATTERN.test(rawKey)) return null;
  const decoded = Buffer.from(rawKey, "base64url");
  return decoded.length === 32 ? decoded : null;
}

export type ClaimBinding = {
  claim_id: string;
  user_id: string | null;
  csrf: string;
  issued_at: number;
};

const CLAIM_BINDING_AAD = Buffer.from("atum.claim-binding/1", "utf8");

/**
 * Encrypted possession binding. The browser holds ciphertext only, so a claim
 * ID cannot be substituted, a stale binding cannot be resurrected, and a
 * different signed-in account cannot inherit someone else's inspection.
 */
export function sealClaimBinding(binding: ClaimBinding, key: Buffer) {
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, iv);
  cipher.setAAD(CLAIM_BINDING_AAD);
  const payload = Buffer.concat([
    cipher.update(JSON.stringify(binding), "utf8"),
    cipher.final(),
  ]);
  return Buffer.concat([iv, cipher.getAuthTag(), payload]).toString("base64url");
}

export function openClaimBinding(sealed: string | undefined, key: Buffer, maxAgeMs = 15 * 60_000): ClaimBinding | null {
  if (!sealed) return null;
  try {
    const raw = Buffer.from(sealed, "base64url");
    if (raw.length <= 28) return null;
    const decipher = createDecipheriv("aes-256-gcm", key, raw.subarray(0, 12));
    decipher.setAuthTag(raw.subarray(12, 28));
    decipher.setAAD(CLAIM_BINDING_AAD);
    const plaintext = Buffer.concat([decipher.update(raw.subarray(28)), decipher.final()]).toString("utf8");
    const parsed: unknown = JSON.parse(plaintext);
    if (!isPlainObject(parsed) || !exactKeys(parsed, ["claim_id", "user_id", "csrf", "issued_at"])) return null;
    const { claim_id: claimId, user_id: userId, csrf, issued_at: issuedAt } = parsed;
    if (typeof claimId !== "string" || !UUID_PATTERN.test(claimId)) return null;
    if (userId !== null && (typeof userId !== "string" || !UUID_PATTERN.test(userId))) return null;
    if (typeof csrf !== "string" || csrf.length !== 43) return null;
    if (typeof issuedAt !== "number" || !Number.isFinite(issuedAt)) return null;
    if (Date.now() - issuedAt > maxAgeMs || issuedAt - Date.now() > 60_000) return null;
    return { claim_id: claimId, user_id: userId, csrf, issued_at: issuedAt };
  } catch {
    return null;
  }
}

export function mintCsrfToken() {
  return randomBytes(32).toString("base64url");
}

export function csrfMatches(presented: string | null | undefined, expected: string) {
  if (typeof presented !== "string" || presented.length !== expected.length) return false;
  return timingSafeEqual(Buffer.from(presented, "utf8"), Buffer.from(expected, "utf8"));
}

export const CLAIM_BINDING_COOKIE = "atum_claim_binding";

export const CLAIM_RETURN_COOKIE = "atum_claim_return";

export type ClaimReturnHandoff = {
  claim_id: string;
  user_id: string;
  csrf: string;
  consumed: boolean;
  issued_at: number;
};

const CLAIM_RETURN_AAD = Buffer.from("atum.claim-return/1", "utf8");

/**
 * The return URI is server-owned and was matched exactly against the app
 * version's registry entry when the claim was created. Validate it again at
 * the final redirect boundary so corrupt or mocked database output fails
 * closed rather than becoming an open redirect.
 */
export function isClaimReturnUri(value: unknown): value is string {
  if (typeof value !== "string" || value.length > 2048) return false;
  try {
    const url = new URL(value);
    return url.protocol === "https:"
      && !url.username
      && !url.password
      && !url.hash
      && url.toString() === value;
  } catch {
    return false;
  }
}

/**
 * Bounded encrypted handoff from claim.redeem to the browser completion
 * route. A distinct authenticated-encryption purpose prevents a claim binding
 * ciphertext from being reused as redirect authority (or vice versa).
 */
export function sealClaimReturnHandoff(handoff: ClaimReturnHandoff, key: Buffer) {
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, iv);
  cipher.setAAD(CLAIM_RETURN_AAD);
  const payload = Buffer.concat([
    cipher.update(JSON.stringify(handoff), "utf8"),
    cipher.final(),
  ]);
  return Buffer.concat([iv, cipher.getAuthTag(), payload]).toString("base64url");
}

export function openClaimReturnHandoff(
  sealed: string | undefined,
  key: Buffer,
  maxAgeMs = 10 * 60_000,
): ClaimReturnHandoff | null {
  if (!sealed) return null;
  try {
    const raw = Buffer.from(sealed, "base64url");
    if (raw.length <= 28) return null;
    const decipher = createDecipheriv("aes-256-gcm", key, raw.subarray(0, 12));
    decipher.setAuthTag(raw.subarray(12, 28));
    decipher.setAAD(CLAIM_RETURN_AAD);
    const plaintext = Buffer.concat([decipher.update(raw.subarray(28)), decipher.final()]).toString("utf8");
    const parsed: unknown = JSON.parse(plaintext);
    if (!isPlainObject(parsed) || !exactKeys(parsed, ["claim_id", "user_id", "csrf", "consumed", "issued_at"])) {
      return null;
    }
    const { claim_id: claimId, user_id: userId, csrf, consumed, issued_at: issuedAt } = parsed;
    if (typeof claimId !== "string" || !UUID_PATTERN.test(claimId)) return null;
    if (typeof userId !== "string" || !UUID_PATTERN.test(userId)) return null;
    if (typeof csrf !== "string" || csrf.length !== 43) return null;
    if (typeof consumed !== "boolean") return null;
    if (typeof issuedAt !== "number" || !Number.isFinite(issuedAt)) return null;
    if (Date.now() - issuedAt > maxAgeMs || issuedAt - Date.now() > 60_000) return null;
    return { claim_id: claimId, user_id: userId, csrf, consumed, issued_at: issuedAt };
  } catch {
    return null;
  }
}

/**
 * The claim redemption entry point the app appends `#<claim_token>` to. It is
 * returned to the app verbatim and must carry no query and no fragment.
 */
export function claimRedemptionUri(environment: Readonly<Record<string, string | undefined>> = process.env) {
  const value = environment.ATUM_CLAIM_REDEMPTION_URL;
  if (!value) return null;
  try {
    const url = new URL(value);
    if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash) return null;
    return url.toString();
  } catch {
    return null;
  }
}
