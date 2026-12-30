import { z } from "zod";
import { utf16Length, utf16Max, utf16Min } from "./utf16-string-bounds.ts";
import { CompanyAICitationSchema, CompanyAIFileRefSchema } from "./company-ai.js";
import { CompanyBoardColumnSchema, CompanyBoardDueSchema } from "./company-board.js";

/** Frozen by `spec/company-project-brain/v4`. */
export const COMPANY_PROJECT_BRAIN_PROFILE = "atum.company-project-brain/4" as const;
export const COMPANY_PROJECT_BRAIN_SCHEMA_VERSION = 4 as const;
export const COMPANY_PROJECT_BRAIN_WIRE_HEADER = "X-Atum-Company-Project-Brain" as const;
export const COMPANY_PROJECT_BRAIN_WIRE_VALUE = "4" as const;
export const COMPANY_PROJECT_BRAIN_BOARD_PIN = "d66554aea988a777e0b2aafae0485937a656949ed0c2a402cb7fa7fd6704ced4" as const;
export const COMPANY_PROJECT_BRAIN_LIMITS = Object.freeze({
  tasks: 100, suggestedTasks: 40, decisions: 20, openQuestions: 20, fileNotes: 10,
  corrections: 100, excerptCharacters: 500, sources: 100,
} as const);

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const generation = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const counter = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const sha256 = z.string().regex(/^[0-9a-f]{64}$/u);
const eventId = z.string().check(utf16Min(2)).check(utf16Max(512)).regex(/^[$][!-~]+$/u);
const roomId = z.string().check(utf16Min(4)).check(utf16Max(512)).regex(/^![!-9;-~]{1,255}:[!-~]{1,255}$/u);
const memberRef = z.string().check(utf16Length(43)).regex(/^[A-Za-z0-9_-]+$/u);
const leaseToken = z.string().check(utf16Min(32)).check(utf16Max(512)).regex(/^[A-Za-z0-9_-]+$/u);
const cursor = z.string().min(1).check(utf16Max(512)).regex(/^[A-Za-z0-9_-]+$/u);
const utcTimestamp = z.string()
  .regex(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z$/u)
  .refine(value => Number.isFinite(Date.parse(value)), "timestamp must be valid UTC RFC3339");

export const CompanyProjectBrainTaskRefSchema = z.object({
  cardId: uuid, cardRevision: generation, title: z.string().min(1).check(utf16Max(160)),
  status: CompanyBoardColumnSchema, accepted: z.boolean(), primaryOwner: memberRef.nullable(),
  due: CompanyBoardDueSchema.nullable(), sourceThreadEventId: eventId.nullable(),
}).strict().superRefine((value, context) => {
  if (value.accepted !== (value.status !== "suggested")) {
    context.addIssue({ code: "custom", path: ["accepted"], message: "Suggested task references remain proposals" });
  }
});
export type CompanyProjectBrainTaskRef = z.infer<typeof CompanyProjectBrainTaskRefSchema>;

export const CompanyProjectBrainEvidenceItemSchema = z.object({
  itemId: sha256, excerpt: z.string().min(1).check(utf16Max(COMPANY_PROJECT_BRAIN_LIMITS.excerptCharacters)),
  citation: CompanyAICitationSchema, assertion: z.enum(["source", "correction"]),
}).strict();
export type CompanyProjectBrainEvidenceItem = z.infer<typeof CompanyProjectBrainEvidenceItemSchema>;

export const CompanyProjectBrainGoalSchema = z.object({
  displayName: z.string().min(1).check(utf16Max(120)), text: z.string().min(1).check(utf16Max(500)).nullable(),
  citation: CompanyAICitationSchema.nullable(),
}).strict().superRefine((value, context) => {
  if ((value.text !== null) !== (value.citation !== null)) {
    context.addIssue({ code: "custom", path: ["citation"], message: "goal text requires exact evidence" });
  }
});

