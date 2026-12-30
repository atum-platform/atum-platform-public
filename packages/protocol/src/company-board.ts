import { z } from "zod";
import { utf16Length, utf16Max, utf16Min } from "./utf16-string-bounds.ts";
import {
  COMPANY_AI_CAPABILITY_PROFILE,
  CompanyAIChannelCitationSchema,
  CompanyAICitationSchema,
  CompanyAIFileRefSchema,
} from "./company-ai.js";

/** Frozen by `spec/company-board/v1`. */
export const COMPANY_BOARD_PROFILE = "atum.company-board/1" as const;
export const COMPANY_BOARD_SCHEMA_VERSION = 1 as const;
export const COMPANY_BOARD_EVIDENCE_CAPABILITY = "company_board_evidence" as const;
export const COMPANY_BOARD_REMINDER_CAPABILITY = "board_due_reminder" as const;
export const COMPANY_BOARD_COLUMNS = ["suggested", "to_do", "in_progress", "blocked", "done"] as const;
export const COMPANY_BOARD_COLUMN_LABELS = Object.freeze({
  suggested: "Suggested", to_do: "To do", in_progress: "In progress", blocked: "Blocked", done: "Done",
} as const);
export const COMPANY_BOARD_LIMITS = Object.freeze({
  pageCards: 100, owners: 20, participants: 100, citations: 20,
  mutationChanges: 8, activity: 100, titleCharacters: 160, descriptionCharacters: 2_000,
} as const);

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const generation = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const counter = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const timestampMs = counter;
const sha256 = z.string().regex(/^[0-9a-f]{64}$/u);
const eventId = z.string().check(utf16Min(2)).check(utf16Max(512)).regex(/^[$][!-~]+$/u);
const roomId = z.string().check(utf16Min(4)).check(utf16Max(512)).regex(/^![!-9;-~]{1,255}:[!-~]{1,255}$/u);
const memberRef = z.string().check(utf16Length(43)).regex(/^[A-Za-z0-9_-]+$/u);
const cursor = z.string().min(1).check(utf16Max(512)).regex(/^[A-Za-z0-9_-]+$/u);
const leaseToken = z.string().check(utf16Min(32)).check(utf16Max(512)).regex(/^[A-Za-z0-9_-]+$/u);
const cardKey = z.string().regex(/^tsk_[A-Za-z0-9_-]{8,32}$/u);
const title = z.string().min(1).check(utf16Max(COMPANY_BOARD_LIMITS.titleCharacters));
const description = z.string().min(1).check(utf16Max(COMPANY_BOARD_LIMITS.descriptionCharacters));
const utcTimestamp = z.string()
  .regex(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z$/u)
  .refine(value => Number.isFinite(Date.parse(value)), "timestamp must be valid UTC RFC3339");
const ianaTimeZone = z.string().check(utf16Min(3)).check(utf16Max(64)).refine(value => {
  try { new Intl.DateTimeFormat("en-US", { timeZone: value }); return true; } catch { return false; }
}, "timeZone must be an IANA zone");

export const CompanyBoardColumnSchema = z.enum(COMPANY_BOARD_COLUMNS);
export type CompanyBoardColumn = z.infer<typeof CompanyBoardColumnSchema>;
export const CompanyBoardOriginSchema = z.enum(["human", "cos"]);

export const CompanyBoardDueSchema = z.discriminatedUnion("kind", [
  z.object({
    kind: z.literal("date"), date: z.iso.date(), timeZone: ianaTimeZone,
    originalText: z.string().min(1).check(utf16Max(160)),
  }).strict(),
  z.object({
    kind: z.literal("instant"), at: utcTimestamp, timeZone: ianaTimeZone,
    originalText: z.string().min(1).check(utf16Max(160)),
  }).strict(),
]);
export type CompanyBoardDue = z.infer<typeof CompanyBoardDueSchema>;

export const CompanyBoardActorSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("human"), memberRef }).strict(),
  z.object({ kind: z.literal("cos"), agentPrincipal: uuid }).strict(),
]);
export type CompanyBoardActor = z.infer<typeof CompanyBoardActorSchema>;

export const CompanyBoardPublicationScopeSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("company") }).strict(),
  z.object({
    kind: z.literal("channel"), channelId: uuid, historyScope: z.literal("shared"),
    admissionGeneration: generation, scopeDigest: sha256,
  }).strict(),
]);
export type CompanyBoardPublicationScope = z.infer<typeof CompanyBoardPublicationScopeSchema>;

export const CompanyBoardProvenanceRefSchema = z.union([
  CompanyAICitationSchema,
  z.object({ kind: z.literal("board_event"), eventId: uuid, at: utcTimestamp }).strict(),
]);
export type CompanyBoardProvenanceRef = z.infer<typeof CompanyBoardProvenanceRefSchema>;

export const CompanyBoardFieldProvenanceSchema = z.object({
  origin: CompanyBoardOriginSchema, actor: CompanyBoardActorSchema, at: utcTimestamp,
  references: z.array(CompanyBoardProvenanceRefSchema).min(1).max(COMPANY_BOARD_LIMITS.citations),
}).strict().superRefine((value, context) => {
  if (value.origin !== value.actor.kind) {
    context.addIssue({ code: "custom", path: ["origin"], message: "field origin must match the recorded actor" });
  }
});
export type CompanyBoardFieldProvenance = z.infer<typeof CompanyBoardFieldProvenanceSchema>;

export const CompanyBoardConversationSchema = z.object({
  channelId: uuid, threadRootEventId: eventId,
}).strict();

