import { z } from "zod";
import { CompanyMemberRefSchema } from "./company-workspace.js";
import { contactCodePointLength } from "./contacts.js";

export const COMPANY_PEOPLE_ROLES_SCHEMA_VERSION = 1 as const;
export const COMPANY_DESCRIPTION_TITLE_MAX_CODE_POINTS = 160 as const;

const UUID_RE = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/u;
const SHA256_HEX_RE = /^[a-f0-9]{64}$/u;

// Aligns 1:1 with `0635` / `0636` single-line canonical text hygiene:
// NFC, trimmed, single ASCII space separation, no control/bidi/line-sep/non-ASCII whitespace.
const BIDI_OR_LINE_SEP_RE = /[\u061C\u200E\u200F\u2028\u2029\u202A-\u202E\u2066-\u2069]/u;
const SINGLE_LINE_CONTROL_RE = /[\u0000-\u001F\u007F-\u009F]/u;
const HORIZONTAL_SPACE_RUN_RE = /[ \u00A0\u1680\u2000-\u200A\u202F\u205F\u3000]+/gu;
const NON_WS_CLASS =
  "[^ \\u0000-\\u001f\\u007f-\\u009f\\u00a0\\u061c\\u1680\\u2000-\\u200a\\u200e\\u200f\\u2028\\u2029\\u202a-\\u202e\\u202f\\u205f\\u2066-\\u2069\\u3000]";
const CANONICAL_TITLE_RE = new RegExp(`^${NON_WS_CLASS}+(?: ${NON_WS_CLASS}+)*$`, "u");

function hasUnpairedSurrogate(value: string): boolean {
  for (const ch of value) {
    const cp = ch.codePointAt(0)!;
    if (cp >= 0xd800 && cp <= 0xdfff) return true;
  }
  return false;
}

/**
 * Exact canonical wire predicate for Team Space member `title` matching `0636` SQL 1:1.
 */
export function isCanonicalCompanyTitle(value: string): boolean {
  if (hasUnpairedSurrogate(value)) return false;
  if (value.normalize("NFC") !== value) return false;
  const cpLen = contactCodePointLength(value);
  if (cpLen < 1 || cpLen > COMPANY_DESCRIPTION_TITLE_MAX_CODE_POINTS) return false;
  return CANONICAL_TITLE_RE.test(value);
}

/**
 * Client-side helper to normalize user-entered titles into canonical wire form.
 * Returns `null` if the input contains disallowed characters or is empty / over 160 code points.
 */
export function sanitizeCompanyTitle(raw: string): string | null {
  if (hasUnpairedSurrogate(raw)) return null;
  if (BIDI_OR_LINE_SEP_RE.test(raw) || SINGLE_LINE_CONTROL_RE.test(raw)) return null;
  const normalized = raw
    .normalize("NFC")
    .replace(HORIZONTAL_SPACE_RUN_RE, " ")
    .replace(/^ +| +$/gu, "");
  return isCanonicalCompanyTitle(normalized) ? normalized : null;
}

const CompanyUuidSchema = z.string().regex(UUID_RE);
const CompanySnapshotDigestSchema = z.string().regex(SHA256_HEX_RE);
const CompanyDescriptionRevisionSchema = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const CompanyChannelLeadRevisionSchema = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);

const CanonicalCompanyTitleSchema = z
  .string()
  .refine((value) => isCanonicalCompanyTitle(value), "invalid canonical company title");

export const CompanyPersonRoleSchema = z.enum(["owner", "admin", "member"]);
export type CompanyPersonRole = z.infer<typeof CompanyPersonRoleSchema>;

export const CompanyChannelLeadEntrySchema = z.strictObject({
  channelId: CompanyUuidSchema,
  revision: CompanyChannelLeadRevisionSchema,
});
export type CompanyChannelLeadEntry = z.infer<typeof CompanyChannelLeadEntrySchema>;

export const CompanyPeopleRolesViewerSchema = z.strictObject({
  memberRef: CompanyMemberRefSchema,
  role: CompanyPersonRoleSchema,
});
export type CompanyPeopleRolesViewer = z.infer<typeof CompanyPeopleRolesViewerSchema>;

export const CompanyPersonRoleEntrySchema = z.strictObject({
  memberRef: CompanyMemberRefSchema,
  role: CompanyPersonRoleSchema,
  channelLeadOf: z.array(CompanyChannelLeadEntrySchema),
  title: CanonicalCompanyTitleSchema.nullable(),
  reportsTo: CompanyMemberRefSchema.nullable(),
  descriptionRevision: CompanyDescriptionRevisionSchema,
});
export type CompanyPersonRoleEntry = z.infer<typeof CompanyPersonRoleEntrySchema>;

export const CompanyPeopleRolesResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_PEOPLE_ROLES_SCHEMA_VERSION),
  companyId: CompanyUuidSchema,
  viewer: CompanyPeopleRolesViewerSchema,
  snapshotDigest: CompanySnapshotDigestSchema,
  people: z.array(CompanyPersonRoleEntrySchema),
});
export type CompanyPeopleRolesResponse = z.infer<typeof CompanyPeopleRolesResponseSchema>;

export const CompanyMemberDescriptionSchema = z.strictObject({
  memberRef: CompanyMemberRefSchema,
  title: CanonicalCompanyTitleSchema.nullable(),
  reportsTo: CompanyMemberRefSchema.nullable(),
  descriptionRevision: CompanyDescriptionRevisionSchema,
});
export type CompanyMemberDescription = z.infer<typeof CompanyMemberDescriptionSchema>;

export const CompanyMemberDescriptionPatchRequestSchema = z
  .strictObject({
    schemaVersion: z.literal(COMPANY_PEOPLE_ROLES_SCHEMA_VERSION),
    expectedRevision: CompanyDescriptionRevisionSchema,
    title: CanonicalCompanyTitleSchema.nullable().optional(),
    reportsTo: CompanyMemberRefSchema.nullable().optional(),
  })
  .refine((value) => value.title !== undefined || value.reportsTo !== undefined, {
    message: "at least one editable field is required",
  });
export type CompanyMemberDescriptionPatchRequest = z.infer<
  typeof CompanyMemberDescriptionPatchRequestSchema
>;

export const CompanyMemberDescriptionPatchResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_PEOPLE_ROLES_SCHEMA_VERSION),
  companyId: CompanyUuidSchema,
  description: CompanyMemberDescriptionSchema,
});
export type CompanyMemberDescriptionPatchResponse = z.infer<
  typeof CompanyMemberDescriptionPatchResponseSchema
>;

export const CompanyMemberDescriptionConflictResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_PEOPLE_ROLES_SCHEMA_VERSION),
  error: z.literal("conflict"),
  scope: z.literal("description"),
  current: CompanyMemberDescriptionSchema,
});
export type CompanyMemberDescriptionConflictResponse = z.infer<
  typeof CompanyMemberDescriptionConflictResponseSchema
>;

export const CompanyPeopleRolesErrorCodeSchema = z.enum([
  "invalid",
  "unauthenticated",
  "denied",
  "not_found",
  "too_large",
  "rate_limited",
  "unavailable",
]);
export type CompanyPeopleRolesErrorCode = z.infer<typeof CompanyPeopleRolesErrorCodeSchema>;

export const CompanyPeopleRolesErrorResponseSchema = z.strictObject({
  schemaVersion: z.literal(COMPANY_PEOPLE_ROLES_SCHEMA_VERSION),
  error: CompanyPeopleRolesErrorCodeSchema,
});
export type CompanyPeopleRolesErrorResponse = z.infer<typeof CompanyPeopleRolesErrorResponseSchema>;
