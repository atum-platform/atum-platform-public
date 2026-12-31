import { z } from "zod";
import {
  AgentHomeAuthorityCaseSchema, AgentHomePlacementRecordSchema, decideAgentHomeAuthorityAdmission,
} from "./agent-home-placement.js";
import { LedgerStateSchema, TurnGrantSchema } from "./device-service.js";
import { canonicalJson } from "./host-fs.js";
import { sha256Schema } from "./internal-schemas.js";
import { WorkRunIdSchema, WorkThreadIdSchema } from "./work-route.js";

/** Separate negotiation. An agent-home version, a device Hello or a Work link never implies this profile. */
export const PERSONAL_ADMISSION_PROFILE = "atum.personal-admission/1" as const;
const profile = z.literal(PERSONAL_ADMISSION_PROFILE);
const uuid = TurnGrantSchema.shape.grantId;
const positive = z.int().positive();
export const PersonalHostSchema = z.strictObject({
  profile, capability: z.literal("encrypted_owner_dm_document"),
  environmentId: uuid, environmentKeySha256: sha256Schema, processGeneration: positive,
});

const turn = { profile, requestId: uuid, inputDigest: sha256Schema };
const document = { threadId: WorkThreadIdSchema, runId: WorkRunIdSchema, documentSha256: sha256Schema };
export const PersonalCheckSchema = z.discriminatedUnion("phase", [
  z.strictObject({ ...turn, phase: z.literal("launch") }),
  z.strictObject({ ...turn, ...document, phase: z.enum(["document", "publish"]) }),
]);

// Private server projection only. Compare the original binding with a fresh resolution
// at the receiver. No credential or client-selected authority appears in a check.
const binding = TurnGrantSchema.pick({
  grantId: true, ownerUserId: true, agentPrincipal: true, targetDeviceServiceId: true,
  enrollmentEpoch: true, accountEpoch: true, connectionId: true, issuedAt: true, expiresAt: true,
}).extend({
  host: PersonalHostSchema, homeId: uuid, homeEpoch: positive, selectedGeneration: positive,
  executorTerm: positive, audienceRevision: positive, roomId: TurnGrantSchema.shape.roomId.unwrap(),
  eventId: TurnGrantSchema.shape.eventId.unwrap(), recipient: TurnGrantSchema.shape.ownerUserId,
  workspaceId: uuid, documentId: uuid, providerBindingSha256: sha256Schema,
});
const authority = AgentHomeAuthorityCaseSchema.shape;
export const PersonalAdmissionFactsSchema = z.strictObject({
  profile, enabled: z.literal(true), placement: AgentHomePlacementRecordSchema,
  trusted: authority.trusted, current: binding,
  enrollment: z.literal("active"), lease: z.literal("active"), grant: z.literal("active"),
  source: z.literal("encrypted_owner_dm"), provider: z.literal("approved_personal_unattended"),
  isolated: z.literal(true), stopped: z.literal(false),
  receipt: z.strictObject({
    bound: binding, requestId: uuid, inputDigest: sha256Schema, launch: LedgerStateSchema,
    // Populated only from a confirmed launch and an exact document approval.
    approved: z.strictObject({ ...document, document: LedgerStateSchema, publish: LedgerStateSchema }).nullable(),
  }).refine(({ launch, approved }) => !approved || (launch === "completed"
    && (approved.document === "completed" || approved.publish === "not_started"))),
});

export const PersonalEnvelopeSchema = authority.presented.extend({ host: PersonalHostSchema, check: PersonalCheckSchema });
export const PersonalDecisionSchema = z.discriminatedUnion("outcome", [
  z.strictObject({ outcome: z.literal("admit") }),
  z.strictObject({ outcome: z.literal("lookup") }),
  z.strictObject({
    outcome: z.literal("refused"),
    reason: z.enum(["unsupported_host", "invalid_request", "unavailable", "stale_authority", "conflict"]),
  }),
]);
type Decision = z.infer<typeof PersonalDecisionSchema>;

/**
 * Reference decision inside a serialized online claim, never a bearer grant.
 * The receiver authenticates the complete envelope and supplies server facts.
 * Only the winner of the durable not_started -> started CAS may act.
 */
export function decidePersonalAdmission(envelope: unknown, serverFacts: unknown): Decision {
  if (!PersonalHostSchema.safeParse((envelope as { host?: unknown } | null)?.host).success)
    return { outcome: "refused", reason: "unsupported_host" };
  const request = PersonalEnvelopeSchema.safeParse(envelope);
  if (!request.success) return { outcome: "refused", reason: "invalid_request" };
  const facts = PersonalAdmissionFactsSchema.safeParse(serverFacts);
  if (!facts.success) return { outcome: "refused", reason: "unavailable" };

  const { check, host } = request.data;
  const { placement, trusted, current, receipt } = facts.data;
  if (placement.location.kind !== "mac" || placement.activeMove !== null
    || canonicalJson(placement.location) !== canonicalJson(trusted.placement)
    || placement.location.deviceServiceId !== current.targetDeviceServiceId
    || placement.selectedGeneration !== current.selectedGeneration
    || placement.homeId !== current.homeId || current.homeId !== trusted.homeId
    || placement.homeEpoch !== current.homeEpoch || current.homeEpoch !== trusted.homeEpoch
    || placement.ownerUserId !== current.ownerUserId || current.ownerUserId !== trusted.ownerUserId
    || placement.agentPrincipal !== current.agentPrincipal || current.agentPrincipal !== trusted.agentPrincipal
    || current.recipient !== current.ownerUserId || current.executorTerm !== trusted.executorTerm
    || current.issuedAt > trusted.nowPlatform || current.expiresAt <= trusted.nowPlatform
    || trusted.operation.kind !== "invocation" || trusted.operation.id !== check.requestId
    || decideAgentHomeAuthorityAdmission(request.data, trusted).outcome !== "accepted"
    || canonicalJson(host) !== canonicalJson(current.host)
    || canonicalJson(current) !== canonicalJson(receipt.bound))
    return { outcome: "refused", reason: "stale_authority" };
  if (check.requestId !== receipt.requestId || check.inputDigest !== receipt.inputDigest)
    return { outcome: "refused", reason: "conflict" };
  let state = receipt.launch;
  if (check.phase !== "launch") {
    const { approved } = receipt;
    if (!approved || approved.threadId !== check.threadId || approved.runId !== check.runId
      || approved.documentSha256 !== check.documentSha256
      || (check.phase === "publish" && approved.document !== "completed"))
      return { outcome: "refused", reason: "conflict" };
    state = approved[check.phase];
  }
  return state === "not_started" ? { outcome: "admit" } : { outcome: "lookup" };
}