export const CompanyProjectBrainCorrectionSchema = z.object({
  correctionId: uuid, createdVersion: generation, targetKind: z.enum(["decision", "open_question"]),
  targetItemId: sha256, text: z.string().min(1).check(utf16Max(500)), authorMemberRef: memberRef,
  createdAt: utcTimestamp, carried: z.boolean(),
}).strict();

export const CompanyProjectBrainFreshnessSchema = z.object({
  sourceAsOf: utcTimestamp, boardAsOf: utcTimestamp, boardRevision: generation,
  cardRevisionDigest: sha256, evidenceDigest: sha256,
}).strict();

export const CompanyProjectBrainCoverageSchema = z.discriminatedUnion("state", [
  z.object({
    state: z.enum(["live", "partial"]), sourceAsOf: utcTimestamp, boardAsOf: utcTimestamp,
    lastCheckedAt: utcTimestamp, gaps: z.array(z.enum([
      "history_gap", "source_stale", "publication_revoked", "unsupported_format",
      "board_stale", "hidden_task", "reader_unavailable",
    ])).max(10),
  }).strict(),
  z.object({
    state: z.enum(["empty", "pending", "stale", "paused", "attention"]),
    sourceAsOf: utcTimestamp.nullable(), boardAsOf: utcTimestamp.nullable(),
    lastCheckedAt: utcTimestamp.nullable(), gaps: z.array(z.enum([
      "history_gap", "source_stale", "publication_revoked", "unsupported_format",
      "board_stale", "hidden_task", "reader_unavailable",
    ])).max(10),
  }).strict(),
]);

export const CompanyProjectBrainBriefV4Schema = z.object({
  version: generation, asOf: utcTimestamp, freshness: CompanyProjectBrainFreshnessSchema,
  goal: CompanyProjectBrainGoalSchema,
  tasks: z.object({
    accepted: z.array(CompanyProjectBrainTaskRefSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.tasks),
    suggested: z.array(CompanyProjectBrainTaskRefSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.suggestedTasks),
    overdueAcceptedCount: counter,
  }).strict(),
  decisions: z.array(CompanyProjectBrainEvidenceItemSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.decisions),
  openQuestions: z.array(CompanyProjectBrainEvidenceItemSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.openQuestions),
  fileNotes: z.array(CompanyProjectBrainEvidenceItemSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.fileNotes),
  corrections: z.array(CompanyProjectBrainCorrectionSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.corrections),
}).strict().superRefine((value, context) => {
  if (value.tasks.accepted.some(task => !task.accepted || task.status === "suggested")
    || value.tasks.suggested.some(task => task.accepted || task.status !== "suggested")) {
    context.addIssue({ code: "custom", path: ["tasks"], message: "accepted and Suggested task projections are disjoint" });
  }
  if (value.tasks.overdueAcceptedCount > value.tasks.accepted.length) {
    context.addIssue({ code: "custom", path: ["tasks", "overdueAcceptedCount"], message: "Suggested tasks never enter overdue totals" });
  }
  const ids = [...value.tasks.accepted, ...value.tasks.suggested].map(task => task.cardId);
  if (new Set(ids).size !== ids.length) {
    context.addIssue({ code: "custom", path: ["tasks"], message: "a card appears once in a brief" });
  }
});
export type CompanyProjectBrainBriefV4 = z.infer<typeof CompanyProjectBrainBriefV4Schema>;

const documentBase = {
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), companyId: uuid, projectId: uuid,
  authorityGeneration: generation, sourceGeneration: counter, publicationGeneration: counter,
  boardRevision: generation, projectionRevision: generation,
};
export const CompanyProjectBrainV4Schema = z.union([
  z.object({ ...documentBase, coverage: CompanyProjectBrainCoverageSchema, brief: CompanyProjectBrainBriefV4Schema }).strict()
    .superRefine((value, context) => {
      if (value.coverage.state !== "live" && value.coverage.state !== "partial") {
        context.addIssue({ code: "custom", path: ["brief"], message: "only current coverage carries summary content" });
      }
      if (value.brief.freshness.boardRevision !== value.boardRevision) {
        context.addIssue({ code: "custom", path: ["brief", "freshness", "boardRevision"], message: "brief must name its board revision" });
      }
    }),
  z.object({ ...documentBase, coverage: CompanyProjectBrainCoverageSchema }).strict()
    .superRefine((value, context) => {
      if (value.coverage.state === "live" || value.coverage.state === "partial") {
        context.addIssue({ code: "custom", path: ["coverage"], message: "current coverage requires a brief" });
      }
    }),
]);
export type CompanyProjectBrainV4 = z.infer<typeof CompanyProjectBrainV4Schema>;