export const CompanyBoardCardSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  companyId: uuid, boardId: uuid, cardId: uuid, displayKey: cardKey, revision: generation,
  title, description: description.nullable(), status: CompanyBoardColumnSchema,
  accepted: z.boolean(), owners: z.array(memberRef).max(COMPANY_BOARD_LIMITS.owners),
  primaryOwner: memberRef.nullable(), participants: z.array(memberRef).max(COMPANY_BOARD_LIMITS.participants),
  due: CompanyBoardDueSchema.nullable(), projectId: uuid.nullable(),
  citations: z.array(CompanyAICitationSchema).max(COMPANY_BOARD_LIMITS.citations),
  conversation: CompanyBoardConversationSchema.nullable(),
  publicationScope: CompanyBoardPublicationScopeSchema,
  fieldProvenance: z.object({
    title: CompanyBoardFieldProvenanceSchema,
    description: CompanyBoardFieldProvenanceSchema.nullable(),
    owners: CompanyBoardFieldProvenanceSchema,
    due: CompanyBoardFieldProvenanceSchema,
    status: CompanyBoardFieldProvenanceSchema,
    projectTag: CompanyBoardFieldProvenanceSchema.nullable(),
  }).strict(),
  origin: CompanyBoardOriginSchema, createdBy: CompanyBoardActorSchema, createdAt: utcTimestamp,
  updatedBy: CompanyBoardActorSchema, updatedAt: utcTimestamp, archived: z.boolean(),
  canEdit: z.boolean(), canPropose: z.boolean(), canAccept: z.boolean(), canArchive: z.boolean(), canUndo: z.boolean(),
}).strict().superRefine((value, context) => {
  if (new Set(value.owners).size !== value.owners.length || new Set(value.participants).size !== value.participants.length) {
    context.addIssue({ code: "custom", path: ["owners"], message: "member references must be unique" });
  }
  if (value.primaryOwner !== null && !value.owners.includes(value.primaryOwner)) {
    context.addIssue({ code: "custom", path: ["primaryOwner"], message: "primary owner must be an owner" });
  }
  if (value.accepted !== (value.status !== "suggested")) {
    context.addIssue({ code: "custom", path: ["accepted"], message: "Suggested is the only nonbinding status" });
  }
  if (value.origin !== value.createdBy.kind) {
    context.addIssue({ code: "custom", path: ["origin"], message: "card origin must match its creator" });
  }
  if (value.publicationScope.kind === "channel") {
    const scopeChannelId = value.publicationScope.channelId;
    if (value.conversation === null || value.conversation.channelId !== scopeChannelId
      || value.citations.some(citation => citation.channelId !== scopeChannelId)) {
      context.addIssue({ code: "custom", path: ["publicationScope"], message: "channel cards stay inside one source publication audience" });
    }
  } else if (value.conversation !== null) {
    context.addIssue({ code: "custom", path: ["conversation"], message: "source-less company cards have no channel discussion target" });
  }
});
export type CompanyBoardCard = z.infer<typeof CompanyBoardCardSchema>;

export const CompanyBoardViewSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), companyId: uuid, boardId: uuid,
  revision: generation, columns: z.tuple(COMPANY_BOARD_COLUMNS.map(column => z.literal(column)) as [
    z.ZodLiteral<"suggested">, z.ZodLiteral<"to_do">, z.ZodLiteral<"in_progress">,
    z.ZodLiteral<"blocked">, z.ZodLiteral<"done">,
  ]),
}).strict();
export type CompanyBoardView = z.infer<typeof CompanyBoardViewSchema>;

export const CompanyBoardListRequestSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), cursor: cursor.nullable(),
  projectId: uuid.nullable(), ownerMemberRef: memberRef.nullable(),
  due: z.enum(["all", "due_soon", "overdue", "no_due"]), includeArchived: z.boolean(),
}).strict();
export type CompanyBoardListRequest = z.infer<typeof CompanyBoardListRequestSchema>;
export const CompanyBoardPageSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), board: CompanyBoardViewSchema,
  cards: z.array(CompanyBoardCardSchema).max(COMPANY_BOARD_LIMITS.pageCards), nextCursor: cursor.nullable(),
}).strict().refine(value => new Set(value.cards.map(card => card.cardId)).size === value.cards.length,
"card ids must be unique after permission filtering");
export type CompanyBoardPage = z.infer<typeof CompanyBoardPageSchema>;

const commandBase = { schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), requestId: uuid };
export const CompanyBoardPatchSchema = z.object({
  title: title.optional(), description: description.nullable().optional(),
  owners: z.array(memberRef).max(COMPANY_BOARD_LIMITS.owners).optional(), primaryOwner: memberRef.nullable().optional(),
  participants: z.array(memberRef).max(COMPANY_BOARD_LIMITS.participants).optional(),
  due: CompanyBoardDueSchema.nullable().optional(), status: CompanyBoardColumnSchema.optional(),
  projectId: uuid.nullable().optional(),
}).strict().refine(value => Object.keys(value).length > 0, "patch must change at least one field");
export const CompanyBoardCommandSchema = z.discriminatedUnion("operation", [
  z.object({ ...commandBase, operation: z.literal("create"), cardId: uuid, title, projectId: uuid.nullable().optional() }).strict(),
  z.object({ ...commandBase, operation: z.literal("patch"), cardId: uuid, expectedCardRevision: generation, patch: CompanyBoardPatchSchema }).strict(),
  z.object({
    ...commandBase, operation: z.literal("accept"), cardId: uuid, expectedCardRevision: generation,
    status: z.enum(["to_do", "in_progress", "blocked"]),
  }).strict(),
  z.object({ ...commandBase, operation: z.literal("archive"), cardId: uuid, expectedCardRevision: generation, archived: z.boolean() }).strict(),
  z.object({
    ...commandBase, operation: z.literal("undo"), cardId: uuid, expectedCardRevision: generation,
    targetEventId: uuid,
  }).strict(),
]);
export type CompanyBoardCommand = z.infer<typeof CompanyBoardCommandSchema>;
export const CompanyBoardCommandResponseSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), duplicate: z.boolean(), card: CompanyBoardCardSchema,
}).strict();
export type CompanyBoardCommandResponse = z.infer<typeof CompanyBoardCommandResponseSchema>;

