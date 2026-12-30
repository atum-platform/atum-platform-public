import { z } from "zod";
import { companyWorkCanonicalJson, companyWorkSha256Hex } from "./company-work.js";
import {
  WORK_DESKTOP_PEER_LIMITS, WorkDesktopPeersReadRequestSchema, WorkDesktopPeerAssertionClaimsSchema, WorkDesktopPeerAssertionMintRequestSchema,
  WorkDesktopPeerHostClearRequestSchema, WorkDesktopPeerHostSetRequestSchema,
} from "./work-desktop-peer.js";

/**
 * `atum.work-desktop-peer/1.1`: the same peer operations, each proven by the enrolled Mac's identity key, plus the
 * online check a target Mac makes before it serves a peer. `/1` request and claim shapes are unchanged.
 */
export const WORK_DESKTOP_PEER_11_CONTRACT = "atum.work-desktop-peer/1.1";
export const WORK_DESKTOP_PEER_11_VERSION = "1.1";
// Directory reads are owner-authenticated, unlike signed mutations and target checks.
export const WorkDesktopPeersRead11Schema = WorkDesktopPeersReadRequestSchema.extend({
  contract: z.literal(WORK_DESKTOP_PEER_11_VERSION),
});
/** Distinct from every other signed domain, so a phone, company or enrollment signature never verifies here. */
export const WORK_DESKTOP_PEER_PROOF_DOMAIN = "atum.work-desktop-peer.v1.1\u0000PossessionProof\u0000";
/** Clients should sign about 60 s ahead. The cap leaves the rest for clock skew. */
export const WORK_DESKTOP_PEER_PROOF_MAX_TTL_SECONDS = 120;

export const WORK_DESKTOP_PEER_PROOF_OPERATIONS = [
  "work_desktop_peer_host_set", "work_desktop_peer_host_clear", "work_desktop_peer_assertion_mint",
  "work_desktop_peer_check",
] as const;

const uuid = WorkDesktopPeerHostClearRequestSchema.shape.deviceServiceId;
const route = WorkDesktopPeerHostSetRequestSchema.shape.routeEpoch;
const enrollmentEpoch = z.int().positive();

export const WorkDesktopPeerProofPayloadSchema = z.strictObject({
  operation: z.enum(WORK_DESKTOP_PEER_PROOF_OPERATIONS),
  owner: uuid,
  deviceServiceId: uuid,
  enrollmentEpoch,
  /** Lowercase hex SHA-256 of the canonical JSON request body without `proof`. It covers the target. */
  bodyDigest: z.string().regex(/^[0-9a-f]{64}$/u),
  nonce: z.string().regex(/^[A-Za-z0-9_-]{22,128}$/u),
  /** Epoch seconds, as in the assertion. */
  expiresAt: z.int().positive(),
});
export const WorkDesktopPeerProofSchema = z.strictObject({
  payload: WorkDesktopPeerProofPayloadSchema,
  /** ES256, IEEE P1363 r||s, unpadded base64url, by the enrolled identity key. */
  signature: z.string().regex(/^[A-Za-z0-9_-]{85}[AQgw]$/u),
});

const signed = { contract: z.literal(WORK_DESKTOP_PEER_11_VERSION), proof: WorkDesktopPeerProofSchema };

/** What a target Mac keeps with each peer grant and session, exactly as the verified assertion stated it. */
export const WorkDesktopPeerBindingSchema = z.strictObject({
  assertionId: uuid,
  callerKind: z.enum(["desktop", "mobile"]),
  callerId: uuid,
  callerEpoch: z.int().nonnegative(),
  targetEnrollmentEpoch: enrollmentEpoch,
  routeEpoch: route,
  environmentId: uuid,
}).refine(binding => (binding.callerKind === "mobile") === (binding.callerEpoch === 0));