export const CompanyProjectBrainCorrectionRequestV4Schema = z.object({
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), requestId: uuid,
  expectedBriefVersion: generation, expectedBoardRevision: generation, expectedSourceGeneration: generation,
  targetKind: z.enum(["decision", "open_question"]), targetItemId: sha256,
  text: z.string().min(1).check(utf16Max(500)),
}).strict();
export type CompanyProjectBrainCorrectionRequestV4 = z.infer<typeof CompanyProjectBrainCorrectionRequestV4Schema>;

export const CompanyProjectBrainSourceSchema = z.discriminatedUnion("kind", [
  z.object({
    kind: z.literal("channel"), sourceId: uuid, channelId: uuid,
    sourceEpoch: generation, publicationGeneration: generation,
  }).strict(),
  z.object({
    kind: z.literal("company_file"), sourceId: uuid, channelId: uuid,
    sourceEpoch: generation, publicationGeneration: generation, file: CompanyAIFileRefSchema,
  }).strict(),
]);

export const CompanyProjectBrainWorkItemV4Schema = z.object({
  companyId: uuid, projectId: uuid, authorityGeneration: generation, sourceGeneration: generation,
  publicationGeneration: generation, boardRevision: generation, projectionRevision: generation,
  assignmentEpoch: generation, executorId: uuid,
  sources: z.array(CompanyProjectBrainSourceSchema).min(1).max(2),
}).strict();
export const CompanyProjectBrainWorkPageV4Schema = z.object({
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION),
  items: z.array(CompanyProjectBrainWorkItemV4Schema).max(100), nextCursor: cursor.nullable(),
}).strict();

const receiptBase = {
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), operation: z.literal("commit_receipt"),
  companyId: uuid, projectId: uuid, sourceId: uuid, authorityGeneration: generation,
  sourceGeneration: generation, publicationGeneration: generation, sourceEpoch: generation,
  assignmentEpoch: generation, holderId: uuid, leaseToken, observedAt: utcTimestamp,
  checkpointValidUntil: utcTimestamp,
};
export const CompanyProjectBrainReceiptV4Schema = z.discriminatedUnion("kind", [
  z.object({
    ...receiptBase, kind: z.literal("channel"), roomId, throughEventId: eventId,
    policyWitness: sha256, observedStreamPosition: counter, factsStreamPosition: counter,
  }).strict().refine(value => value.factsStreamPosition >= value.observedStreamPosition,
  "channel receipt facts must be caught up"),
  z.object({
    ...receiptBase, kind: z.literal("company_file"), file: CompanyAIFileRefSchema,
    observedStreamPosition: z.null(), factsStreamPosition: z.null(),
  }).strict(),
]);
export const CompanyProjectBrainReceiptResponseV4Schema = z.object({
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), recorded: z.literal(true),
  sourceId: uuid, sourceEpoch: generation, publicationGeneration: generation, observedAt: utcTimestamp,
}).strict();

