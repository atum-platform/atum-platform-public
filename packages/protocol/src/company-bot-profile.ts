import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";

/** Canonical owner-managed company bot profile contract (`0648`). */
export const COMPANY_BOT_PROFILE = "atum.company-bot-profile/1" as const;
export const COMPANY_WORKSPACE_CREATE_112 = "atum.company-workspace/1.12" as const;

const uuid = z.string().regex(/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/u);
const revision = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const nonNegInt = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);

export const CompanyBotMxcSchema = z
  .string()
  .check(utf16Max(1024))
  .regex(/^mxc:\/\/[A-Za-z0-9._-]{1,253}(?::[0-9]{1,5})?\/[A-Za-z0-9_-]{1,255}$/u);

export const CompanyBotHandleSchema = z
  .string()
  .min(5)
  .max(32)
  .regex(/^[a-z][a-z0-9_]{0,27}_bot$/u);

export const CompanyBotHandleInputSchema = z
  .string()
  .min(5)
  .max(33)
  .regex(/^@?[A-Za-z][A-Za-z0-9_]{0,27}_[Bb][Oo][Tt]$/u);

export const CompanyBotDisplayNameReadSchema = z
  .string()
  .trim()
  .min(1)
  .check(utf16Max(128))
  .regex(/^[^\p{Cc}]+$/u);

export const CompanyBotDisplayNameWriteSchema = z
  .string()
  .trim()
  .min(1)
  .check(utf16Max(40))
  .regex(/^[^\p{Cc}]+$/u);

export const CompanyBotSkillRefSchema = z.object({
  name: z.string().min(1).check(utf16Max(200)),
  sha256: z.string().regex(/^[0-9a-f]{64}$/u),
}).strict();

export const CompanyBotReasoningSchema = z.union([
  z.null(),
  z.object({ enabled: z.literal(false), effort: z.null() }).strict(),
  z.object({
    enabled: z.literal(true),
    effort: z.enum(["minimal", "low", "medium", "high", "xhigh", "max"]),
  }).strict(),
]);

export const CompanyBotDefinitionSchema = z.object({
  schema_version: z.literal(1),
  soul: z.string().refine(v => Buffer.byteLength(v, "utf8") <= 65536, "soul exceeds 65536 bytes"),
  model_alias: z.enum(["openai/gpt-6-luna", "binh-minh", "nguyet-thuc", "nhat-thuc"]),
  reasoning: CompanyBotReasoningSchema,
  skills: z.array(CompanyBotSkillRefSchema).max(512),
}).strict();

const profileViewBase = {
  schemaVersion: z.literal(1),
  companyId: uuid,
  displayName: CompanyBotDisplayNameReadSchema,
  customDisplayName: CompanyBotDisplayNameReadSchema.nullable(),
  isNamed: z.boolean(),
  handle: CompanyBotHandleSchema.nullable(),
  handleState: z.enum(["assigned", "pending", "unset"]),
  avatarMxc: CompanyBotMxcSchema.nullable(),
  modelAlias: z.string().min(1).check(utf16Max(128)),
  profileRevision: revision,
  definitionRevision: revision,
  enabled: z.boolean(),
  agentState: z.enum(["not_provisioned", "preparing", "ready", "paused", "attention"]),
  agentUserId: z.string().min(4).check(utf16Max(512)).nullable(),
};

export const CompanyBotProfileOwnerViewSchema = z.object({
  ...profileViewBase,
  canEdit: z.literal(true),
  definition: CompanyBotDefinitionSchema,
}).strict();

export const CompanyBotProfileMemberViewSchema = z.object({
  ...profileViewBase,
  canEdit: z.literal(false),
}).strict();

export const CompanyBotProfileViewSchema = z.union([
  CompanyBotProfileOwnerViewSchema,
  CompanyBotProfileMemberViewSchema,
]);

export const CompanyBotProfileWriteRequestSchema = z.object({
  schemaVersion: z.literal(1),
  requestId: uuid,
  expectedProfileRevision: revision,
  expectedDefinitionRevision: revision.optional(),
  displayName: CompanyBotDisplayNameWriteSchema.optional(),
  avatarMxc: CompanyBotMxcSchema.nullable().optional(),
  definition: CompanyBotDefinitionSchema.optional(),
}).strict().refine(
  v => v.displayName !== undefined || v.avatarMxc !== undefined || v.definition !== undefined,
  "at least one profile field is required",
);

export const CompanyBotHandleWriteRequestSchema = z.object({
  schemaVersion: z.literal(1),
  requestId: uuid,
  handle: CompanyBotHandleInputSchema,
}).strict();

export const CompanyBotHandleWriteResponseSchema = z.object({
  schemaVersion: z.literal(1),
  handle: CompanyBotHandleSchema,
  state: z.enum(["assigned", "held_unassigned"]),
  principal: uuid.nullable(),
  generation: nonNegInt,
  previous: CompanyBotHandleSchema.nullable(),
  profileRevision: revision,
  replayed: z.boolean(),
}).strict();

