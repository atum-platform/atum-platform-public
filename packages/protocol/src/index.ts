import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";
import {
  ActionBlastDomainSchema,
  ActionClassSchema,
  ActionDetailSchema,
  ActionParamsSchema,
  ActionProposalSchema,
  ActionRiskDeclarationSchema,
  ArtifactEventPayloadSchema,
  ArtifactStatusSchema,
  AttachmentSchema,
  MemoryCategorySchema,
  MemorySensitivitySchema,
  MemorySourceKindSchema,
  NegotiatedCapabilitiesSchema,
  ResourcePresentationIntentSchema,
  TurnSubjectSchema,
  actionPresentationTextSchema,
  isJsonValue,
  type NegotiatedCapabilities,
  type SpecialistEvent,
} from "@atum-platform/specialist-protocol";

export {
  ActionBlastDomainSchema,
  ActionClassSchema,
  ActionDetailSchema,
  ActionParamsSchema,
  ActionProposalSchema,
  ActionRequestEventPayloadSchema,
  ActionRiskDeclarationSchema,
  ArtifactEmbedSchema,
  ArtifactEventPayloadSchema,
  ArtifactStatusSchema,
  AttachmentSchema,
  CapabilityNameSchema,
  DeltaEventPayloadSchema,
  ErrorEventPayloadSchema,
  HandoffPreambleSchema,
  IntakeRequiredEventPayloadSchema,
  IntroductionOfferEventPayloadSchema,
  MemoryCategorySchema,
  MemorySensitivitySchema,
  MemorySourceKindSchema,
  MessageCompleteEventPayloadSchema,
  NegotiatedCapabilitiesSchema,
  ProgressEventPayloadSchema,
  ProgressStateSchema,
  ProviderMemoryEnvelopeSchema,
  ResourcePresentationIntentSchema,
  ResourceViewKindSchema,
  SharedMemoryEntrySchema,
  SpecialistEventSchema,
  TurnMemoryCategorySchema,
  TurnMemoryEntrySchema,
  TurnMemoryRequestSchema,
  TurnMemoryV2RequestSchema,
  TurnMemoryV2SubjectSchema,
  TurnRequestSchema,
  TurnSubjectSchema,
  TypingEventPayloadSchema,
  parseSpecialistEvent,
  serializeSpecialistEvent,
  type ActionBlastDomain,
  type ActionClass,
  type ActionDetail,
  type ActionParams,
  type ActionProposal,
  type ActionRequestEventPayload,
  type ActionRiskDeclaration,
  type ArtifactEmbed,
  type ArtifactEventPayload,
  type Attachment,
  type DeltaEventPayload,
  type ErrorEventPayload,
  type HandoffPreamble,
  type IntakeRequiredEventPayload,
  type IntroductionOfferEventPayload,
  type MemoryCategory,
  type MemorySensitivity,
  type MessageCompleteEventPayload,
  type NegotiatedCapabilities,
  type ProgressEventPayload,
  type ProgressState,
  type ProviderMemoryEnvelope,
  type ResourcePresentationIntent,
  type ResourceViewKind,
  type SharedMemoryEntry,
  type SpecialistEvent,
  type TurnMemoryCategory,
  type TurnMemoryEntry,
  type TurnMemoryRequest,
  type TurnMemoryV2Request,
  type TurnMemoryV2Subject,
  type TurnRequest,
  type TurnSubject,
  type TypingEventPayload,
} from "@atum-platform/specialist-protocol";

export * from "./host-fs.js";
export { canonicalJson } from "./host-fs.js";
export * from "./host-status.js";
export * from "./agent-session.js";
export * from "./agent-session-attach.js";
export * from "./approval-surface.js";
export {
  APP_LIFECYCLE_PROFILE,
  APP_LIFECYCLE_SIGNING_DOMAIN,
  APP_LIFECYCLE_V2_PROFILE,
  APP_LIFECYCLE_V2_SIGNING_DOMAIN,
  ClaimRedeemedLifecycleEventSchema,
  ClaimRedeemedLifecycleV2EventSchema,
  LifecycleEnvelopePayloadSchema,
  LifecycleEnvelopeV2PayloadSchema,
  LifecycleEnvelopeV2WireSchema,
  LifecycleEnvelopeWireSchema,
  LinkUnlinkedLifecycleV2EventSchema,
  lifecycleSigningInput,
  lifecycleV2SigningInput,
  parseLifecycleEnvelope,
  parseLifecycleV2Envelope,
  type LifecycleEnvelopeExpectations,
  type ParsedLifecycleEnvelope,
  type ParsedLifecycleV2Envelope,
} from "@atum-platform/app-protocol";
export * from "./app-launch.js";
export * from "./app-manifest.js";
export * from "./app-intake-direct.js";
export * from "./app-catalog.js";
export * from "./roster-state.js";
export * from "./app-history.js";
export * from "./app-onboarding.js";
export * from "./official-accounts.js";
export * from "./company-workspace.js";
export * from "./company-ai.js";
export * from "./company-private-cos.js";
export * from "./company-funding.js";
export * from "./company-board.js";
export * from "./company-bot-profile.js";
export * from "./company-host.js";
export * from "./company-project-brain.js";
export * from "./participants.js";
export * from "./assistant-name.js";
export * from "./device-service.js";
export * from "./agent-home.js";
export * from "./execution-policy.js";
export * from "./agent-chats.js";
export * from "./google-connection.js";
export * from "./managed-recall.js";
export * from "./cloud-computer.js";
export * from "./agent-home-placement.js";
export * from "./agent-placement-connection.js";
export * from "./personal-admission.js";
export * from "./browser-import.js";
export * from "./bot-api.js";
export * from "./look-pack.js";
export * from "./agent-sweep.js";
export * from "./occurrence-outcome.js";
export * from "./scheduled-jobs.js";
export * from "./agent-sources.js";
export * from "./agent-source-gates.js";
export * from "./contacts.js";
export * from "./company-people-roles.js";
export * from "./work-phone.js";
export * from "./work-desktop-peer.js";
export * from "./work-desktop-peer-1.1.js";
export * from "./company-work.js";

import { dateTimeSchema, sha256Schema, uuidSchema } from "./internal-schemas.js";
import { DeviceResourceRefSchema, DeviceTransportErrorCodeSchema } from "./agent-session.js";

const dateSchema = z.iso.date();
export const ATUM_CAPABILITIES = Object.freeze({
  intakeModal: "intake.modal",
  panelArtifact: "panel.artifact",
  panelEmbed: "panel.embed",
  panelProgress: "panel.progress",
  streaming: "response.streaming",
  actionsConfirm: "actions.confirm",
} as const);

export const HostMemoryDecisionSchema = z.object({
  turn_id: uuidSchema,
  app_id: uuidSchema,
  outcome: z.enum(["supplied", "granted_empty", "not_authorized", "revoked", "changed_during_turn"]),
  attempted: z.boolean(),
  selected_entry_ids: z.array(uuidSchema).max(8),
  grant_versions: z.array(z.number().int().positive()).max(8),
  recorded_at: dateTimeSchema,
}).strict().superRefine((value, context) => {
  if (value.selected_entry_ids.length !== value.grant_versions.length) {
    context.addIssue({ code: "custom", message: "selected entries and grant versions must align" });
  }
  if (new Set(value.selected_entry_ids).size !== value.selected_entry_ids.length) {
    context.addIssue({ code: "custom", path: ["selected_entry_ids"], message: "selected entry IDs must be unique" });
  }
  const requiresSelection = value.outcome === "supplied" || value.outcome === "changed_during_turn";
  if (requiresSelection !== (value.selected_entry_ids.length > 0)) {
    context.addIssue({ code: "custom", path: ["selected_entry_ids"], message: "outcome and selected entries disagree" });
  }
});
function unicodeCodePointTextSchema(minimum: number, maximum: number, field: string) {
  return z.string().superRefine((value, context) => {
    let count = 0;
    for (const character of value) {
      const codePoint = character.codePointAt(0)!;
      if (codePoint >= 0xd800 && codePoint <= 0xdfff) {
        context.addIssue({ code: "custom", message: `${field} must contain Unicode code points` });
        return;
      }
      count += 1;
    }
    if (count < minimum || count > maximum) {
      context.addIssue({ code: "custom", message: `${field} must contain ${minimum}..${maximum} Unicode code points` });
    }
  });
}

