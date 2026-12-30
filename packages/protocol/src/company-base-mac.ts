import { z } from "zod";
import { companyWorkCanonicalJson, companyWorkSha256Hex } from "./company-work.js";

/**
 * `atum.company-base-mac/1` (REQ-TEAMSPACE-SIMPLE-BASE-01 · Slice S3):
 * One Company Base Mac per company for isolated company-scoped inference.
 * Strictly separate from Personal Work (0592) and Company Work (0646).
 */
export const COMPANY_BASE_MAC_CONTRACT = "atum.company-base-mac/1" as const;
export const COMPANY_BASE_MAC_CONTRACT_HEADER = "x-atum-company-base-mac-contract" as const;
export const COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE = "1" as const;
export const COMPANY_BASE_MAC_PROOF_DOMAIN = "atum.company-base-mac.v1\u0000PossessionProof\u0000" as const;
export const COMPANY_BASE_MAC_SEAL_PURPOSE = "company_base_mac_v1" as const;

export const COMPANY_BASE_MAC_LIMITS = {
  proofMaxTtlSeconds: 120,
  minExpirySeconds: 60,
  maxExpirySeconds: 30 * 86_400,
  grantMaxTtlSeconds: 120,
  defaultHeartbeatMaxAgeSeconds: 300,
  allowedEndpointSuffixes: [".atumplatform.com"] as readonly string[],
} as const;

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const HEX64_RE = /^[0-9a-f]{64}$/u;
const ENROLLMENT_ID_RE = /^[A-Za-z0-9:._-]{1,128}$/u;
const NONCE_RE = /^[A-Za-z0-9_-]{22,128}$/u;
// Unpadded base64url of a 64-byte signature (Ed25519 or ES256 IEEE P1363 r||s).
const SIG64_B64U_RE = /^[A-Za-z0-9_-]{85}[AQgw]$/u;
const MODEL_RE = /^[A-Za-z0-9._:/-]{1,200}$/u;
const UTC_ISO_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$/u;
const ENDPOINT_LABEL_RE = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/u;
const ED25519_PEM_RE = /^-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=\n]{40,200}\n-----END PUBLIC KEY-----\n?$/u;

const uuidSchema = z.string().regex(UUID_RE);
const hex64Schema = z.string().regex(HEX64_RE);
const epochSchema = z.int().min(0).max(9_007_199_254_740_991);
const positiveEpochSchema = z.int().min(1).max(9_007_199_254_740_991);

/**
 * Independent canonical endpoint validation. Refuses arbitrary URLs, IPs, ports,
 * userinfo, paths, queries, fragments, uppercase, or non-allowed domain suffixes.
 */
export function isAllowedCompanyBaseMacEndpoint(
  endpoint: string,
  allowedSuffixes: readonly string[] = COMPANY_BASE_MAC_LIMITS.allowedEndpointSuffixes,
): boolean {
  if (typeof endpoint !== "string" || endpoint.length < 12 || endpoint.length > 255) return false;
  if (!endpoint.startsWith("https://")) return false;
  const host = endpoint.slice("https://".length);
  if (host.endsWith(".trycloudflare.com")) return false;
  if (!host || host.length > 253 || host.includes("/") || host.includes(":") || host.includes("@")
    || host.includes("?") || host.includes("#") || host.includes("\\") || host.includes("%")) {
    return false;
  }
  const labels = host.split(".");
  if (labels.length < 3 || labels.some((label) => !ENDPOINT_LABEL_RE.test(label))) {
    return false;
  }
  return allowedSuffixes.some((suffix) => {
    const normalized = suffix.trim().toLowerCase();
    return normalized.startsWith(".")
      && normalized.length > 2
      && !normalized.includes("..")
      && host.endsWith(normalized)
      && host.length > normalized.length;
  });
}

export const CompanyBaseMacEndpointSchema = z.string().refine(
  (value) => isAllowedCompanyBaseMacEndpoint(value),
  "invalid_endpoint",
);

export const COMPANY_BASE_MAC_STATES = ["unset", "active", "cleared"] as const;
export const CompanyBaseMacStateSchema = z.enum(COMPANY_BASE_MAC_STATES);
export type CompanyBaseMacState = z.infer<typeof CompanyBaseMacStateSchema>;

export const COMPANY_BASE_MAC_CLEAR_REASONS = [
  "manual_clear",
  "replaced",
  "custodian_role_lost",
  "custodian_departed",
  "custodian_deleted",
  "company_retired",
  "device_revoked",
  "device_rotated",
  "device_reassigned",
  "expired",
] as const;
export const CompanyBaseMacClearReasonSchema = z.enum(COMPANY_BASE_MAC_CLEAR_REASONS);
export type CompanyBaseMacClearReason = z.infer<typeof CompanyBaseMacClearReasonSchema>;