export const CompanyBoardFieldValueSchema = z.discriminatedUnion("field", [
  z.object({ field: z.literal("title"), value: title }).strict(),
  z.object({ field: z.literal("description"), value: description.nullable() }).strict(),
  z.object({
    field: z.literal("owners"), owners: z.array(memberRef).max(COMPANY_BOARD_LIMITS.owners),
    primaryOwner: memberRef.nullable(), participants: z.array(memberRef).max(COMPANY_BOARD_LIMITS.participants),
  }).strict(),
  z.object({ field: z.literal("due"), value: CompanyBoardDueSchema.nullable() }).strict(),
  z.object({ field: z.literal("status"), value: CompanyBoardColumnSchema }).strict(),
  z.object({ field: z.literal("project_tag"), value: uuid.nullable() }).strict(),
  z.object({ field: z.literal("archived"), value: z.boolean() }).strict(),
]);
export const CompanyBoardFieldChangeSchema = z.object({
  field: z.enum(["title", "description", "owners", "due", "status", "project_tag", "archived"]),
  before: CompanyBoardFieldValueSchema.nullable(), after: CompanyBoardFieldValueSchema.nullable(),
  provenance: CompanyBoardFieldProvenanceSchema,
}).strict().superRefine((value, context) => {
  if ((value.before !== null && value.before.field !== value.field)
    || (value.after !== null && value.after.field !== value.field)) {
    context.addIssue({ code: "custom", path: ["field"], message: "change values must match their field" });
  }
});

export const CompanyBoardHumanSignalSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("native_command"), memberRef, requestId: uuid }).strict(),
  z.object({ kind: z.literal("matrix_event"), memberRef, citation: CompanyAIChannelCitationSchema }).strict(),
]);
export const CompanyBoardCompletionAuthoritySchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("assignee"), memberRef, signal: CompanyBoardHumanSignalSchema }).strict(),
  z.object({ kind: z.literal("owner_admin"), memberRef, signal: CompanyBoardHumanSignalSchema }).strict(),
]);

export const CompanyBoardMutationEventSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), eventId: uuid, companyId: uuid, boardId: uuid,
  cardId: uuid, cardRevision: generation, requestId: uuid,
  operation: z.enum(["create", "patch", "accept", "archive", "undo", "derive", "remind"]),
  origin: CompanyBoardOriginSchema, actor: CompanyBoardActorSchema,
  initiatingHumanEvent: CompanyAIChannelCitationSchema.nullable(),
  changes: z.array(CompanyBoardFieldChangeSchema).min(1).max(COMPANY_BOARD_LIMITS.mutationChanges),
  compensatesEventId: uuid.nullable(), completionAuthority: CompanyBoardCompletionAuthoritySchema.nullable(),
  at: utcTimestamp,
}).strict().superRefine((value, context) => {
  if (value.origin !== value.actor.kind) {
    context.addIssue({ code: "custom", path: ["origin"], message: "mutation origin must match its actor" });
  }
  if ((value.operation === "undo") !== (value.compensatesEventId !== null)) {
    context.addIssue({ code: "custom", path: ["compensatesEventId"], message: "Undo is an explicit compensating mutation" });
  }
  const marksDone = value.changes.some(change => change.field === "status"
    && change.after?.field === "status" && change.after.value === "done");
  if (marksDone !== (value.completionAuthority !== null)) {
    context.addIssue({ code: "custom", path: ["completionAuthority"], message: "Done requires an assignee or owner/admin human signal" });
  }
});
export type CompanyBoardMutationEvent = z.infer<typeof CompanyBoardMutationEventSchema>;

export const CompanyBoardEvidenceProposalSchema = z.object({
  title: title.optional(), owners: z.array(memberRef).max(COMPANY_BOARD_LIMITS.owners).optional(),
  primaryOwner: memberRef.nullable().optional(), due: CompanyBoardDueSchema.nullable().optional(),
  status: CompanyBoardColumnSchema.optional(), projectId: uuid.nullable().optional(),
}).strict().refine(value => Object.keys(value).length > 0, "evidence proposal must contain a field");
export const CompanyBoardEvidenceRequestSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), operation: z.literal("propose"), requestId: uuid,
  companyId: uuid, channelId: uuid, eventId, actionDigest: sha256,
  cardId: uuid.nullable(), expectedCardRevision: generation.nullable(), proposal: CompanyBoardEvidenceProposalSchema,
}).strict();
export const CompanyBoardEvidenceResponseSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  state: z.enum(["applied", "suggested", "duplicate", "ignored"]), card: CompanyBoardCardSchema.nullable(),
}).strict();

export const CompanyBoardWorkItemSchema = z.object({
  companyId: uuid, channelId: uuid, roomId, assignmentEpoch: generation, authorityGeneration: generation,
  channelGeneration: generation, activationCursor: cursor, observedStreamPosition: counter,
  factsStreamPosition: counter, validUntil: utcTimestamp,
}).strict().refine(value => value.factsStreamPosition >= value.observedStreamPosition,
"board work requires caught-up membership facts");
export const CompanyBoardWorkPageSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  items: z.array(CompanyBoardWorkItemSchema).max(100), nextCursor: cursor.nullable(),
}).strict();

export const CompanyBoardReminderKindSchema = z.enum(["due", "overdue"]);
export const CompanyBoardReminderTargetSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("source_thread"), channelId: uuid, threadRootEventId: eventId }).strict(),
  z.object({ kind: z.literal("board_attention"), memberRefs: z.array(memberRef).min(1).max(COMPANY_BOARD_LIMITS.participants) }).strict(),
]);
export const CompanyBoardReminderWorkItemSchema = z.object({
  companyId: uuid, boardId: uuid, cardId: uuid, cardRevision: generation, dueRevision: generation,
  reminderKind: CompanyBoardReminderKindSchema, occurrenceId: uuid, dueAt: utcTimestamp,
  recipientMemberRefs: z.array(memberRef).min(1).max(COMPANY_BOARD_LIMITS.participants),
  target: CompanyBoardReminderTargetSchema, assignmentEpoch: generation, validUntil: utcTimestamp,
}).strict().superRefine((value, context) => {
  if (new Set(value.recipientMemberRefs).size !== value.recipientMemberRefs.length) {
    context.addIssue({ code: "custom", path: ["recipientMemberRefs"], message: "reminder recipients must be unique" });
  }
});
export const CompanyBoardReminderWorkPageSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  items: z.array(CompanyBoardReminderWorkItemSchema).max(100), nextCursor: cursor.nullable(),
}).strict();
export const CompanyBoardReminderCommitRequestSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), occurrenceId: uuid, cardId: uuid,
  cardRevision: generation, reminderKind: CompanyBoardReminderKindSchema,
  outcome: z.enum(["published", "suppressed"]), publishedEvent: eventId.nullable(),
}).strict().superRefine((value, context) => {
  if ((value.outcome === "published") !== (value.publishedEvent !== null)) {
    context.addIssue({ code: "custom", path: ["publishedEvent"], message: "only a published reminder has an event" });
  }
});
export const CompanyBoardReminderCommitResponseSchema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), recorded: z.literal(true), occurrenceId: uuid,
}).strict();