const TurnRoomCapabilitiesSchema = z.object({
  version: z.literal(1),
  enabled: z.tuple([]),
}).strict();

/** Strict provider-only room turn envelope. It carries no history, memory, or attachment context. */
export const TurnRoomRequestSchema = z.object({
  profile: z.literal("atum.turn-room/1"),
  turn_id: uuidSchema,
  conversation_id: uuidSchema,
  subject: TurnSubjectSchema.extend({ link_epoch: z.number().int().min(1).max(2_147_483_647) }).strict(),
  invocation: z.object({
    kind: z.enum(["mention", "reply"]),
    text: unicodeCodePointTextSchema(1, 20_000, "invocation.text"),
  }).strict(),
  quote: z.object({
    text: unicodeCodePointTextSchema(1, 4_000, "quote.text"),
  }).strict().nullable(),
  context: z.object({
    channel: z.literal("atum"),
    client: z.enum(["web", "desktop", "mobile"]),
    room: z.object({
      policy: z.literal("addressed_only"),
    }).strict(),
    capabilities: TurnRoomCapabilitiesSchema,
  }).strict(),
}).strict();

/** Parse the additive room profile without broadening existing Turn parsers. */
export function parseTurnRoomRequest(value: unknown): TurnRoomRequest {
  return TurnRoomRequestSchema.parse(value);
}

/** Additive shared-group profile; v1 stays strictly addressed-only. */
export const TurnSharedGroupRequestSchema = TurnRoomRequestSchema.extend({
  profile: z.literal("atum.turn-room/2"),
  context: z.object({
    channel: z.literal("atum"), client: z.enum(["web", "desktop", "mobile"]),
    room: z.object({policy:z.literal("shared_group"), history:z.object({
      messages:z.array(z.object({id:uuidSchema,version:z.number().int().positive(),speaker:z.object({
        kind:z.enum(["user","assistant","specialist"]),id:z.string().min(1).check(utf16Max(256)),display_name:z.string().min(1).check(utf16Max(120))
      }).strict(),text:unicodeCodePointTextSchema(1,6000,"history.text")}).strict()).min(1).max(12),
      watermark:uuidSchema,truncated:z.boolean()
    }).strict()}).strict(), capabilities:TurnRoomCapabilitiesSchema
  }).strict()
}).strict().superRefine((value,ctx)=>{
  const h=value.context.room.history;
  if ([...JSON.stringify(h)].length>6000) ctx.addIssue({code:"custom",message:"history exceeds shared context budget"});
  if (h.messages.at(-1)?.id!==h.watermark || new Set(h.messages.map(m=>m.id)).size!==h.messages.length)
    ctx.addIssue({code:"custom",message:"history watermark or identity is invalid"});
});
export type TurnSharedGroupRequest = z.infer<typeof TurnSharedGroupRequestSchema>;

// Private advisory is deliberately a new profile. Do not widen the stateless
// room envelope above with history or private-context fields.
// Advisory apps negotiate the same typed panel/action vocabulary as normal
// turns. Capability negotiation never authorizes an action: existing owner and
// action-owner gates still decide execution.
const TurnAdvisoryCapabilitiesSchema = NegotiatedCapabilitiesSchema;
const AdvisoryTargetSchema = z.object({
  kind: z.enum(["specialist", "assistant"]),
  id: z.string().min(1).check(utf16Max(131)),
}).strict().superRefine((value, context) => {
  if (value.kind === "specialist" && !/^[a-z][a-z0-9-]{0,62}$/.test(value.id)) {
    context.addIssue({ code: "custom", path: ["id"], message: "specialist advisor IDs must be normalized slugs" });
  }
  if (value.kind === "assistant" && !uuidSchema.safeParse(value.id).success) {
    context.addIssue({ code: "custom", path: ["id"], message: "assistant advisor IDs must be UUIDs" });
  }
});
const AdvisoryMessageSchema = z.object({
  id: uuidSchema,
  version: z.number().int().positive(),
  sequence: z.number().int().positive(),
  speaker: z.object({ kind: z.enum(["owner", "specialist", "assistant"]), id: z.string().min(1).check(utf16Max(131)) }).strict(),
  text: unicodeCodePointTextSchema(1, 20_000, "context.messages.text"),
}).strict();

/** Strict owner-private advisory envelope. Apps load only their own private context locally. */
export const TurnAdvisoryRequestSchema = z.object({
  profile: z.literal("atum.turn-advisory/1"),
  turn_id: uuidSchema,
  conversation_id: uuidSchema,
  subject: TurnSubjectSchema.extend({ link_epoch: z.number().int().min(1).max(2_147_483_647) }).strict(),
  request: z.object({
    message_id: uuidSchema,
    text: unicodeCodePointTextSchema(1, 20_000, "request.text"),
    locale: z.string().check(utf16Min(2)).check(utf16Max(35)),
  }).strict(),
  round: z.object({ id: uuidSchema, slot: z.number().int().positive().max(1_000_000) }).strict(),
  context: z.object({
    channel: z.literal("atum"),
    client: z.enum(["web", "desktop", "mobile"]),
    mode: z.literal("private_advisory"),
    audience_revision: z.number().int().positive().max(2_147_483_647),
    advisor: AdvisoryTargetSchema,
    context_revision: z.number().int().positive().max(2_147_483_647),
    invalidations: z.array(z.object({
      message_id: uuidSchema,
      version: z.number().int().positive(),
      kind: z.enum(["recalled", "superseded"]),
    }).strict()).max(80),
    messages: z.array(AdvisoryMessageSchema).max(80),
    watermark: z.object({ sequence: z.number().int().positive(), message_id: uuidSchema }).strict(),
    capabilities: TurnAdvisoryCapabilitiesSchema,
  }).strict(),
}).strict().superRefine((value, context) => {
  const messages = value.context.messages;
  for (let index = 1; index < messages.length; index += 1) {
    if (messages[index - 1]!.sequence >= messages[index]!.sequence) {
      context.addIssue({ code: "custom", path: ["context", "messages", index, "sequence"], message: "advisory messages must be strictly sequence ordered" });
    }
  }
  const tail = messages.at(-1);
  if (!tail || tail.sequence !== value.context.watermark.sequence || tail.id !== value.context.watermark.message_id) {
    context.addIssue({ code: "custom", path: ["context", "watermark"], message: "watermark must identify the final advisory message" });
  }
});

export function parseTurnAdvisoryRequest(value: unknown): TurnAdvisoryRequest {
  return TurnAdvisoryRequestSchema.parse(value);
}

export const MemoryEntrySchema = z.object({
  user_id: uuidSchema,
  content: z.string().min(1),
  category: MemoryCategorySchema,
  sensitivity: MemorySensitivitySchema,
  source: z.object({
    specialist: z.string().min(1),
    kind: MemorySourceKindSchema,
    date: dateSchema,
  }),
});