export const COMPANY_BASE_MAC_REFUSAL_STATUS = {
  invalid: 400,
  invalid_expiry: 400,
  invalid_endpoint: 400,
  unauthenticated: 401,
  capability_off: 403,
  rollout_held: 403,
  authority_denied: 403,
  device_not_owned: 403,
  bad_proof: 403,
  custodian_invalid: 403,
  company_inactive: 403,
  grant_revoked: 403,
  grant_scope_mismatch: 403,
  grant_not_found: 404,
  proof_replayed: 409,
  epoch_conflict: 409,
  epoch_revoked: 409,
  base_mac_inactive: 409,
  base_mac_expired: 409,
  base_mac_stale_heartbeat: 409,
  device_inactive: 409,
  grant_replayed: 409,
  grant_expired: 409,
  contract_unsupported: 426,
  rate_limited: 429,
  unavailable: 503,
} as const;
export type CompanyBaseMacRefusalCode = keyof typeof COMPANY_BASE_MAC_REFUSAL_STATUS;

export function isCompanyBaseMacRefusalCode(value: unknown): value is CompanyBaseMacRefusalCode {
  return typeof value === "string" && Object.hasOwn(COMPANY_BASE_MAC_REFUSAL_STATUS, value);
}

/**
 * Metadata-only status projection. Strict object: any credential/secret key fails validation.
 */
export const CompanyBaseMacStatusSchema = z.strictObject({
  companyId: uuidSchema,
  state: CompanyBaseMacStateSchema,
  epoch: epochSchema,
  ready: z.boolean(),
  expired: z.boolean(),
  heartbeatFresh: z.boolean(),
  deviceServiceId: uuidSchema.nullable(),
  enrollmentEpoch: z.int().min(1).nullable(),
  enrollmentId: z.string().regex(ENROLLMENT_ID_RE).nullable(),
  environmentId: uuidSchema.nullable(),
  environmentKeySha256: hex64Schema.nullable(),
  endpoint: z.string().regex(/^https:\/\/[a-z0-9.-]+$/u).nullable(),
  custodianPrincipal: uuidSchema.nullable(),
  expiresAt: z.string().regex(UTC_ISO_RE).nullable(),
  lastHeartbeatAt: z.string().regex(UTC_ISO_RE).nullable(),
  clearReason: CompanyBaseMacClearReasonSchema.nullable(),
  updatedBy: uuidSchema.nullable(),
  updatedAt: z.string().regex(UTC_ISO_RE).nullable(),
});
export type CompanyBaseMacStatus = z.infer<typeof CompanyBaseMacStatusSchema>;

export const CompanyBaseMacStatusResponseSchema = z.strictObject({
  ok: z.literal(true),
  actorRole: z.enum(["owner", "admin", "member"]),
  status: CompanyBaseMacStatusSchema,
});
export type CompanyBaseMacStatusResponse = z.infer<typeof CompanyBaseMacStatusResponseSchema>;

export const CompanyBaseMacProofPayloadSchema = z.strictObject({
  operation: z.literal("company_base_mac_set"),
  companyId: uuidSchema,
  deviceServiceId: uuidSchema,
  enrollmentId: z.string().regex(ENROLLMENT_ID_RE),
  enrollmentEpoch: z.int().min(1),
  environmentId: uuidSchema,
  environmentKeySha256: hex64Schema,
  expectedEpoch: epochSchema,
  endpoint: z.string().regex(/^https:\/\/[a-z0-9.-]+$/u),
  bodyDigest: hex64Schema,
  nonce: z.string().regex(NONCE_RE),
  expiresAt: z.int().min(1),
});
export type CompanyBaseMacProofPayload = z.infer<typeof CompanyBaseMacProofPayloadSchema>;

export const CompanyBaseMacDeviceProofSchema = z.strictObject({
  payload: CompanyBaseMacProofPayloadSchema,
  signature: z.string().regex(SIG64_B64U_RE),
});
export type CompanyBaseMacDeviceProof = z.infer<typeof CompanyBaseMacDeviceProofSchema>;

export const CompanyBaseMacEnvironmentProofSchema = z.strictObject({
  environmentKeyPem: z.string().regex(ED25519_PEM_RE),
  signature: z.string().regex(SIG64_B64U_RE),
});
export type CompanyBaseMacEnvironmentProof = z.infer<typeof CompanyBaseMacEnvironmentProofSchema>;

export const CompanyBaseMacSetBodySchema = z.strictObject({
  deviceServiceId: uuidSchema,
  enrollmentId: z.string().regex(ENROLLMENT_ID_RE),
  enrollmentEpoch: z.int().min(1),
  environmentId: uuidSchema,
  endpoint: z.string().regex(/^https:\/\/[a-z0-9.-]+$/u),
  expectedEpoch: epochSchema,
  expiresAt: z.int().min(1),
});
export type CompanyBaseMacSetBody = z.infer<typeof CompanyBaseMacSetBodySchema>;