export function companyBoardReminderEligible(card: CompanyBoardCard): boolean {
  return card.accepted && card.status !== "done" && !card.archived && card.due !== null;
}

export const CompanyBoardCapabilitiesSchema = z.object({
  answerProfile: z.literal(COMPANY_AI_CAPABILITY_PROFILE), answerTools: z.tuple([]),
  evidenceCapability: z.literal(COMPANY_BOARD_EVIDENCE_CAPABILITY),
  reminderCapability: z.literal(COMPANY_BOARD_REMINDER_CAPABILITY),
}).strict();

export interface CompanyBoardNativeHandlers {
  list(companyId: string, input: CompanyBoardListRequest): Promise<CompanyBoardPage>;
  card(companyId: string, cardId: string): Promise<CompanyBoardCard>;
  command(companyId: string, input: CompanyBoardCommand): Promise<CompanyBoardCommandResponse>;
}

export interface CompanyBoardControllerHandlers {
  work(cursorValue: string | null): Promise<z.infer<typeof CompanyBoardWorkPageSchema>>;
  evidence(input: z.infer<typeof CompanyBoardEvidenceRequestSchema>): Promise<z.infer<typeof CompanyBoardEvidenceResponseSchema>>;
  reminders(cursorValue: string | null): Promise<z.infer<typeof CompanyBoardReminderWorkPageSchema>>;
  reminder(input: z.infer<typeof CompanyBoardReminderCommitRequestSchema>): Promise<z.infer<typeof CompanyBoardReminderCommitResponseSchema>>;
}

/** Additive 1.1 reminder facts. Frozen /1 schemas and bytes above are unchanged. */
export const COMPANY_BOARD_PROFILE_V11 = "atum.company-board/1.1" as const;
export const COMPANY_BOARD_WIRE_HEADER = "X-Atum-Company-Board" as const;
export const COMPANY_BOARD_WIRE_VALUE_V11 = "1.1" as const;

const matrixUserId = z.string().check(utf16Min(3)).check(utf16Max(1024)).regex(/^@[!-9;-~]{1,255}:[!-~]{1,255}$/u);

export const CompanyBoardReminderRecipientV11Schema = z.object({
  memberRef, matrixUserId: matrixUserId.nullable(), muted: z.boolean(), dnd: z.boolean(),
  preferenceSource: z.literal("company_default"),
}).strict();
export type CompanyBoardReminderRecipientV11 = z.infer<typeof CompanyBoardReminderRecipientV11Schema>;

export const CompanyBoardReminderClaimV11Schema = z.object({
  holderId: uuid, leaseToken, leaseExpiresAt: utcTimestamp,
}).strict();
export type CompanyBoardReminderClaimV11 = z.infer<typeof CompanyBoardReminderClaimV11Schema>;

export const CompanyBoardReminderWorkItemV11Schema = z.object({
  companyId: uuid, boardId: uuid, cardId: uuid, cardRevision: generation, dueRevision: generation,
  reminderKind: CompanyBoardReminderKindSchema, occurrenceId: uuid, dueAt: utcTimestamp,
  timeZone: ianaTimeZone,
  recipientMemberRefs: z.array(memberRef).min(1).max(COMPANY_BOARD_LIMITS.participants),
  recipients: z.array(CompanyBoardReminderRecipientV11Schema).min(1).max(COMPANY_BOARD_LIMITS.participants),
  target: CompanyBoardReminderTargetSchema, assignmentEpoch: generation, validUntil: utcTimestamp,
  claim: CompanyBoardReminderClaimV11Schema,
}).strict().superRefine((value, context) => {
  if (new Set(value.recipientMemberRefs).size !== value.recipientMemberRefs.length) {
    context.addIssue({ code: "custom", path: ["recipientMemberRefs"], message: "reminder recipients must be unique" });
  }
  const facts = value.recipients.map(recipient => recipient.memberRef);
  if (new Set(facts).size !== facts.length
    || facts.length !== value.recipientMemberRefs.length
    || facts.some(memberRefValue => !value.recipientMemberRefs.includes(memberRefValue))) {
    context.addIssue({ code: "custom", path: ["recipients"],
      message: "each current recipient carries exactly one notification fact" });
  }
});
export type CompanyBoardReminderWorkItemV11 = z.infer<typeof CompanyBoardReminderWorkItemV11Schema>;

export const CompanyBoardReminderWorkPageV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  items: z.array(CompanyBoardReminderWorkItemV11Schema).max(100), nextCursor: cursor.nullable(),
}).strict();
export type CompanyBoardReminderWorkPageV11 = z.infer<typeof CompanyBoardReminderWorkPageV11Schema>;

export const CompanyBoardReminderCommitRequestV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), occurrenceId: uuid, cardId: uuid,
  cardRevision: generation, reminderKind: CompanyBoardReminderKindSchema,
  claimGeneration: generation, claimHolderId: uuid, claimToken: leaseToken,
  outcome: z.enum(["published", "suppressed"]), publishedEvent: eventId.nullable(),
}).strict().superRefine((value, context) => {
  if ((value.outcome === "published") !== (value.publishedEvent !== null)) {
    context.addIssue({ code: "custom", path: ["publishedEvent"], message: "only a published reminder has an event" });
  }
});
export type CompanyBoardReminderCommitRequestV11 =
  z.infer<typeof CompanyBoardReminderCommitRequestV11Schema>;