export const AppMemoryGrantSchema = z.object({
  app_id: uuidSchema,
  app_slug: z.string().min(1).check(utf16Max(63)),
  category: MemoryCategorySchema,
  sensitivity_ceiling: MemorySensitivitySchema,
  grant_version: z.number().int().positive(),
  granted_at: dateTimeSchema,
  revoked_at: dateTimeSchema.nullable(),
}).strict();
export const SetMemoryGrantRequestSchema = z.object({
  specialist: z.string().min(1).check(utf16Max(63)),
  category: MemoryCategorySchema,
  sensitivity_ceiling: MemorySensitivitySchema.nullable(),
}).strict();
export const PromoteMemoryRequestSchema = z.object({
  user_id: uuidSchema,
  content: z.string().trim().min(1).check(utf16Max(2_000)),
  category: MemoryCategorySchema,
  sensitivity: MemorySensitivitySchema,
  source_kind: MemorySourceKindSchema,
  source_date: dateSchema,
  idempotency_key: z.string().trim().min(1).check(utf16Max(200)),
}).strict();
export const IntroductionDecisionRequestSchema = z.object({
  decision: z.enum(["accepted", "declined"]),
  share_memory: z.boolean().default(false),
}).strict();
export const IntroductionDecisionResponseSchema = z.object({
  introduction_id: uuidSchema,
  status: z.enum(["accepted", "declined"]),
  conversation_id: uuidSchema.nullable(),
}).strict();

export const IntroductionStatusSchema = z.enum(["offered", "accepted", "declined"]);
export const IntroductionSchema = z.object({
  introduction_id: uuidSchema,
  user_id: uuidSchema,
  from: z.string().min(1),
  to: z.string().min(1),
  reason: z.string().min(1),
  context_summary: z.string().min(1),
  status: IntroductionStatusSchema,
  offered_at: dateTimeSchema,
  accepted_at: dateTimeSchema.nullable(),
  declined_at: dateTimeSchema.nullable(),
  first_turn_at: dateTimeSchema.nullable(),
  second_session_at: dateTimeSchema.nullable(),
  paid_at: dateTimeSchema.nullable(),
});

export const ConversationParticipantTypeSchema = z.enum(["user", "specialist"]);
const ConversationParticipantBaseSchema = z.object({
  id: uuidSchema,
  conversation_id: uuidSchema,
  display_name: z.string().min(1).nullable().optional(),
  read_at: dateTimeSchema.nullable().optional(),
});
export const ConversationParticipantSchema = z.discriminatedUnion("participant_type", [
  ConversationParticipantBaseSchema.extend({
    participant_type: z.literal("user"),
    user_id: uuidSchema,
    specialist: z.null().optional(),
  }),
  ConversationParticipantBaseSchema.extend({
    participant_type: z.literal("specialist"),
    user_id: z.null().optional(),
    specialist: z.string().min(1),
  }),
]);

const providerReferenceSchema = z.string()
  .trim()
  .min(1)
  .check(utf16Max(200))
  .regex(/^[A-Za-z0-9][A-Za-z0-9._:-]*$/, "provider references must be opaque machine identifiers");
const providerEventTypeSchema = z.string()
  .min(1)
  .check(utf16Max(63))
  .regex(/^[a-z][a-z0-9-]*(?:\.[a-z][a-z0-9-]*)*$/, "event types must be lowercase machine identifiers");

export const ConversationModeSchema = z.literal("anonymous");
export const ConversationPolicyIdSchema = z.string()
  .check(utf16Min(4))
  .check(utf16Max(100))
  .regex(/^[a-z][a-z0-9-]*(?:\.[a-z][a-z0-9-]*)*\.v[1-9][0-9]*$/, "policy ids must end in a positive .vN version");