export const WorkDesktopPeerHostSetRequest11Schema = WorkDesktopPeerHostSetRequestSchema.extend(signed);
export const WorkDesktopPeerHostClearRequest11Schema = WorkDesktopPeerHostClearRequestSchema.extend(signed);
export const WorkDesktopPeerAssertionMintRequest11Schema = WorkDesktopPeerAssertionMintRequestSchema.extend(signed);
export const WorkDesktopPeerCheckRequestSchema = z.strictObject({
  operation: z.literal("work_desktop_peer_check"), deviceServiceId: uuid, binding: WorkDesktopPeerBindingSchema,
  ...signed,
});
export const WorkDesktopPeerRequest11Schema = z.discriminatedUnion("operation", [
  WorkDesktopPeerHostSetRequest11Schema, WorkDesktopPeerHostClearRequest11Schema,
  WorkDesktopPeerAssertionMintRequest11Schema, WorkDesktopPeerCheckRequestSchema,
]);
/** Good for the one action being checked. A target never caches it. */
export const WorkDesktopPeerCheckResponseSchema = z.strictObject({
  ok: z.literal(true), assertionId: uuid, checkedAtMs: z.int().positive(),
});
export const WORK_DESKTOP_PEER_11_REFUSAL_STATUS = {
  invalid: 400, target_same_device: 400,
  proof_required: 403, bad_proof: 403, caller_denied: 403, company_host_restricted: 403, capability_off: 403,
  binding_revoked: 403, target_unknown: 404,
  proof_replayed: 409, target_offline: 409, target_unavailable: 409,
  desktop_peer_policy_unavailable: 503, desktop_peer_signer_unavailable: 503,
} as const;
export type WorkDesktopPeer11RefusalCode = keyof typeof WORK_DESKTOP_PEER_11_REFUSAL_STATUS;

const claims = WorkDesktopPeerAssertionClaimsSchema.shape;
/** `/1` claims plus the platform-signed caller kind. A phone is `mobile` at epoch 0 and never an enrolled Mac. */
export const WorkDesktopPeerAssertionClaims11Schema = z.strictObject({
  ...claims,
  caller: claims.caller.extend({ kind: z.enum(["desktop", "mobile"]) }),
}).refine(c => c.aud === "atum-work-desktop-peer:" + c.target.id && c.caller.id !== c.target.id
  && c.exp - c.iat === WORK_DESKTOP_PEER_LIMITS.assertionTtlSeconds
  && (c.caller.kind === "mobile") === (c.caller.epoch === 0));

/** The digest a proof carries for its request body. `proof` itself is never part of the digest. */
export function workDesktopPeerBodyDigest(body: Record<string, unknown>): string {
  const { proof: _proof, ...rest } = body;
  return companyWorkSha256Hex(companyWorkCanonicalJson(rest));
}

/** The exact bytes the identity key signs: the domain, then sorted-key compact JSON of the payload. */
export function workDesktopPeerProofBytes(payload: WorkDesktopPeerProofPayload): Uint8Array {
  return new TextEncoder().encode(
    WORK_DESKTOP_PEER_PROOF_DOMAIN + companyWorkCanonicalJson(WorkDesktopPeerProofPayloadSchema.parse(payload)));
}

export type WorkDesktopPeerProofPayload = z.infer<typeof WorkDesktopPeerProofPayloadSchema>;
export type WorkDesktopPeerProof = z.infer<typeof WorkDesktopPeerProofSchema>;
export type WorkDesktopPeerBinding = z.infer<typeof WorkDesktopPeerBindingSchema>;
export type WorkDesktopPeerRequest11 = z.infer<typeof WorkDesktopPeerRequest11Schema>;
export type WorkDesktopPeerCheckRequest = z.infer<typeof WorkDesktopPeerCheckRequestSchema>;
export type WorkDesktopPeerCheckResponse = z.infer<typeof WorkDesktopPeerCheckResponseSchema>;
export type WorkDesktopPeerAssertionClaims11 = z.infer<typeof WorkDesktopPeerAssertionClaims11Schema>;