export interface CompanyBoardControllerHandlersV11 extends CompanyBoardControllerHandlers {
  reminders11(cursorValue: string | null): Promise<CompanyBoardReminderWorkPageV11>;
  reminder11(input: CompanyBoardReminderCommitRequestV11):
    Promise<z.infer<typeof CompanyBoardReminderCommitResponseSchema>>;
}

/** Coherent negotiated 1.1 board mechanics. Frozen /1 schemas and bytes above stay unchanged. */
export const COMPANY_BOARD_PRIORITIES_V11 = ["low", "normal", "high", "urgent"] as const;
export const COMPANY_BOARD_LIMITS_V11 = Object.freeze({
  checklistItems: 50,
  checklistTextCharacters: 240,
  attachments: 20,
  searchQueryCharacters: 160,
  searchPageCards: 50,
  activityPageEvents: 100,
  notificationPageItems: 100,
} as const);

export const CompanyBoardPriorityV11Schema = z.enum(COMPANY_BOARD_PRIORITIES_V11);
export type CompanyBoardPriorityV11 = z.infer<typeof CompanyBoardPriorityV11Schema>;

const checklistTextV11 = z.string().min(1).check(utf16Max(COMPANY_BOARD_LIMITS_V11.checklistTextCharacters));
const checklistOrderV11 = z.number().int().min(0).max(COMPANY_BOARD_LIMITS_V11.checklistItems - 1);

export const CompanyBoardChecklistItemV11Schema = z.object({
  itemId: uuid,
  text: checklistTextV11,
  done: z.boolean(),
  order: checklistOrderV11,
  completedBy: CompanyBoardActorSchema.nullable(),
  completedAt: utcTimestamp.nullable(),
}).strict().superRefine((value, context) => {
  if (value.done !== (value.completedBy !== null && value.completedAt !== null)) {
    context.addIssue({
      code: "custom",
      path: ["done"],
      message: "a completed checklist item records both completion actor and time",
    });
  }
});
export type CompanyBoardChecklistItemV11 = z.infer<typeof CompanyBoardChecklistItemV11Schema>;

export const CompanyBoardChecklistV11Schema = z.array(CompanyBoardChecklistItemV11Schema)
  .max(COMPANY_BOARD_LIMITS_V11.checklistItems)
  .superRefine((items, context) => {
    if (new Set(items.map(item => item.itemId)).size !== items.length) {
      context.addIssue({ code: "custom", message: "checklist item ids must be unique" });
    }
    items.forEach((item, index) => {
      if (item.order !== index) {
        context.addIssue({
          code: "custom",
          path: [index, "order"],
          message: "checklist order must be zero-based and contiguous",
        });
      }
    });
  });
export type CompanyBoardChecklistV11 = z.infer<typeof CompanyBoardChecklistV11Schema>;

export const CompanyBoardChecklistDraftItemV11Schema = z.object({
  itemId: uuid,
  text: checklistTextV11,
  order: checklistOrderV11,
}).strict();

export const CompanyBoardAttachmentV11Schema = z.object({
  attachmentId: uuid,
  file: CompanyAIFileRefSchema,
  addedBy: CompanyBoardActorSchema,
  addedAt: utcTimestamp,
}).strict();
export type CompanyBoardAttachmentV11 = z.infer<typeof CompanyBoardAttachmentV11Schema>;

export const CompanyBoardCardV11Schema = CompanyBoardCardSchema.safeExtend({
  priority: CompanyBoardPriorityV11Schema,
  checklist: CompanyBoardChecklistV11Schema,
  attachments: z.array(CompanyBoardAttachmentV11Schema).max(COMPANY_BOARD_LIMITS_V11.attachments),
  extensionProvenance: z.object({
    priority: CompanyBoardFieldProvenanceSchema,
    checklist: CompanyBoardFieldProvenanceSchema,
    attachments: CompanyBoardFieldProvenanceSchema,
  }).strict(),
}).superRefine((value, context) => {
  if (new Set(value.attachments.map(attachment => attachment.attachmentId)).size !== value.attachments.length) {
    context.addIssue({ code: "custom", path: ["attachments"], message: "attachment ids must be unique" });
  }
  const fileKeys = value.attachments.map(attachment =>
    `${attachment.file.v}:${attachment.file.file_id}:${attachment.file.revision}`);
  if (new Set(fileKeys).size !== fileKeys.length) {
    context.addIssue({ code: "custom", path: ["attachments"], message: "a protected file revision is attached once" });
  }
});
export type CompanyBoardCardV11 = z.infer<typeof CompanyBoardCardV11Schema>;

export const CompanyBoardListRequestV11Schema = CompanyBoardListRequestSchema.safeExtend({
  priority: CompanyBoardPriorityV11Schema.nullable(),
  limit: z.number().int().min(1).max(COMPANY_BOARD_LIMITS.pageCards),
});
export type CompanyBoardListRequestV11 = z.infer<typeof CompanyBoardListRequestV11Schema>;

export const CompanyBoardPageV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  board: CompanyBoardViewSchema,
  cards: z.array(CompanyBoardCardV11Schema).max(COMPANY_BOARD_LIMITS.pageCards),
  nextCursor: cursor.nullable(),
}).strict().superRefine((value, context) => {
  if (new Set(value.cards.map(card => card.cardId)).size !== value.cards.length) {
    context.addIssue({ code: "custom", path: ["cards"], message: "card ids must be unique after permission filtering" });
  }
});
export type CompanyBoardPageV11 = z.infer<typeof CompanyBoardPageV11Schema>;

export const COMPANY_BOARD_SEARCH_FIELDS_V11 = ["title", "description", "checklist_text"] as const;
export const CompanyBoardSearchFieldV11Schema = z.enum(COMPANY_BOARD_SEARCH_FIELDS_V11);