export const ConversationExternalRefSchema = z.object({
  type: providerEventTypeSchema,
  id: providerReferenceSchema,
}).strict();
export const ConversationCreationMetadataSchema = z.object({
  occurred_at: dateTimeSchema,
}).strict();
export const ConversationCreationRequestSchema = z.object({
  protocol: z.literal(0),
  idempotency_key: providerReferenceSchema,
  external_ref: ConversationExternalRefSchema,
  participants: z.array(z.object({ user_id: uuidSchema }).strict()).length(2),
  mode: ConversationModeSchema,
  policy_id: ConversationPolicyIdSchema,
  metadata: ConversationCreationMetadataSchema,
}).strict().superRefine((value, context) => {
  if (value.participants[0]?.user_id === value.participants[1]?.user_id) {
    context.addIssue({
      code: "custom",
      path: ["participants"],
      message: "conversation participants must be two distinct Atum users",
    });
  }
});
export const ConversationCreationResponseSchema = z.object({
  protocol: z.literal(0),
  conversation_id: uuidSchema,
  external_ref: ConversationExternalRefSchema,
  mode: ConversationModeSchema,
  policy_id: ConversationPolicyIdSchema,
  created_at: dateTimeSchema,
  replayed: z.boolean(),
}).strict();
export const ConversationCreationFingerprintInputSchema = z.object({
  source_app_id: uuidSchema,
  external_ref: ConversationExternalRefSchema,
  participant_user_ids: z.array(uuidSchema).length(2),
  mode: ConversationModeSchema,
  policy_id: ConversationPolicyIdSchema,
}).strict();
export const ConversationProviderErrorCodeSchema = z.enum([
  "unauthorized",
  "unsupported_protocol_version",
  "invalid_request",
  "insufficient_scope",
  "policy_not_allowed",
  "participant_not_authorized",
  "participant_unavailable",
  "idempotency_conflict",
  "external_reference_conflict",
  "rate_limited",
  "conversation_unavailable",
]);
const ConversationProviderErrorFieldsSchema = z.record(
  z.string().min(1).check(utf16Max(200)),
  z.array(z.string().min(1).check(utf16Max(200))).max(8),
).superRefine((value, context) => {
  if (Object.keys(value).length > 32) {
    context.addIssue({ code: "custom", message: "error fields must contain at most 32 entries" });
  }
});
export const ConversationProviderErrorResponseSchema = z.object({
  error: z.discriminatedUnion("code", [
    z.object({ code: z.literal("unauthorized"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("unsupported_protocol_version"), retryable: z.literal(false) }).strict(),
    z.object({
      code: z.literal("invalid_request"),
      retryable: z.literal(false),
      fields: ConversationProviderErrorFieldsSchema.optional(),
    }).strict(),
    z.object({ code: z.literal("insufficient_scope"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("policy_not_allowed"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("participant_not_authorized"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("participant_unavailable"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("idempotency_conflict"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("external_reference_conflict"), retryable: z.literal(false) }).strict(),
    z.object({
      code: z.literal("rate_limited"),
      retryable: z.literal(true),
      retry_after_seconds: z.number().int().min(1).max(86_400),
    }).strict(),
    z.object({
      code: z.literal("conversation_unavailable"),
      retryable: z.literal(true),
      retry_after_seconds: z.number().int().min(1).max(86_400).optional(),
    }).strict(),
  ]),
}).strict();
export const ConversationCreationAuditSchema = z.object({
  event_id: uuidSchema,
  source_app_id: uuidSchema,
  credential_id: uuidSchema,
  idempotency_key: providerReferenceSchema,
  external_ref: ConversationExternalRefSchema,
  source_occurred_at: dateTimeSchema,
  request_fingerprint: sha256Schema,
  conversation_id: uuidSchema,
  outcome: z.enum(["created", "replayed"]),
  recorded_at: dateTimeSchema,
}).strict();

export function serializeConversationCreationFingerprintInput(
  sourceAppId: string,
  request: z.input<typeof ConversationCreationRequestSchema>,
): string {
  const parsed = ConversationCreationRequestSchema.parse(request);
  return JSON.stringify(ConversationCreationFingerprintInputSchema.parse({
    source_app_id: sourceAppId.toLowerCase(),
    external_ref: parsed.external_ref,
    participant_user_ids: parsed.participants
      .map((participant) => participant.user_id.toLowerCase())
      .sort((left, right) => left < right ? -1 : left > right ? 1 : 0),
    mode: parsed.mode,
    policy_id: parsed.policy_id,
  }));
}

// Platform API artifact registration uses the same shape as the SSE payload.
export const ArtifactSchema = ArtifactEventPayloadSchema;
export const ArtifactListingResponseSchema = z.object({
  artifacts: z.array(ArtifactSchema).max(100),
}).strict();
export const ArtifactResponseSchema = z.object({
  artifact: ArtifactSchema,
}).strict();

// Durable host-side pointers to resources emitted during a specialist turn.
// Deliberately excludes URLs: public and signed URLs are minted only by the
// authenticated resource routes when the workspace needs to render a resource.
export const ResourceRefSchema = z.object({
  kind: z.literal("artifact"),
  resource_id: z.string().min(1).check(utf16Max(200)),
  type: z.string().min(1).check(utf16Max(100)),
  title: z.string().min(1).check(utf16Max(500)),
  status: ArtifactStatusSchema,
  presentation: ResourcePresentationIntentSchema.optional(),
}).strict();
export const ResourceRefsSchema = z.array(ResourceRefSchema).max(16);

const actionConstraintNameSchema = z.string()
  .min(1)
  .check(utf16Max(100))
  .regex(/^[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)*$/, "scope constraint names must be lowercase identifiers");
export const ActionScopeConstraintSchema = z.object({
  name: actionConstraintNameSchema,
  operator: z.enum(["equals", "prefix", "allow"]),
  value: z.string().min(1).check(utf16Max(500)),
}).strict();
export const ActionScopeEnvelopeSchema = z.object({
  domain: ActionBlastDomainSchema,
  constraints: z.array(ActionScopeConstraintSchema).max(16),
  expires_at: dateTimeSchema,
  max_executions: z.literal(1),
}).strict().superRefine((value, context) => {
  if (value.domain !== "self" && value.constraints.length === 0) {
    context.addIssue({ code: "custom", path: ["constraints"], message: "non-self action scopes require at least one constraint" });
  }
});
export const ActionSubjectSchema = z.object({
  subject_id: providerReferenceSchema,
  installation_id: uuidSchema,
}).strict();
export const ActionProposalFingerprintInputSchema = z.object({
  source_job_id: uuidSchema,
  app_version_id: uuidSchema,
  action_id: z.string().trim().min(1).check(utf16Max(200)),
  kind: ActionClassSchema,
  summary: actionPresentationTextSchema(200),
  details: z.array(ActionDetailSchema).max(6),
  params: ActionParamsSchema,
  risk: ActionRiskDeclarationSchema,
  expires_at: dateTimeSchema,
}).strict();
export const ActionScopeFingerprintInputSchema = z.object({
  proposal_id: uuidSchema,
  scope: ActionScopeEnvelopeSchema,
}).strict();
export const ActionExecutionRequestSchema = z.object({
  protocol: z.literal(0),
  proposal_id: uuidSchema,
  execution_id: uuidSchema,
  action_id: z.string().trim().min(1).check(utf16Max(200)),
  app_id: uuidSchema,
  app_version_id: uuidSchema,
  subject: ActionSubjectSchema,
  params: ActionParamsSchema,
  approved_at: dateTimeSchema,
  scope: ActionScopeEnvelopeSchema,
  request_fingerprint: sha256Schema,
}).strict().superRefine((value, context) => {
  const approvedAt = Date.parse(value.approved_at);
  const scopeExpiresAt = Date.parse(value.scope.expires_at);
  if (approvedAt >= scopeExpiresAt) {
    context.addIssue({ code: "custom", path: ["scope", "expires_at"], message: "action scope must expire after approval" });
  }
  if (scopeExpiresAt - approvedAt > 86_400_000) {
    context.addIssue({ code: "custom", path: ["scope", "expires_at"], message: "action scope cannot remain valid for more than 24 hours" });
  }
});
export const ActionReceiptOutcomeSchema = z.enum(["succeeded", "partial", "failed", "cancelled"]);
export const ActionReceiptSchema = z.object({
  receipt_id: uuidSchema,
  proposal_id: uuidSchema,
  execution_id: uuidSchema,
  action_id: z.string().trim().min(1).check(utf16Max(200)),
  app_id: uuidSchema,
  app_version_id: uuidSchema,
  subject_id: providerReferenceSchema,
  request_fingerprint: sha256Schema,
  scope_fingerprint: sha256Schema,
  outcome: ActionReceiptOutcomeSchema,
  result: z.object({
    code: z.string().min(1).check(utf16Max(100)).regex(/^[a-z][a-z0-9_]*$/),
    message: actionPresentationTextSchema(500),
    resource_refs: ResourceRefsSchema,
  }).strict(),
  proposed_at: dateTimeSchema,
  approved_at: dateTimeSchema,
  started_at: dateTimeSchema,
  completed_at: dateTimeSchema,
  replayed: z.boolean(),
}).strict().superRefine((value, context) => {
  const timeline = [value.proposed_at, value.approved_at, value.started_at, value.completed_at].map(Date.parse);
  if (timeline.some((time, index) => index > 0 && time < timeline[index - 1]!)) {
    context.addIssue({ code: "custom", message: "action receipt timestamps must be chronological" });
  }
});
export const ActionExecutionResponseSchema = z.object({
  protocol: z.literal(0),
  receipt: ActionReceiptSchema,
}).strict();
export const ActionProviderErrorCodeSchema = z.enum([
  "unauthorized",
  "unsupported_protocol_version",
  "invalid_request",
  "insufficient_scope",
  "capability_unavailable",
  "policy_denied",
  "action_not_found",
  "action_expired",
  "action_stale",
  "idempotency_conflict",
  "execution_in_progress",
  "rate_limited",
  "provider_unavailable",
  "reconciliation_required",
]);
export const ActionProviderErrorResponseSchema = z.object({
  error: z.discriminatedUnion("code", [
    z.object({ code: z.literal("unauthorized"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("unsupported_protocol_version"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("invalid_request"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("insufficient_scope"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("capability_unavailable"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("policy_denied"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("action_not_found"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("action_expired"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("action_stale"), retryable: z.literal(false) }).strict(),
    z.object({ code: z.literal("idempotency_conflict"), retryable: z.literal(false) }).strict(),
    z.object({
      code: z.literal("execution_in_progress"),
      retryable: z.literal(true),
      retry_after_seconds: z.number().int().min(1).max(86_400),
    }).strict(),
    z.object({
      code: z.literal("rate_limited"),
      retryable: z.literal(true),
      retry_after_seconds: z.number().int().min(1).max(86_400),
    }).strict(),
    z.object({
      code: z.literal("provider_unavailable"),
      retryable: z.literal(true),
      retry_after_seconds: z.number().int().min(1).max(86_400).optional(),
    }).strict(),
    z.object({
      code: z.literal("reconciliation_required"),
      retryable: z.literal(true),
      retry_after_seconds: z.number().int().min(1).max(86_400).optional(),
    }).strict(),
  ]),
}).strict();
export const ActionExecutionAuditSchema = z.object({
  event_id: uuidSchema,
  proposal_id: uuidSchema,
  execution_id: uuidSchema,
  app_id: uuidSchema,
  app_version_id: uuidSchema,
  credential_id: uuidSchema,
  subject_id: providerReferenceSchema,
  request_fingerprint: sha256Schema,
  scope_fingerprint: sha256Schema,
  outcome: z.enum(["approved", "declined", "expired", "executed", "replayed", "reconciled"]),
  receipt_id: uuidSchema.nullable(),
  recorded_at: dateTimeSchema,
}).strict();

// Owner-session projection frozen by the audience-of-one v2 amendment. These
// DTOs deliberately contain presentation-safe server truth only; execution
// authority and app/provider credentials never cross the browser boundary.
export const ActionExecutorKindSchema = z.enum(["provider", "device"]);
export const ActionProjectionStateSchema = z.enum([
  "proposed", "queued", "waiting", "claimed", "running", "partial", "uncertain",
  "succeeded", "failed", "declined", "expired", "cancelled", "interrupted", "revoked",
  "policy_denied",
]);
export const ActionProjectionRiskSchema = z.enum(["low", "medium", "high", "destructive"]);
export const ActionProjectionDetailSchema = z.object({
  label: z.string().trim().min(1).check(utf16Max(60)),
  value: z.string().trim().min(1).check(utf16Max(200)),
}).strict();
export const ActionProjectionProgressSchema = z.object({
  sequence: z.number().int().positive(),
  state: z.enum(["running", "partial", "uncertain"]),
  label: actionPresentationTextSchema(160),
  detail: actionPresentationTextSchema(500).nullable(),
  occurred_at: dateTimeSchema,
}).strict();
export const ActionProjectionResourceRefSchema = z.object({
  kind: z.enum(["artifact", "document", "image", "file"]),
  resource_id: z.string().trim().min(1).check(utf16Max(200)),
  type: z.string().trim().min(1).check(utf16Max(100)),
  title: actionPresentationTextSchema(500),
  status: z.string().trim().min(1).check(utf16Max(50)),
  presentation: ResourcePresentationIntentSchema.optional(),
}).strict();
export const ActionProjectionSchema = z.object({
  proposal_id: uuidSchema,
  execution_id: uuidSchema.nullable(),
  conversation_id: uuidSchema,
  source_message_id: uuidSchema,
  assistant_message_id: uuidSchema.nullable(),
  app_name: actionPresentationTextSchema(80),
  action_id: z.string().trim().min(1).check(utf16Max(200)),
  state: ActionProjectionStateSchema,
  summary: actionPresentationTextSchema(200),
  details: z.array(ActionProjectionDetailSchema).max(6),
  risk: ActionProjectionRiskSchema,
  confirmation_tier: z.enum(["standard", "destructive"]),
  copy_key: z.string().min(1).check(utf16Max(80)),
  workspace_path: z.string().regex(/^\/actions\/[0-9a-f-]{36}$/i),
  progress: z.array(ActionProjectionProgressSchema).max(12),
  device_name: actionPresentationTextSchema(100).nullable(),
  cancellable: z.boolean(),
  outcome_message: actionPresentationTextSchema(200).nullable(),
  resource_refs: z.array(ActionProjectionResourceRefSchema).max(16),
  failure_message_id: uuidSchema.nullable(),
  updated_at: dateTimeSchema,
  expires_at: dateTimeSchema,
  reconciliation_deadline: dateTimeSchema.nullable(),
}).strict().superRefine((value, context) => {
  if ((value.confirmation_tier === "destructive") !== (value.risk === "destructive")) {
    context.addIssue({ code: "custom", path: ["confirmation_tier"], message: "destructive risk requires destructive confirmation" });
  }
  if (value.state === "failed" && (value.outcome_message === null || value.failure_message_id === null)) {
    context.addIssue({ code: "custom", path: ["failure_message_id"], message: "failed projections require the owner failure triplet" });
  }
});
export const ActionDiscoveryEntrySchema = z.object({
  source_message_id: uuidSchema,
  assistant_message_id: uuidSchema.nullable(),
  actions: z.array(ActionProjectionSchema).max(12),
}).strict();
export const ActionDiscoveryResponseSchema = z.object({
  conversation_id: uuidSchema,
  entries: z.array(ActionDiscoveryEntrySchema).max(50),
}).strict();

// Audience-of-1 device transport. This is an additive 0.7.2 surface: the
// provider-facing protocol remains protocol 0 and every 0.7.1 schema above is
// unchanged. Browser and companion callers share these strict DTOs.
export const AUDIENCE_ONE_PROFILE = "atum.audience-one/1" as const;
export const AudienceOneProfileSchema = z.literal(AUDIENCE_ONE_PROFILE);
const boundedMachineIdSchema = z.string().trim().min(1).check(utf16Max(200))
  .regex(/^[A-Za-z0-9][A-Za-z0-9._:-]*$/, "machine ids must be bounded opaque identifiers");
const clientVersionSchema = z.string().trim().min(1).check(utf16Max(100)).regex(/^\S+$/);
const deviceTextSchema = (maximum: number) => z.string().trim().min(1).check(utf16Max(maximum))
  .refine((value) => !/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Cs}\p{Co}]/u.test(value),
    "device text cannot contain control or invisible direction characters");

export const DevicePresenceSchema = z.enum(["online", "running", "partial", "uncertain"]);
export const DeviceCredentialStateSchema = z.enum(["active", "rotate", "revoked"]);
export const DeviceInstallationStateSchema = z.enum(["paired", "online", "stale", "offline", "revoked", "unpaired"]);
export const DeviceExecutionStateSchema = z.enum([
  "approved", "queued", "waiting", "claimed", "running", "partial", "uncertain",
  "succeeded", "failed", "cancelled", "interrupted", "revoked",
]);
export const DeviceProgressStateSchema = z.enum(["running", "partial", "uncertain"]);
export const DeviceSettlementOutcomeSchema = z.enum(["succeeded", "partial", "failed", "cancelled"]);

export const PairingRequestSchema = z.object({
  profile: AudienceOneProfileSchema,
  display_name: deviceTextSchema(100),
}).strict();
export const PairingOfferSchema = z.object({
  profile: AudienceOneProfileSchema,
  pairing_id: uuidSchema,
  pairing_code: z.string().regex(/^[0-9A-HJKMNP-TV-Z]{13}$/),
  expires_at: dateTimeSchema,
}).strict();
export const PairingExchangeSchema = z.object({
  profile: AudienceOneProfileSchema,
  pairing_code: z.string().regex(/^[0-9A-HJKMNP-TV-Z]{13}$/),
  installation_nonce: boundedMachineIdSchema,
  device_name: deviceTextSchema(100),
  client_version: clientVersionSchema,
  device_model: deviceTextSchema(100).optional(),
  os_version: deviceTextSchema(100).optional(),
}).strict();
export const PairingGrantSchema = z.object({
  profile: AudienceOneProfileSchema,
  installation_id: uuidSchema,
  device_credential: z.string().check(utf16Min(32)).check(utf16Max(512)),
  credential_expires_at: dateTimeSchema,
  heartbeat_interval_seconds: z.number().int().min(10).max(300),
  execution_request_signing_public_key: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
  execution_request_signing_key_id: z.string().regex(/^[!-~]{1,128}$/),
}).strict();
export const CredentialRotationRequestSchema = z.object({
  profile: AudienceOneProfileSchema,
  idempotency_key: boundedMachineIdSchema,
}).strict();
export const CredentialRotationGrantSchema = z.object({
  profile: AudienceOneProfileSchema,
  installation_id: uuidSchema,
  device_credential: z.string().check(utf16Min(32)).check(utf16Max(512)),
  credential_expires_at: dateTimeSchema,
  rotated_grace_expires_at: dateTimeSchema,
  replayed: z.boolean(),
}).strict();
export const HeartbeatSchema = z.object({
  profile: AudienceOneProfileSchema,
  boot_id: boundedMachineIdSchema,
  presence: DevicePresenceSchema,
  client_version: clientVersionSchema,
  sent_at: dateTimeSchema,
  active_execution_id: uuidSchema.optional(),
}).strict();
export const HeartbeatAckSchema = z.object({
  profile: AudienceOneProfileSchema,
  accepted_at: dateTimeSchema,
  next_heartbeat_seconds: z.number().int().min(10).max(300),
  credential_state: DeviceCredentialStateSchema,
  minimum_client_version: clientVersionSchema.optional(),
}).strict();
export const DeviceClaimSchema = z.object({
  profile: AudienceOneProfileSchema,
  boot_id: boundedMachineIdSchema,
  capabilities: z.array(ActionClassSchema).max(64).superRefine((value, context) => {
    if (new Set(value).size !== value.length) context.addIssue({ code: "custom", message: "capabilities must be unique" });
  }),
  client_version: clientVersionSchema,
}).strict();
const memoryOriginAppNameSchema = z.string().refine((value) => {
  const count = Array.from(value).length;
  return count >= 1 && count <= 80 && value.trim().length > 0 && !/[\p{Cc}\p{Cf}\p{Cs}]/u.test(value);
}, "source_app_name must contain 1..80 safe Unicode scalar values");
const memoryOriginAppIdSchema = uuidSchema.refine(
  (value) => value !== "00000000-0000-0000-0000-000000000000",
  "source_app_id must not be the nil UUID",
);
const OwnerMemoryProvenanceSchema = z.object({
  source: z.literal("owner_memory"),
  source_id: uuidSchema,
  selected_at: dateTimeSchema,
  source_app_id: memoryOriginAppIdSchema.optional(),
  recorded_at: dateTimeSchema.optional(),
  source_app_name: memoryOriginAppNameSchema.optional(),
}).strict().superRefine((value, context) => {
  const origin = [value.source_app_id, value.recorded_at, value.source_app_name];
  const present = origin.filter((item) => item !== undefined).length;
  if (present !== 0 && present !== origin.length) {
    context.addIssue({
      code: "custom",
      message: "source_app_id, recorded_at, and source_app_name must be all present or all absent",
    });
  }
});
export const OwnerMemorySelectionSchema = z.object({
  content: z.string().trim().min(1).check(utf16Max(2_000)),
  provenance: OwnerMemoryProvenanceSchema,
}).strict();
export const ClaimedExecutionSchema = z.object({
  execution_id: uuidSchema,
  proposal_id: uuidSchema,
  conversation_id: uuidSchema,
  source_message_id: uuidSchema,
  request_text: z.string().trim().min(1).check(utf16Max(20_000)),
  locale: z.string().check(utf16Min(2)).check(utf16Max(35)),
  bounded_turn_context: z.array(z.string().trim().min(1).check(utf16Max(2_000))).max(20),
  owner_memory: z.array(OwnerMemorySelectionSchema).max(50),
  execution_request: ActionExecutionRequestSchema,
  // Exact opaque UTF-8 bytes authenticated by execution_request_signature.
  // Consumers must verify this string before parsing it as JSON.
  execution_request_canonical: z.string().min(1).check(utf16Max(131_072)),
  execution_request_key_id: z.string().regex(/^[!-~]{1,128}$/),
  execution_request_signature: z.string().regex(/^[A-Za-z0-9_-]{86}$/),
  scope_fingerprint: sha256Schema,
  lease_token: z.string().check(utf16Min(16)).check(utf16Max(512)),
  lease_fence: z.number().int().positive(),
  lease_expires_at: dateTimeSchema,
}).strict();
export const ClaimResultSchema = z.discriminatedUnion("result", [
  z.object({ profile: AudienceOneProfileSchema, result: z.literal("none") }).strict(),
  z.object({ profile: AudienceOneProfileSchema, result: z.literal("claimed"), execution: ClaimedExecutionSchema }).strict(),
]);
export const DeviceLeaseAuthoritySchema = z.object({
  profile: AudienceOneProfileSchema,
  boot_id: boundedMachineIdSchema,
  lease_token: z.string().check(utf16Min(16)).check(utf16Max(512)),
  lease_fence: z.number().int().positive(),
}).strict();
export const RenewSchema = DeviceLeaseAuthoritySchema.extend({ sent_at: dateTimeSchema }).strict();
export const LeaseAckSchema = z.object({
  profile: AudienceOneProfileSchema,
  execution_id: uuidSchema,
  lease_fence: z.number().int().positive(),
  lease_expires_at: dateTimeSchema,
}).strict();
export const DeviceProgressSchema = DeviceLeaseAuthoritySchema.extend({
  sequence: z.number().int().positive(),
  state: DeviceProgressStateSchema,
  label: deviceTextSchema(160),
  detail: deviceTextSchema(500).optional(),
  sent_at: dateTimeSchema,
}).strict();
export const ProgressAckSchema = z.object({
  profile: AudienceOneProfileSchema,
  execution_id: uuidSchema,
  accepted_sequence: z.number().int().nonnegative(),
  authoritative_state: DeviceExecutionStateSchema,
}).strict();
export const DeviceFailureSchema = z.object({
  code: z.string().trim().min(1).check(utf16Max(100)).regex(/^[a-z][a-z0-9_]*$/),
  outcome_message: deviceTextSchema(200),
  retryable: z.boolean(),
}).strict();
export const SettleSchema = DeviceLeaseAuthoritySchema.extend({
  outcome: DeviceSettlementOutcomeSchema,
  message: deviceTextSchema(500),
  resource_refs: z.array(DeviceResourceRefSchema).max(16),
  completed_at: dateTimeSchema,
  failure: DeviceFailureSchema.optional(),
}).strict().superRefine((value, context) => {
  if (value.outcome === "failed" && value.failure === undefined) {
    context.addIssue({ code: "custom", path: ["failure"], message: "failed settlement requires failure" });
  }
  if (value.outcome !== "failed" && value.failure !== undefined) {
    context.addIssue({ code: "custom", path: ["failure"], message: "failure is valid only for failed settlement" });
  }
});
export const SettlementAckSchema = z.object({
  profile: AudienceOneProfileSchema,
  execution_id: uuidSchema,
  receipt_id: uuidSchema,
  authoritative_state: DeviceExecutionStateSchema,
  replayed: z.boolean(),
}).strict();
export const RevokeDeviceSchema = z.object({
  profile: AudienceOneProfileSchema,
  reason: z.string().trim().min(1).check(utf16Max(200)),
}).strict();
export const RevocationAckSchema = z.object({
  profile: AudienceOneProfileSchema,
  installation_id: uuidSchema,
  state: z.literal("revoked"),
  revoked_at: dateTimeSchema,
}).strict();
export const DeviceTransportErrorSchema = z.object({
  error: DeviceTransportErrorCodeSchema,
  retryable: z.boolean(),
  retry_after_seconds: z.number().int().min(1).max(86_400).optional(),
}).strict();

function canonicalizeJson(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(canonicalizeJson);
  if (value !== null && typeof value === "object") {
    return Object.fromEntries(Object.entries(value as Record<string, unknown>)
      .sort(([left], [right]) => compareUnicodeCodePoints(left, right))
      .map(([key, nested]) => [key, canonicalizeJson(nested)]));
  }
  return value;
}

function compareUnicodeCodePoints(left: string, right: string): number {
  const leftPoints = Array.from(left, (value) => value.codePointAt(0)!);
  const rightPoints = Array.from(right, (value) => value.codePointAt(0)!);
  const count = Math.min(leftPoints.length, rightPoints.length);
  for (let index = 0; index < count; index += 1) {
    if (leftPoints[index] !== rightPoints[index]) return leftPoints[index]! - rightPoints[index]!;
  }
  return leftPoints.length - rightPoints.length;
}

/**
 * Serializes the bounded Atum action canonical-JSON profile. The input must be
 * plain JSON, contain finite numbers, use safe keys, stay within the action
 * depth bound, and contain no lone UTF-16 surrogates.
 */
export function serializeActionCanonicalJson(value: unknown): string {
  if (!isJsonValue(value)) {
    throw new TypeError("action canonical JSON requires bounded plain JSON without lone surrogates");
  }
  return JSON.stringify(canonicalizeJson(value));
}

export function serializeActionProposalFingerprintInput(
  sourceJobId: string,
  appVersionId: string,
  proposal: z.input<typeof ActionProposalSchema>,
): string {
  const parsed = ActionProposalSchema.parse(proposal);
  const fingerprint = ActionProposalFingerprintInputSchema.parse({
    source_job_id: sourceJobId.toLowerCase(),
    app_version_id: appVersionId.toLowerCase(),
    ...parsed,
    expires_at: new Date(parsed.expires_at).toISOString(),
  });
  return serializeActionCanonicalJson(fingerprint);
}

export function serializeActionScopeFingerprintInput(
  proposalId: string,
  scope: z.input<typeof ActionScopeEnvelopeSchema>,
): string {
  const parsed = ActionScopeFingerprintInputSchema.parse({
    proposal_id: proposalId.toLowerCase(),
    scope: {
      ...scope,
      expires_at: new Date(scope.expires_at).toISOString(),
    },
  });
  return serializeActionCanonicalJson(parsed);
}

export type AtumCapability = typeof ATUM_CAPABILITIES[keyof typeof ATUM_CAPABILITIES];
export type HostMemoryDecision = z.infer<typeof HostMemoryDecisionSchema>;
export type TurnRoomRequest = z.infer<typeof TurnRoomRequestSchema>;
export type TurnAdvisoryRequest = z.infer<typeof TurnAdvisoryRequestSchema>;
export type MemoryEntry = z.infer<typeof MemoryEntrySchema>;
export type AppMemoryGrant = z.infer<typeof AppMemoryGrantSchema>;
export type SetMemoryGrantRequest = z.infer<typeof SetMemoryGrantRequestSchema>;
export type PromoteMemoryRequest = z.infer<typeof PromoteMemoryRequestSchema>;
export type IntroductionDecisionRequest = z.infer<typeof IntroductionDecisionRequestSchema>;
export type IntroductionDecisionResponse = z.infer<typeof IntroductionDecisionResponseSchema>;
export type Introduction = z.infer<typeof IntroductionSchema>;
export type ConversationParticipantType = z.infer<typeof ConversationParticipantTypeSchema>;
export type ConversationParticipant = z.infer<typeof ConversationParticipantSchema>;
export type ConversationMode = z.infer<typeof ConversationModeSchema>;
export type ConversationPolicyId = z.infer<typeof ConversationPolicyIdSchema>;
export type ConversationExternalRef = z.infer<typeof ConversationExternalRefSchema>;
export type ConversationCreationMetadata = z.infer<typeof ConversationCreationMetadataSchema>;
export type ConversationCreationRequest = z.infer<typeof ConversationCreationRequestSchema>;
export type ConversationCreationResponse = z.infer<typeof ConversationCreationResponseSchema>;
export type ConversationCreationFingerprintInput = z.infer<typeof ConversationCreationFingerprintInputSchema>;
export type ConversationProviderErrorCode = z.infer<typeof ConversationProviderErrorCodeSchema>;
export type ConversationProviderErrorResponse = z.infer<typeof ConversationProviderErrorResponseSchema>;
export type ConversationCreationAudit = z.infer<typeof ConversationCreationAuditSchema>;
export type Artifact = z.infer<typeof ArtifactSchema>;
export type ArtifactListingResponse = z.infer<typeof ArtifactListingResponseSchema>;
export type ArtifactResponse = z.infer<typeof ArtifactResponseSchema>;
export type ResourceRef = z.infer<typeof ResourceRefSchema>;
export type ResourceRefs = z.infer<typeof ResourceRefsSchema>;
export type ActionScopeConstraint = z.infer<typeof ActionScopeConstraintSchema>;
export type ActionScopeEnvelope = z.infer<typeof ActionScopeEnvelopeSchema>;
export type ActionSubject = z.infer<typeof ActionSubjectSchema>;
export type ActionProposalFingerprintInput = z.infer<typeof ActionProposalFingerprintInputSchema>;
export type ActionScopeFingerprintInput = z.infer<typeof ActionScopeFingerprintInputSchema>;
export type ActionExecutionRequest = z.infer<typeof ActionExecutionRequestSchema>;
export type ActionReceiptOutcome = z.infer<typeof ActionReceiptOutcomeSchema>;
export type ActionReceipt = z.infer<typeof ActionReceiptSchema>;
export type ActionExecutionResponse = z.infer<typeof ActionExecutionResponseSchema>;
export type ActionProviderErrorCode = z.infer<typeof ActionProviderErrorCodeSchema>;
export type ActionProviderErrorResponse = z.infer<typeof ActionProviderErrorResponseSchema>;
export type ActionExecutionAudit = z.infer<typeof ActionExecutionAuditSchema>;
export type ActionExecutorKind = z.infer<typeof ActionExecutorKindSchema>;
export type ActionProjectionState = z.infer<typeof ActionProjectionStateSchema>;
export type ActionProjectionResourceRef = z.infer<typeof ActionProjectionResourceRefSchema>;
export type ActionProjection = z.infer<typeof ActionProjectionSchema>;
export type ActionDiscoveryEntry = z.infer<typeof ActionDiscoveryEntrySchema>;
export type ActionDiscoveryResponse = z.infer<typeof ActionDiscoveryResponseSchema>;
export type PairingRequest = z.infer<typeof PairingRequestSchema>;
export type PairingOffer = z.infer<typeof PairingOfferSchema>;
export type PairingExchange = z.infer<typeof PairingExchangeSchema>;
export type PairingGrant = z.infer<typeof PairingGrantSchema>;
export type CredentialRotationRequest = z.infer<typeof CredentialRotationRequestSchema>;
export type CredentialRotationGrant = z.infer<typeof CredentialRotationGrantSchema>;
export type Heartbeat = z.infer<typeof HeartbeatSchema>;
export type HeartbeatAck = z.infer<typeof HeartbeatAckSchema>;
export type DeviceClaim = z.infer<typeof DeviceClaimSchema>;
export type ClaimResult = z.infer<typeof ClaimResultSchema>;
export type Renew = z.infer<typeof RenewSchema>;
export type LeaseAck = z.infer<typeof LeaseAckSchema>;
export type DeviceProgress = z.infer<typeof DeviceProgressSchema>;
export type ProgressAck = z.infer<typeof ProgressAckSchema>;
export type DeviceSettlement = z.infer<typeof SettleSchema>;
export type SettlementAck = z.infer<typeof SettlementAckSchema>;
export type RevokeDevice = z.infer<typeof RevokeDeviceSchema>;
export type RevocationAck = z.infer<typeof RevocationAckSchema>;
export type DeviceTransportErrorCode = z.infer<typeof DeviceTransportErrorCodeSchema>;

export function requiredCapabilityForEvent(event: SpecialistEvent): AtumCapability | null {
  switch (event.event) {
    case "artifact": return ATUM_CAPABILITIES.panelArtifact;
    case "progress": return ATUM_CAPABILITIES.panelProgress;
    case "action.request": return ATUM_CAPABILITIES.actionsConfirm;
    case "intake_required": return ATUM_CAPABILITIES.intakeModal;
    default: return null;
  }
}

export function specialistEventIsNegotiated(event: SpecialistEvent, capabilities: NegotiatedCapabilities): boolean {
  const required = requiredCapabilityForEvent(event);
  if (required !== null && !capabilities.enabled.includes(required)) return false;
  if (event.event === "artifact" && event.data.embed) {
    return capabilities.enabled.includes(ATUM_CAPABILITIES.panelEmbed);
  }
  return true;
}

export * from "./model-choice.js";
export * from "./provider-connections.js";
export * from "./chatgpt-relay.js";
export * from "./cloud-group.js";
export * from "./agent-hire.js";

export * from "./mac-jobs.js";
export * from "./work-route.js";
export * from "./work-plan-readiness.js";
export * from "./account-connections/index.js";

export {
  APP_LAUNCH_V2_PROFILE,
  APP_LAUNCH_V2_SIGNING_DOMAIN,
  AppLaunchV2PayloadSchema,
  AppLaunchV2WireSchema,
  AppPanelEmbedSchema,
  AppPanelMessageSchema,
  BotApiLaunchRedeemSchema,
  BotApiLaunchStatusSchema,
  BotApiLaunchSubjectSchema,
  BotApiLinkCompletionSchema,
  BotApiLinkReceiptSchema,
  appLaunchV2SigningInput,
  parseAppLaunchV2Envelope,
  type AppLaunchV2EnvelopeExpectations,
  type AppLaunchV2Payload,
  type AppLaunchV2Wire,
  type ParsedAppLaunchV2Envelope,
  APP_PANEL_GLYPHS,
  APP_PANEL_NEGOTIATION_HEADER,
  APP_PANEL_PROFILE,
  AppPanelSchema,
  appPanelSchemaForRoutes,
  type AppPanel,
  ATUM_PANEL_CONTEXT_LABEL_MAX_SCALARS,
  ATUM_PANEL_CONTEXT_MAX_BYTES,
  ATUM_PANEL_CONTEXT_PATH_MAX_BYTES,
  AppPanelGuestContextMessageSchema,
  AtumPanelContextEntitySchema,
  AtumPanelContextSchema,
  parseAtumPanelContext,
  type AppPanelGuestContextMessage,
  type AtumPanelContext,
  type AtumPanelContextEntity,
  APP_MANAGE_NEGOTIATION_HEADER,
  APP_MANAGE_PROFILE,
  AppManageSchema,
  appManageSchemaForRoutes,
  type AppManage,
} from "@atum-platform/app-protocol";

export * from "./matrix-device-session.js";

export * from "./routine-coverage.js";

export * from "@atum/store-contract";
export * from "./company-store.js";
export * from "./company-agent.js";


export * from "./managed-openrouter-catalog-v17.js";
export * from "./managed-openrouter-catalog-v18.js";
export * from "./company-cos-profile.js";

export * from './host-desk.js';
export * from './host-agent-control.js';
export * from './host-agent-learning.js';

export * from "./work-relay.js";
export * from "./work-relay-1.6.js";
export * from "./work-relay-effort-v2.js";
export * from "./work-relay-priority.js";
export * from "./work-account-consent.js";
export * from "./work-liveness-bootstrap.js";

export * from "./identity-forward.js";

export * from "./audience-turn.js";
export * from "./bot-api-chips.js";
export * from "./chat-memory.js";
export {
  APP_CONFORMANCE_REPORT_PROFILE,
  APP_SUBMISSION_PROFILE,
  AppChipLabelsSchema,
  AppConformanceCheckResultSchema,
  AppConformanceCheckStatusSchema,
  AppConformanceReportSchema,
  AppIconNameSchema,
  AppLocalPathSchema,
  AppRoutePlacementSchema,
  AppRouteSessionSchema,
  AppSubmissionFileHashSchema,
  AppSubmissionLaunchSchema,
  AppSubmissionLookAssetSchema,
  AppSubmissionLookSchema,
  AppSubmissionSchema,
  AppSurfaceDeclarationSchema,
  AppSurfaceDeclarationShape,
  AppSurfaceManageDeclarationSchema,
  AppSurfaceRouteItemSchema,
  IOS_COMMERCE_ROUTE_IDS,
  appSubmissionDigest,
  appSurfaceGlyphIssues,
  hasIosCommerceSegment,
  isIosCommerceRoute,
  projectAppSurfaceRoutes,
  validateAppSurfaceDeclaration,
  type AppConformanceCheckResult,
  type AppConformanceCheckStatus,
  type AppConformanceReport,
  type AppRouteDescriptor,
  type AppSubmission,
  type AppSubmissionFileHash,
  type AppSubmissionLaunch,
  type AppSubmissionLook,
  type AppSurfaceDeclaration,
  type AppSurfaceGlyphIssue,
  type AppSurfaceRouteItem,
} from "@atum-platform/app-protocol";
// `atum.app-submission/2`, its bundle manifest and the developer intake wire (public, re-exported unchanged).
export {
  APP_INTAKE_DOMAIN_PROOF_PATH_PREFIX,
  APP_INTAKE_ERROR_STATUS,
  APP_INTAKE_ROUTES,
  APP_SUBMISSION_BUNDLE_V2_PATHS,
  APP_SUBMISSION_BUNDLE_V2_PROFILE,
  APP_SUBMISSION_V2_LIMITS,
  APP_SUBMISSION_V2_MEMORY_CATEGORIES,
  APP_SUBMISSION_V2_PROFILE,
  AppIntakeBeginRequestSchema,
  AppIntakeDecisionReasonSchema,
  AppIntakeDecisionSchema,
  AppIntakeEmptyRequestSchema,
  AppIntakeErrorCodeSchema,
  AppIntakeErrorSchema,
  AppIntakeFileSchema,
  AppIntakeFileStoredResponseSchema,
  AppIntakeReviewRequestSchema,
  AppIntakeSubmissionListResponseSchema,
  AppIntakeSubmissionResponseSchema,
  AppIntakeSubmissionSchema,
  AppIntakeSubmissionStateSchema,
  AppIntakeVerifyDomainRequestSchema,
  AppIntakeVerifyDomainResponseSchema,
  AppSubmissionBundleV2FileRoleSchema,
  AppSubmissionBundleV2FileSchema,
  AppSubmissionBundleV2Schema,
  AppSubmissionV2Schema,
  appIntakeDomainProofPath,
  appSubmissionBundleV2ExpectedFiles,
  appSubmissionBundleV2Id,
  appSubmissionBundleV2Issues,
  appSubmissionBundleV2ManifestText,
  appSubmissionV2Digest,
  appSubmissionV2EndpointProfile,
  appSubmissionV2FileText,
  resolveAppSubmissionV2Endpoint,
  type AppIntakeBeginRequest,
  type AppIntakeError,
  type AppIntakeErrorCode,
  type AppIntakeFile,
  type AppIntakeReviewRequest,
  type AppIntakeSubmission,
  type AppIntakeSubmissionState,
  type AppSubmissionBundleV2,
  type AppSubmissionBundleV2File,
  type AppSubmissionBundleV2Issue,
  type AppSubmissionV2,
} from "@atum-platform/app-protocol";

export {
  COMPANY_BASE_MAC_CLEAR_REASONS,
  COMPANY_BASE_MAC_CONTRACT,
  COMPANY_BASE_MAC_CONTRACT_HEADER,
  COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE,
  COMPANY_BASE_MAC_LIMITS,
  COMPANY_BASE_MAC_PROOF_DOMAIN,
  COMPANY_BASE_MAC_REFUSAL_STATUS,
  COMPANY_BASE_MAC_SEAL_PURPOSE,
  COMPANY_BASE_MAC_STATES,
  CompanyBaseMacClearReasonSchema,
  CompanyBaseMacClearRequestSchema,
  CompanyBaseMacClearResponseSchema,
  CompanyBaseMacDeviceProofSchema,
  CompanyBaseMacEndpointSchema,
  CompanyBaseMacEnvironmentProofSchema,
  CompanyBaseMacErrorResponseSchema,
  CompanyBaseMacGrantMintRequestSchema,
  CompanyBaseMacGrantMintResponseSchema,
  CompanyBaseMacProofPayloadSchema,
  CompanyBaseMacRevocationSummarySchema,
  CompanyBaseMacSetBodySchema,
  CompanyBaseMacSetRequestSchema,
  CompanyBaseMacSetResponseSchema,
  CompanyBaseMacStateSchema,
  CompanyBaseMacStatusResponseSchema,
  CompanyBaseMacStatusSchema,
  companyBaseMacBodyDigest,
  companyBaseMacProofBytes,
  isAllowedCompanyBaseMacEndpoint,
  isCompanyBaseMacRefusalCode,
  type CompanyBaseMacClearReason,
  type CompanyBaseMacClearRequest,
  type CompanyBaseMacClearResponse,
  type CompanyBaseMacDeviceProof,
  type CompanyBaseMacEnvironmentProof,
  type CompanyBaseMacErrorResponse,
  type CompanyBaseMacGrantMintRequest,
  type CompanyBaseMacGrantMintResponse,
  type CompanyBaseMacProofPayload,
  type CompanyBaseMacRefusalCode,
  type CompanyBaseMacRevocationSummary,
  type CompanyBaseMacSetBody,
  type CompanyBaseMacSetRequest,
  type CompanyBaseMacSetResponse,
  type CompanyBaseMacState,
  type CompanyBaseMacStatus,
  type CompanyBaseMacStatusResponse,
} from "./company-base-mac.js";
