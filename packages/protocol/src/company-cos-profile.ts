import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";
import { CompanyAIViewSchema } from "./company-ai.js";
import { CompanyPrivateCosPairSchema } from "./company-private-cos.js";

/** Card-first profile minor. Frozen /1 readers use the legacy endpoints. */
export const COMPANY_COS_PROFILE = "atum.company-cos-profile/1.1" as const;
export const CompanyCosDisplayNameSchema = z.string().trim().min(1).check(utf16Max(128)).regex(/^[^\p{Cc}]+$/u);
const uuid = z.string().uuid();
const revision = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const notes = z.string().check(utf16Max(16000));
const avatar = z.string().check(utf16Max(1024)).regex(/^mxc:\/\/[^/\s]+\/[^/\s]+$/u).nullable();
export const CompanyCosProfileFieldsSchema = z.object({
  displayName: CompanyCosDisplayNameSchema,
  role: z.literal("chief_of_staff"), handle: z.string().min(1).check(utf16Max(255)).nullable(),
  profileRevision: revision, avatarMxc: avatar, notes,
}).strict();
export const CompanyAIProfileViewSchema = CompanyAIViewSchema.extend({
  canEditProfile: z.boolean(),
  agent: CompanyAIViewSchema.shape.agent.extend({ displayName: CompanyCosDisplayNameSchema }),
  ...CompanyCosProfileFieldsSchema.shape,
}).strict();
export const CompanyPrivateCosProfileViewSchema = CompanyCosProfileFieldsSchema.extend({
  schemaVersion: z.literal(1), pair: CompanyPrivateCosPairSchema,
  nameInherited: z.boolean(), memberNotes: notes,
}).strict();
const writeBase = { schemaVersion: z.literal(1), requestId: uuid, expectedRevision: revision };
export const CompanyAIProfileWriteRequestSchema = z.object({
  ...writeBase, displayName: CompanyCosDisplayNameSchema.check(utf16Max(80)).optional(), notes: notes.optional(),
  avatarMxc: avatar.optional(),
}).strict().refine(v => v.displayName !== undefined || v.notes !== undefined || v.avatarMxc !== undefined,
  "at least one profile field is required");
export const CompanyPrivateCosProfileWriteRequestSchema = z.object({
  ...writeBase, membershipIncarnation: uuid,
  nameOverride: CompanyCosDisplayNameSchema.check(utf16Max(80)).nullable().optional(), memberNotes: notes.optional(),
}).strict().refine(v => v.nameOverride !== undefined || v.memberNotes !== undefined,
  "at least one profile field is required");
export const CompanyAIProfileWriteResponseSchema = CompanyAIProfileViewSchema;
export const CompanyPrivateCosProfileWriteResponseSchema = CompanyPrivateCosProfileViewSchema;
export type CompanyAIProfileWriteRequest = z.infer<typeof CompanyAIProfileWriteRequestSchema>;
export type CompanyPrivateCosProfileWriteRequest = z.infer<typeof CompanyPrivateCosProfileWriteRequestSchema>;