export const CompanyBotHandleCheckResponseSchema = z.object({
  schemaVersion: z.literal(1),
  handle: z.string().min(1).max(32).nullable(),
  available: z.boolean(),
  code: z.enum(["alias_invalid", "alias_bot_suffix_required", "alias_reserved", "alias_unavailable"]).nullable(),
}).strict();

export const CompanyBotDefinitionReadRequestSchema = z.object({
  schemaVersion: z.literal(1),
  includeBody: z.boolean().optional(),
}).strict();

const definitionHeadBase = {
  schemaVersion: z.literal(1),
  companyId: uuid,
  companyName: z.string().trim().min(1).check(utf16Max(120)),
  displayName: CompanyBotDisplayNameReadSchema,
  profileRevision: revision,
  definitionRevision: revision,
  enabled: z.boolean(),
};

export const CompanyBotDefinitionHeadResponseSchema = z.object(definitionHeadBase).strict();

export const CompanyBotDefinitionBodyResponseSchema = z.object({
  ...definitionHeadBase,
  definition: CompanyBotDefinitionSchema,
}).strict();

export const CompanyBotDefinitionReadResponseSchema = z.union([
  CompanyBotDefinitionBodyResponseSchema,
  CompanyBotDefinitionHeadResponseSchema,
]);

export const CompanyBotReconcileRequestSchema = z.object({
  schemaVersion: z.literal(1),
  companyId: uuid,
}).strict();

export const CompanyBotReconcileResponseSchema = z.object({
  schemaVersion: z.literal(1),
  companyId: uuid,
  profileRevision: revision,
  reconciledProfileRevision: nonNegInt,
  applied: z.boolean(),
  targetsUpdated: z.number().int().min(0).max(10000),
  handle: CompanyBotHandleSchema.nullable(),
}).strict();

export const CompanyBotErrorResponseSchema = z.object({
  schemaVersion: z.literal(1),
  error: z.object({
    code: z.enum([
      "invalid", "denied", "not_found", "conflict", "revision_conflict",
      "name_reserved", "unavailable", "handle_unavailable", "handle_reserved",
      "rename_too_soon",
    ]),
    retryAfterSeconds: z.number().int().min(1).max(2678400).optional(),
  }).strict(),
}).strict();

/** Additive `atum.company-workspace/1.12` create-with-bot schemas. */
export const CompanyWorkspaceCreateBotInputSchema = z.object({
  displayName: CompanyBotDisplayNameWriteSchema.optional(),
  handle: CompanyBotHandleInputSchema.optional(),
  avatarMxc: CompanyBotMxcSchema.nullable().optional(),
}).strict();

export const CompanyWorkspaceCreate112RequestSchema = z.object({
  requestId: uuid,
  displayName: z.string().trim().min(1).check(utf16Max(120)).regex(/^[^\p{Cc}]+$/u),
  bot: CompanyWorkspaceCreateBotInputSchema.optional(),
}).strict();

export const CompanyWorkspaceCreateBotResultSchema = z.object({
  displayName: CompanyBotDisplayNameReadSchema,
  isNamed: z.boolean(),
  handle: CompanyBotHandleSchema.nullable(),
  handleStatus: z.enum(["pending", "unavailable", "unset"]),
  avatarMxc: CompanyBotMxcSchema.nullable(),
  profileRevision: revision,
}).strict();

export type CompanyBotDefinition = z.infer<typeof CompanyBotDefinitionSchema>;
export type CompanyBotProfileView = z.infer<typeof CompanyBotProfileViewSchema>;
export type CompanyBotProfileWriteRequest = z.infer<typeof CompanyBotProfileWriteRequestSchema>;
export type CompanyBotHandleWriteRequest = z.infer<typeof CompanyBotHandleWriteRequestSchema>;
export type CompanyBotHandleWriteResponse = z.infer<typeof CompanyBotHandleWriteResponseSchema>;
export type CompanyBotHandleCheckResponse = z.infer<typeof CompanyBotHandleCheckResponseSchema>;
export type CompanyBotDefinitionReadRequest = z.infer<typeof CompanyBotDefinitionReadRequestSchema>;
export type CompanyBotDefinitionHeadResponse = z.infer<typeof CompanyBotDefinitionHeadResponseSchema>;
export type CompanyBotDefinitionBodyResponse = z.infer<typeof CompanyBotDefinitionBodyResponseSchema>;
export type CompanyBotReconcileRequest = z.infer<typeof CompanyBotReconcileRequestSchema>;
export type CompanyBotReconcileResponse = z.infer<typeof CompanyBotReconcileResponseSchema>;
export type CompanyWorkspaceCreate112Request = z.infer<typeof CompanyWorkspaceCreate112RequestSchema>;
export type CompanyWorkspaceCreateBotResult = z.infer<typeof CompanyWorkspaceCreateBotResultSchema>;