export const CompanyProjectBrainSummaryCommitV4Schema = z.object({
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), operation: z.literal("commit_summary"),
  companyId: uuid, projectId: uuid, authorityGeneration: generation, sourceGeneration: generation,
  publicationGeneration: generation, boardRevision: generation, projectionRevision: generation,
  assignmentEpoch: generation, holderId: uuid, leaseToken,
  cardRevisionDigest: sha256, evidenceDigest: sha256, observedAt: utcTimestamp,
  goal: CompanyProjectBrainGoalSchema,
  acceptedTasks: z.array(CompanyProjectBrainTaskRefSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.tasks),
  suggestedTasks: z.array(CompanyProjectBrainTaskRefSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.suggestedTasks),
  decisions: z.array(CompanyProjectBrainEvidenceItemSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.decisions),
  openQuestions: z.array(CompanyProjectBrainEvidenceItemSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.openQuestions),
  fileNotes: z.array(CompanyProjectBrainEvidenceItemSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.fileNotes),
  gaps: z.array(z.string().min(1).check(utf16Max(64))).max(10),
}).strict().superRefine((value, context) => {
  if (value.acceptedTasks.some(task => !task.accepted || task.status === "suggested")
    || value.suggestedTasks.some(task => task.accepted || task.status !== "suggested")) {
    context.addIssue({ code: "custom", path: ["acceptedTasks"], message: "summary task authority comes only from board state" });
  }
});
export type CompanyProjectBrainSummaryCommitV4 = z.infer<typeof CompanyProjectBrainSummaryCommitV4Schema>;
export const CompanyProjectBrainSummaryCommitResponseV4Schema = z.object({
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), accepted: z.literal(true),
  briefVersion: generation, boardRevision: generation, projectionRevision: generation,
  cardRevisionDigest: sha256, evidenceDigest: sha256, asOf: utcTimestamp,
}).strict();

export interface CompanyProjectBrainNativeHandlersV4 {
  read(companyId: string, projectId: string): Promise<CompanyProjectBrainV4>;
  correct(companyId: string, projectId: string, input: CompanyProjectBrainCorrectionRequestV4): Promise<CompanyProjectBrainV4>;
  openTask(companyId: string, projectId: string, cardId: string): Promise<CompanyProjectBrainTaskRef>;
}

export interface CompanyProjectBrainControllerHandlersV4 {
  work(cursorValue: string | null): Promise<z.infer<typeof CompanyProjectBrainWorkPageV4Schema>>;
  receipt(executorId: string, input: z.infer<typeof CompanyProjectBrainReceiptV4Schema>): Promise<z.infer<typeof CompanyProjectBrainReceiptResponseV4Schema>>;
  summary(executorId: string, input: CompanyProjectBrainSummaryCommitV4): Promise<z.infer<typeof CompanyProjectBrainSummaryCommitResponseV4Schema>>;
}

/** Additive 4.1 controller facts. Frozen v4 schemas above stay byte-identical. */
export const COMPANY_PROJECT_BRAIN_PROFILE_V41 = "atum.company-project-brain/4.1" as const;
export const COMPANY_PROJECT_BRAIN_WIRE_VALUE_V41 = "4.1" as const;

const brainWorkBinding = {
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), companyId: uuid, projectId: uuid,
  authorityGeneration: generation, sourceGeneration: generation, publicationGeneration: generation,
  assignmentEpoch: generation, executorId: uuid,
};
export const CompanyProjectBrainSnapshotRequestV41Schema = z.object(brainWorkBinding).strict();
export type CompanyProjectBrainSnapshotRequestV41 = z.infer<typeof CompanyProjectBrainSnapshotRequestV41Schema>;

export const CompanyProjectBrainSnapshotResponseV41Schema = z.object({
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION),
  companyId: uuid, projectId: uuid, displayName: z.string().min(1).check(utf16Max(120)),
  boardRevision: generation, projectionRevision: generation, boardAsOf: utcTimestamp,
  overdueAcceptedCount: counter, cardRevisionDigest: sha256,
  acceptedTasks: z.array(CompanyProjectBrainTaskRefSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.tasks),
  suggestedTasks: z.array(CompanyProjectBrainTaskRefSchema).max(COMPANY_PROJECT_BRAIN_LIMITS.suggestedTasks),
}).strict().superRefine((value, context) => {
  if (value.acceptedTasks.some(task => !task.accepted || task.status === "suggested")
    || value.suggestedTasks.some(task => task.accepted || task.status !== "suggested")) {
    context.addIssue({ code: "custom", path: ["acceptedTasks"], message: "snapshot task authority comes only from board state" });
  }
  const ids = [...value.acceptedTasks, ...value.suggestedTasks].map(task => task.cardId);
  if (new Set(ids).size !== ids.length) {
    context.addIssue({ code: "custom", path: ["acceptedTasks"], message: "a card appears once in a snapshot" });
  }
});
export type CompanyProjectBrainSnapshotResponseV41 = z.infer<typeof CompanyProjectBrainSnapshotResponseV41Schema>;

