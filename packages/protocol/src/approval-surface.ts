import { z } from "zod";

import { canonicalJson, parseCanonicalFrame } from "./host-fs.js";
import { dateTimeSchema, sha256Schema, uuidSchema } from "./internal-schemas.js";

export const APPROVAL_SURFACE_PROFILE = "atum.approval-surface/1" as const;
export const APPROVAL_SURFACE_V2_PROFILE = "atum.approval-surface/2" as const;
const byteBoundedCommand = z.string().refine((value) => {
  const count = new TextEncoder().encode(value).length;
  return count >= 1 && count <= 65_536;
}, "command must contain 1..65536 UTF-8 bytes");
const scalarBoundedString = (minimum: number, maximum: number) => z.string().refine((value) => {
  const count = Array.from(value).length;
  return count >= minimum && count <= maximum;
}, `must contain ${minimum}..${maximum} Unicode scalar values`);
const safeDisplayName = scalarBoundedString(1, 80).refine(
  (value) => !/[\p{Cc}\p{Cf}\p{Cs}]/u.test(value) && value.trim().length > 0,
  "must not contain control, format, surrogate, or whitespace-only text",
);
const nonNilUuidSchema = uuidSchema.refine(
  (value) => value !== "00000000-0000-0000-0000-000000000000",
  "must not be the nil UUID",
);

export const ApprovalContextSourceSchema = z.object({
  source_app_id: uuidSchema,
  recorded_at: dateTimeSchema,
}).strict();

export const ApprovalContextSourceV2Schema = z.object({
  source_app_id: nonNilUuidSchema,
  recorded_at: dateTimeSchema,
  source_app_name: safeDisplayName.optional(),
}).strict();

export const LocalApprovalRequestSchema = z.object({
  profile: z.literal(APPROVAL_SURFACE_PROFILE),
  version: z.literal(1),
  job_id: scalarBoundedString(1, 256),
  summary: scalarBoundedString(0, 500),
  command: byteBoundedCommand,
  context_sources: z.array(ApprovalContextSourceSchema).max(16),
  locale: z.enum(["vi-VN", "en-US"]),
}).strict();

export const LocalApprovalRequestV2Schema = z.object({
  profile: z.literal(APPROVAL_SURFACE_V2_PROFILE),
  version: z.literal(1),
  job_id: scalarBoundedString(1, 256),
  summary: scalarBoundedString(0, 500),
  command: byteBoundedCommand,
  context_sources: z.array(ApprovalContextSourceV2Schema).max(16),
  locale: z.enum(["vi-VN", "en-US"]),
}).strict();

export const LocalApprovalResponseSchema = z.object({
  decision: z.enum(["approve_once", "deny"]),
  command_sha256: sha256Schema,
}).strict();

export const ApprovalPrimarySlotSchema = z.enum(["computed_effect", "command", "unverifiable"]);

export function approvalPrimarySlot(input: {
  command?: string | null;
  computed_effect?: { items?: readonly unknown[]; paths?: readonly unknown[] } | null;
  summary?: string | null;
}): z.infer<typeof ApprovalPrimarySlotSchema> {
  if ((input.computed_effect?.items?.length ?? 0) + (input.computed_effect?.paths?.length ?? 0) > 0) return "computed_effect";
  if (input.command) return "command";
  return "unverifiable";
}

export function serializeLocalApprovalRequest(value: unknown): string {
  return canonicalJson(LocalApprovalRequestSchema.parse(value));
}

export function parseLocalApprovalRequest(bytes: string | Uint8Array): z.infer<typeof LocalApprovalRequestSchema> {
  return LocalApprovalRequestSchema.parse(parseCanonicalFrame(bytes));
}

export function serializeLocalApprovalRequestV2(value: unknown): string {
  return canonicalJson(LocalApprovalRequestV2Schema.parse(value));
}

export function parseLocalApprovalRequestV2(bytes: string | Uint8Array): z.infer<typeof LocalApprovalRequestV2Schema> {
  return LocalApprovalRequestV2Schema.parse(parseCanonicalFrame(bytes));
}

export type ApprovalContextSource = z.infer<typeof ApprovalContextSourceSchema>;
export type ApprovalContextSourceV2 = z.infer<typeof ApprovalContextSourceV2Schema>;
export type LocalApprovalRequest = z.infer<typeof LocalApprovalRequestSchema>;
export type LocalApprovalRequestV2 = z.infer<typeof LocalApprovalRequestV2Schema>;
export type LocalApprovalResponse = z.infer<typeof LocalApprovalResponseSchema>;