export const CompanyBoardSearchRequestV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  query: z.string().min(1).check(utf16Max(COMPANY_BOARD_LIMITS_V11.searchQueryCharacters)),
  cursor: cursor.nullable(),
  limit: z.number().int().min(1).max(COMPANY_BOARD_LIMITS_V11.searchPageCards),
  fields: z.tuple([
    z.literal("title"),
    z.literal("description"),
    z.literal("checklist_text"),
  ]),
  projectId: uuid.nullable(),
  ownerMemberRef: memberRef.nullable(),
  due: z.enum(["all", "due_soon", "overdue", "no_due"]),
  priority: CompanyBoardPriorityV11Schema.nullable(),
  includeArchived: z.boolean(),
}).strict();
export type CompanyBoardSearchRequestV11 = z.infer<typeof CompanyBoardSearchRequestV11Schema>;

export const CompanyBoardSearchResultV11Schema = z.object({
  cardId: uuid,
  displayKey: cardKey,
  revision: generation,
  title,
  description: description.nullable(),
  status: CompanyBoardColumnSchema,
  priority: CompanyBoardPriorityV11Schema,
  checklistProgress: z.object({
    done: z.number().int().min(0).max(COMPANY_BOARD_LIMITS_V11.checklistItems),
    total: z.number().int().min(0).max(COMPANY_BOARD_LIMITS_V11.checklistItems),
  }).strict().refine(value => value.done <= value.total, "completed checklist count cannot exceed total"),
  owners: z.array(memberRef).max(COMPANY_BOARD_LIMITS.owners),
  primaryOwner: memberRef.nullable(),
  due: CompanyBoardDueSchema.nullable(),
  archived: z.boolean(),
  matchedFields: z.array(CompanyBoardSearchFieldV11Schema).min(1).max(COMPANY_BOARD_SEARCH_FIELDS_V11.length),
}).strict().superRefine((value, context) => {
  if (new Set(value.matchedFields).size !== value.matchedFields.length) {
    context.addIssue({ code: "custom", path: ["matchedFields"], message: "matched fields must be unique" });
  }
});

export const CompanyBoardSearchPageV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  board: CompanyBoardViewSchema,
  results: z.array(CompanyBoardSearchResultV11Schema).max(COMPANY_BOARD_LIMITS_V11.searchPageCards),
  nextCursor: cursor.nullable(),
}).strict().superRefine((value, context) => {
  if (new Set(value.results.map(result => result.cardId)).size !== value.results.length) {
    context.addIssue({ code: "custom", path: ["results"], message: "search result card ids must be unique" });
  }
});
export type CompanyBoardSearchPageV11 = z.infer<typeof CompanyBoardSearchPageV11Schema>;

const checklistDraftV11 = z.array(CompanyBoardChecklistDraftItemV11Schema)
  .max(COMPANY_BOARD_LIMITS_V11.checklistItems)
  .superRefine((items, context) => {
    if (new Set(items.map(item => item.itemId)).size !== items.length) {
      context.addIssue({ code: "custom", message: "checklist item ids must be unique" });
    }
    items.forEach((item, index) => {
      if (item.order !== index) {
        context.addIssue({ code: "custom", path: [index, "order"], message: "draft order must be contiguous" });
      }
    });
  });

export const CompanyBoardPatchV11Schema = CompanyBoardPatchSchema.safeExtend({
  priority: CompanyBoardPriorityV11Schema.optional(),
});

export const CompanyBoardChecklistMutationV11Schema = z.discriminatedUnion("action", [
  z.object({ action: z.literal("add"), item: CompanyBoardChecklistDraftItemV11Schema }).strict(),
  z.object({
    action: z.literal("update"),
    itemId: uuid,
    patch: z.object({
      text: checklistTextV11.optional(),
      done: z.boolean().optional(),
      order: checklistOrderV11.optional(),
    }).strict().refine(value => Object.keys(value).length > 0, "checklist patch must change a field"),
  }).strict(),
  z.object({ action: z.literal("remove"), itemId: uuid }).strict(),
]);

export const CompanyBoardAttachmentMutationV11Schema = z.discriminatedUnion("action", [
  z.object({ action: z.literal("add"), file: CompanyAIFileRefSchema }).strict(),
  z.object({ action: z.literal("remove"), attachmentId: uuid }).strict(),
]);

const commandBaseV11 = { schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION), requestId: uuid };
export const CompanyBoardCommandV11Schema = z.discriminatedUnion("operation", [
  z.object({
    ...commandBaseV11,
    operation: z.literal("create"),
    cardId: uuid,
    title,
    description: description.nullable().optional(),
    projectId: uuid.nullable().optional(),
    priority: CompanyBoardPriorityV11Schema.optional(),
    checklist: checklistDraftV11.optional(),
  }).strict(),
  z.object({
    ...commandBaseV11,
    operation: z.literal("patch"),
    cardId: uuid,
    expectedCardRevision: generation,
    patch: CompanyBoardPatchV11Schema,
  }).strict(),
  z.object({
    ...commandBaseV11,
    operation: z.literal("checklist"),
    cardId: uuid,
    expectedCardRevision: generation,
    mutation: CompanyBoardChecklistMutationV11Schema,
  }).strict(),
  z.object({
    ...commandBaseV11,
    operation: z.literal("attachment"),
    cardId: uuid,
    expectedCardRevision: generation,
    mutation: CompanyBoardAttachmentMutationV11Schema,
  }).strict(),
  z.object({
    ...commandBaseV11,
    operation: z.literal("accept"),
    cardId: uuid,
    expectedCardRevision: generation,
    status: z.enum(["to_do", "in_progress", "blocked"]),
  }).strict(),
  z.object({
    ...commandBaseV11,
    operation: z.literal("archive"),
    cardId: uuid,
    expectedCardRevision: generation,
    archived: z.boolean(),
  }).strict(),
  z.object({
    ...commandBaseV11,
    operation: z.literal("undo"),
    cardId: uuid,
    expectedCardRevision: generation,
    targetEventId: uuid,
  }).strict(),
]);
export type CompanyBoardCommandV11 = z.infer<typeof CompanyBoardCommandV11Schema>;