export const CompanyProjectBrainCheckpointRequestV41Schema = z.object({
  ...brainWorkBinding, sourceId: uuid, sourceEpoch: generation,
}).strict();
export type CompanyProjectBrainCheckpointRequestV41 = z.infer<typeof CompanyProjectBrainCheckpointRequestV41Schema>;

const checkpointBase = {
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), companyId: uuid, projectId: uuid,
  sourceId: uuid, sourceEpoch: generation, publicationGeneration: generation,
};
export const CompanyProjectBrainCheckpointResponseV41Schema = z.union([
  z.object({
    ...checkpointBase, state: z.literal("caught_up"),
    observedStreamPosition: counter, factsStreamPosition: counter,
    checkpointValidUntil: utcTimestamp, observedAt: utcTimestamp,
  }).strict().refine(value => value.factsStreamPosition >= value.observedStreamPosition,
    "a caught-up checkpoint has facts at or after the observed position"),
  z.object({
    ...checkpointBase, state: z.literal("unavailable"),
    observedStreamPosition: z.null(), factsStreamPosition: z.null(),
    checkpointValidUntil: z.null(), observedAt: z.null(),
    reason: z.enum(["checkpoint_expired", "stream_positions_unavailable", "room_not_joined", "sync_gap"]),
  }).strict(),
]);
export type CompanyProjectBrainCheckpointResponseV41 =
  z.infer<typeof CompanyProjectBrainCheckpointResponseV41Schema>;

const serverOrigin = z.string().check(utf16Min(8)).check(utf16Max(2048)).regex(/^https:\/\/[^/?#]+$/u);
export const CompanyProjectBrainFileGrantRequestV41Schema = z.object({
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), companyId: uuid, projectId: uuid,
  sourceId: uuid, authorityGeneration: generation, sourceGeneration: generation,
  publicationGeneration: generation, sourceEpoch: generation, assignmentEpoch: generation,
  holderId: uuid, leaseToken, file: CompanyAIFileRefSchema,
}).strict();
export type CompanyProjectBrainFileGrantRequestV41 = z.infer<typeof CompanyProjectBrainFileGrantRequestV41Schema>;

export const CompanyProjectBrainFileGrantResponseV41Schema = z.object({
  schemaVersion: z.literal(COMPANY_PROJECT_BRAIN_SCHEMA_VERSION), state: z.literal("ready"),
  sourceId: uuid, file: CompanyAIFileRefSchema, serverUrl: serverOrigin,
  downloadGrant: z.object({
    token: z.string().regex(/^(?:[A-Za-z0-9_-]{32,512}|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})$/u),
    expiresAtMs: generation,
  }).strict(),
}).strict();
export type CompanyProjectBrainFileGrantResponseV41 =
  z.infer<typeof CompanyProjectBrainFileGrantResponseV41Schema>;

export interface CompanyProjectBrainControllerHandlersV41 extends CompanyProjectBrainControllerHandlersV4 {
  projectSnapshot(executorId: string, input: CompanyProjectBrainSnapshotRequestV41):
    Promise<CompanyProjectBrainSnapshotResponseV41>;
  sourceCheckpoint(executorId: string, input: CompanyProjectBrainCheckpointRequestV41):
    Promise<CompanyProjectBrainCheckpointResponseV41>;
  fileGrant(executorId: string, input: CompanyProjectBrainFileGrantRequestV41):
    Promise<CompanyProjectBrainFileGrantResponseV41>;
}