export const CompanyBaseMacSetRequestSchema = CompanyBaseMacSetBodySchema.extend({
  proof: CompanyBaseMacDeviceProofSchema,
  environmentProof: CompanyBaseMacEnvironmentProofSchema,
});
export type CompanyBaseMacSetRequest = z.infer<typeof CompanyBaseMacSetRequestSchema>;

export const CompanyBaseMacRevocationSummarySchema = z.strictObject({
  changed: z.boolean(),
  clearedEpoch: positiveEpochSchema.nullable(),
  newEpoch: epochSchema,
  revokedGrants: z.int().min(0),
  cancelledInflightGrants: z.int().min(0),
  cancelledTurns: z.int().min(0),
});
export type CompanyBaseMacRevocationSummary = z.infer<typeof CompanyBaseMacRevocationSummarySchema>;

export const CompanyBaseMacSetResponseSchema = z.strictObject({
  ok: z.literal(true),
  status: CompanyBaseMacStatusSchema,
  replaced: CompanyBaseMacRevocationSummarySchema.nullable(),
});
export type CompanyBaseMacSetResponse = z.infer<typeof CompanyBaseMacSetResponseSchema>;

export const CompanyBaseMacClearRequestSchema = z.strictObject({
  expectedEpoch: epochSchema.optional(),
});
export type CompanyBaseMacClearRequest = z.infer<typeof CompanyBaseMacClearRequestSchema>;

export const CompanyBaseMacClearResponseSchema = z.strictObject({
  ok: z.literal(true),
  alreadyCleared: z.boolean(),
  status: CompanyBaseMacStatusSchema,
  revocation: CompanyBaseMacRevocationSummarySchema.optional(),
});
export type CompanyBaseMacClearResponse = z.infer<typeof CompanyBaseMacClearResponseSchema>;

export const CompanyBaseMacGrantMintRequestSchema = z.strictObject({
  companyId: uuidSchema,
  agentId: uuidSchema,
  roomIncarnation: uuidSchema,
  processGeneration: epochSchema,
  model: z.string().regex(MODEL_RE),
  inputDigest: hex64Schema,
  ttlSeconds: z.int().min(1).max(COMPANY_BASE_MAC_LIMITS.grantMaxTtlSeconds).optional(),
  turnId: uuidSchema,
});
export type CompanyBaseMacGrantMintRequest = z.infer<typeof CompanyBaseMacGrantMintRequestSchema>;

export const CompanyBaseMacGrantMintResponseSchema = z.strictObject({
  ok: z.literal(true),
  grantId: uuidSchema,
  grantToken: z.string().regex(/^cbmg_[A-Za-z0-9_-]{43}$/u),
  companyId: uuidSchema,
  agentId: uuidSchema,
  roomIncarnation: uuidSchema,
  processGeneration: epochSchema,
  deviceServiceId: uuidSchema,
  enrollmentId: z.string().regex(ENROLLMENT_ID_RE),
  enrollmentEpoch: z.int().min(1),
  environmentId: uuidSchema,
  environmentKeySha256: hex64Schema,
  epoch: positiveEpochSchema,
  endpoint: z.string().regex(/^https:\/\/[a-z0-9.-]+$/u),
  model: z.string().regex(MODEL_RE),
  inputDigest: hex64Schema,
  expiresAt: z.string().regex(UTC_ISO_RE),
});
export type CompanyBaseMacGrantMintResponse = z.infer<typeof CompanyBaseMacGrantMintResponseSchema>;

export const CompanyBaseMacErrorResponseSchema = z.strictObject({
  error: z.string().refine(isCompanyBaseMacRefusalCode, "unknown_refusal_code"),
  currentEpoch: epochSchema.optional(),
});
export type CompanyBaseMacErrorResponse = z.infer<typeof CompanyBaseMacErrorResponseSchema>;

/** Canonical SHA-256 hex digest of a set request body excluding `proof` and `environmentProof`. */
export function companyBaseMacBodyDigest(body: Record<string, unknown>): string {
  const { proof: _proof, environmentProof: _envProof, ...rest } = body;
  return companyWorkSha256Hex(companyWorkCanonicalJson(rest));
}

/** Exact bytes signed by the enrolled Mac identity key and countersigned (over SHA-256) by the Work environment key. */
export function companyBaseMacProofBytes(payload: CompanyBaseMacProofPayload): Uint8Array {
  return new TextEncoder().encode(
    COMPANY_BASE_MAC_PROOF_DOMAIN + companyWorkCanonicalJson(CompanyBaseMacProofPayloadSchema.parse(payload)),
  );
}