export const CompanyBoardCommandResultV11Schema = z.discriminatedUnion("state", [
  z.object({
    schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
    state: z.literal("applied"),
    duplicate: z.boolean(),
    eventId: uuid,
    card: CompanyBoardCardV11Schema,
  }).strict(),
  z.object({
    schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
    state: z.literal("conflict"),
    reason: z.literal("stale_card_revision"),
    cardId: uuid,
    expectedCardRevision: generation,
    currentCardRevision: generation,
    currentCard: CompanyBoardCardV11Schema,
  }).strict(),
]).superRefine((value, context) => {
  if (value.state === "conflict"
    && (value.expectedCardRevision === value.currentCardRevision
      || value.currentCard.revision !== value.currentCardRevision
      || value.currentCard.cardId !== value.cardId)) {
    context.addIssue({
      code: "custom",
      path: ["currentCardRevision"],
      message: "a stale conflict carries the distinct current card revision and projection",
    });
  }
});
export type CompanyBoardCommandResultV11 = z.infer<typeof CompanyBoardCommandResultV11Schema>;

export const CompanyBoardEvidenceProposalV11Schema = CompanyBoardEvidenceProposalSchema.safeExtend({
  priority: CompanyBoardPriorityV11Schema.optional(),
  checklist: checklistDraftV11.optional(),
});
export const CompanyBoardEvidenceRequestV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  operation: z.literal("propose"),
  requestId: uuid,
  companyId: uuid,
  channelId: uuid,
  eventId,
  actionDigest: sha256,
  cardId: uuid.nullable(),
  expectedCardRevision: generation.nullable(),
  proposal: CompanyBoardEvidenceProposalV11Schema,
}).strict();

export const CompanyBoardFieldValueV11Schema = z.discriminatedUnion("field", [
  z.object({ field: z.literal("title"), value: title }).strict(),
  z.object({ field: z.literal("description"), value: description.nullable() }).strict(),
  z.object({
    field: z.literal("owners"),
    owners: z.array(memberRef).max(COMPANY_BOARD_LIMITS.owners),
    primaryOwner: memberRef.nullable(),
    participants: z.array(memberRef).max(COMPANY_BOARD_LIMITS.participants),
  }).strict(),
  z.object({ field: z.literal("due"), value: CompanyBoardDueSchema.nullable() }).strict(),
  z.object({ field: z.literal("status"), value: CompanyBoardColumnSchema }).strict(),
  z.object({ field: z.literal("project_tag"), value: uuid.nullable() }).strict(),
  z.object({ field: z.literal("archived"), value: z.boolean() }).strict(),
  z.object({ field: z.literal("priority"), value: CompanyBoardPriorityV11Schema }).strict(),
  z.object({ field: z.literal("checklist"), value: CompanyBoardChecklistV11Schema }).strict(),
  z.object({
    field: z.literal("attachments"),
    value: z.array(CompanyBoardAttachmentV11Schema).max(COMPANY_BOARD_LIMITS_V11.attachments),
  }).strict(),
]);
export type CompanyBoardFieldValueV11 = z.infer<typeof CompanyBoardFieldValueV11Schema>;

export const CompanyBoardFieldChangeV11Schema = z.object({
  field: z.enum([
    "title",
    "description",
    "owners",
    "due",
    "status",
    "project_tag",
    "archived",
    "priority",
    "checklist",
    "attachments",
  ]),
  before: CompanyBoardFieldValueV11Schema.nullable(),
  after: CompanyBoardFieldValueV11Schema.nullable(),
  provenance: CompanyBoardFieldProvenanceSchema,
}).strict().superRefine((value, context) => {
  if ((value.before !== null && value.before.field !== value.field)
    || (value.after !== null && value.after.field !== value.field)) {
    context.addIssue({ code: "custom", path: ["field"], message: "change values must match their field" });
  }
});

export const CompanyBoardUndoAvailabilityV11Schema = z.discriminatedUnion("state", [
  z.object({
    state: z.literal("available"),
    targetEventId: uuid,
    expectedCardRevision: generation,
  }).strict(),
  z.object({
    state: z.literal("unavailable"),
    reason: z.enum([
      "already_compensated",
      "superseded",
      "not_reversible",
      "not_authorized",
      "card_archived",
    ]),
  }).strict(),
]);

export const CompanyBoardActivityEventV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  eventId: uuid,
  companyId: uuid,
  boardId: uuid,
  cardId: uuid,
  cardRevision: generation,
  requestId: uuid,
  operation: z.enum(["create", "patch", "checklist", "attachment", "accept", "archive", "undo", "derive", "remind"]),
  origin: CompanyBoardOriginSchema,
  actor: CompanyBoardActorSchema,
  sourceCitations: z.array(CompanyBoardProvenanceRefSchema).min(1).max(COMPANY_BOARD_LIMITS.citations),
  changes: z.array(CompanyBoardFieldChangeV11Schema).min(1).max(12),
  compensatesEventId: uuid.nullable(),
  completionAuthority: CompanyBoardCompletionAuthoritySchema.nullable(),
  undo: CompanyBoardUndoAvailabilityV11Schema,
  at: utcTimestamp,
}).strict().superRefine((value, context) => {
  if (value.origin !== value.actor.kind) {
    context.addIssue({ code: "custom", path: ["origin"], message: "activity origin must match its actor" });
  }
  if ((value.operation === "undo") !== (value.compensatesEventId !== null)) {
    context.addIssue({ code: "custom", path: ["compensatesEventId"], message: "undo compensates one exact event" });
  }
  if (value.undo.state === "available" && value.undo.targetEventId !== value.eventId) {
    context.addIssue({ code: "custom", path: ["undo", "targetEventId"], message: "undo targets this event" });
  }
  const marksDone = value.changes.some(change => change.field === "status"
    && change.after?.field === "status" && change.after.value === "done");
  if (marksDone !== (value.completionAuthority !== null)) {
    context.addIssue({
      code: "custom",
      path: ["completionAuthority"],
      message: "Done requires an assignee or owner/admin human signal",
    });
  }
});
export type CompanyBoardActivityEventV11 = z.infer<typeof CompanyBoardActivityEventV11Schema>;

export const CompanyBoardActivityRequestV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  cardId: uuid,
  cursor: cursor.nullable(),
  limit: z.number().int().min(1).max(COMPANY_BOARD_LIMITS_V11.activityPageEvents),
}).strict();

export const CompanyBoardActivityPageV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  cardId: uuid,
  events: z.array(CompanyBoardActivityEventV11Schema).max(COMPANY_BOARD_LIMITS_V11.activityPageEvents),
  nextCursor: cursor.nullable(),
}).strict().superRefine((value, context) => {
  if (new Set(value.events.map(event => event.eventId)).size !== value.events.length) {
    context.addIssue({ code: "custom", path: ["events"], message: "activity event ids must be unique" });
  }
  if (value.events.some(event => event.cardId !== value.cardId)) {
    context.addIssue({ code: "custom", path: ["events"], message: "activity page contains one card only" });
  }
});
export type CompanyBoardActivityPageV11 = z.infer<typeof CompanyBoardActivityPageV11Schema>;

export const CompanyBoardNotificationTriggerV11Schema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("assignment"), ownerMemberRef: memberRef }).strict(),
  z.object({
    kind: z.literal("mention"),
    surface: z.enum(["title", "description", "checklist", "comment"]),
  }).strict(),
  z.object({
    kind: z.literal("material_change"),
    fields: z.array(z.enum(["due", "status", "owner"])).min(1).max(3),
  }).strict().superRefine((value, context) => {
    if (new Set(value.fields).size !== value.fields.length) {
      context.addIssue({ code: "custom", path: ["fields"], message: "material fields must be unique" });
    }
  }),
]);

export const CompanyBoardNotificationWorkItemV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  occurrenceId: uuid,
  companyId: uuid,
  boardId: uuid,
  cardId: uuid,
  cardRevision: generation,
  eventId: uuid,
  recipient: CompanyBoardReminderRecipientV11Schema,
  trigger: CompanyBoardNotificationTriggerV11Schema,
  sourceCitations: z.array(CompanyBoardProvenanceRefSchema).min(1).max(COMPANY_BOARD_LIMITS.citations),
  target: z.object({ kind: z.literal("board_attention"), memberRef }).strict(),
  assignmentEpoch: generation,
  validUntil: utcTimestamp,
  claim: CompanyBoardReminderClaimV11Schema,
}).strict().superRefine((value, context) => {
  if (value.target.memberRef !== value.recipient.memberRef) {
    context.addIssue({ code: "custom", path: ["target"], message: "notification targets its one recipient" });
  }
  if (value.trigger.kind === "assignment" && value.trigger.ownerMemberRef !== value.recipient.memberRef) {
    context.addIssue({ code: "custom", path: ["trigger"], message: "assignment notifies the assigned member" });
  }
});
export type CompanyBoardNotificationWorkItemV11 = z.infer<typeof CompanyBoardNotificationWorkItemV11Schema>;

export const CompanyBoardNotificationWorkPageV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  items: z.array(CompanyBoardNotificationWorkItemV11Schema).max(COMPANY_BOARD_LIMITS_V11.notificationPageItems),
  nextCursor: cursor.nullable(),
}).strict().superRefine((value, context) => {
  const keys = value.items.map(item => `${item.occurrenceId}:${item.recipient.memberRef}`);
  if (new Set(keys).size !== keys.length) {
    context.addIssue({ code: "custom", path: ["items"], message: "notification work is unique per occurrence and member" });
  }
});
export type CompanyBoardNotificationWorkPageV11 = z.infer<typeof CompanyBoardNotificationWorkPageV11Schema>;

export const CompanyBoardNotificationCommitRequestV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  occurrenceId: uuid,
  cardId: uuid,
  cardRevision: generation,
  eventId: uuid,
  recipientMemberRef: memberRef,
  claimGeneration: generation,
  claimHolderId: uuid,
  claimToken: leaseToken,
  outcome: z.enum(["published", "suppressed"]),
  publishedEvent: eventId.nullable(),
}).strict().superRefine((value, context) => {
  if ((value.outcome === "published") !== (value.publishedEvent !== null)) {
    context.addIssue({ code: "custom", path: ["publishedEvent"], message: "only a published notification has an event" });
  }
});
export type CompanyBoardNotificationCommitRequestV11 =
  z.infer<typeof CompanyBoardNotificationCommitRequestV11Schema>;

export const CompanyBoardNotificationCommitResponseV11Schema = z.object({
  schemaVersion: z.literal(COMPANY_BOARD_SCHEMA_VERSION),
  recorded: z.literal(true),
  occurrenceId: uuid,
  recipientMemberRef: memberRef,
}).strict();

export interface CompanyBoardNativeHandlersV11 extends CompanyBoardNativeHandlers {
  list11(companyId: string, input: CompanyBoardListRequestV11): Promise<CompanyBoardPageV11>;
  card11(companyId: string, cardId: string): Promise<CompanyBoardCardV11>;
  command11(companyId: string, input: CompanyBoardCommandV11): Promise<CompanyBoardCommandResultV11>;
  search11(companyId: string, input: CompanyBoardSearchRequestV11): Promise<CompanyBoardSearchPageV11>;
  activity11(companyId: string, input: z.infer<typeof CompanyBoardActivityRequestV11Schema>):
    Promise<CompanyBoardActivityPageV11>;
}

export interface CompanyBoardControllerHandlersV11Complete extends CompanyBoardControllerHandlersV11 {
  evidence11(input: z.infer<typeof CompanyBoardEvidenceRequestV11Schema>):
    Promise<z.infer<typeof CompanyBoardEvidenceResponseSchema>>;
  notifications11(cursorValue: string | null): Promise<CompanyBoardNotificationWorkPageV11>;
  notification11(input: CompanyBoardNotificationCommitRequestV11):
    Promise<z.infer<typeof CompanyBoardNotificationCommitResponseV11Schema>>;
}
