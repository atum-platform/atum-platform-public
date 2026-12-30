import { z } from "zod";

export const CONTACTS_PROFILE = "atum.contacts/1" as const;
export const CONTACTS_SCHEMA_VERSION = 1 as const;
export const CONTACTS_MAX_COUNT = 500 as const;

export const CONTACTS_LIMITS = {
  aliasMaxCodePoints: 120,
  relationshipMaxCodePoints: 64,
  noteMaxCodePoints: 1000,
  noteMaxUtf8Bytes: 4000,
  maxContacts: CONTACTS_MAX_COUNT,
  writesPerHour: 120,
  createsPerHour: 60,
} as const;

export type ContactTextFieldKind = "alias" | "relationship" | "note";

const UUID_RE = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/u;
const MATRIX_USER_RE = /^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u;
const ISO_UTC_RE = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z$/u;

// Reject Unicode bidi overrides/isolates/marks and line/paragraph separators everywhere.
const BIDI_OR_LINE_SEP_RE = /[\u061C\u200E\u200F\u2028\u2029\u202A-\u202E\u2066-\u2069]/u;
// Single-line fields reject all C0/DEL/C1 control characters (including CR, LF, TAB).
const SINGLE_LINE_CONTROL_RE = /[\u0000-\u001F\u007F-\u009F]/u;
// Notes allow LF (\n), while rejecting every other C0/DEL/C1 control character.
const NOTE_CONTROL_RE = /[\u0000-\u0009\u000B-\u001F\u007F-\u009F]/u;
const HORIZONTAL_SPACE_RUN_RE = /[ \u00A0\u1680\u2000-\u200A\u202F\u205F\u3000]+/gu;

// Exact canonical wire regexes matching spec/contacts/v1/contract.json and 0635 SQL 1:1.
const NON_WS_CLASS =
  "[^ \\u0000-\\u001f\\u007f-\\u009f\\u00a0\\u061c\\u1680\\u2000-\\u200a\\u200e\\u200f\\u2028\\u2029\\u202a-\\u202e\\u202f\\u205f\\u2066-\\u2069\\u3000]";
const CANONICAL_SINGLE_LINE_RE = new RegExp(`^${NON_WS_CLASS}+(?: ${NON_WS_CLASS}+)*$`, "u");
const CANONICAL_NOTE_RE = new RegExp(`^${NON_WS_CLASS}+(?:(?: |\\n+)${NON_WS_CLASS}+)*$`, "u");

const utf8Encoder = new TextEncoder();

export function contactCodePointLength(value: string): number {
  let count = 0;
  for (const _cp of value) count += 1;
  return count;
}

function maxCodePointsFor(kind: ContactTextFieldKind): number {
  if (kind === "alias") return CONTACTS_LIMITS.aliasMaxCodePoints;
  if (kind === "relationship") return CONTACTS_LIMITS.relationshipMaxCodePoints;
  return CONTACTS_LIMITS.noteMaxCodePoints;
}

/**
 * Client-side helper to normalize user-entered text into canonical `atum.contacts/1` wire form:
 * NFC-normalized, trimmed, collapsed horizontal whitespace, within Unicode scalar-value bounds.
 * Returns `null` if the input contains disallowed characters or is empty / over limit.
 */
export function sanitizeContactText(raw: string, kind: ContactTextFieldKind): string | null {
  if (BIDI_OR_LINE_SEP_RE.test(raw)) return null;
  if (kind === "note") {
    if (NOTE_CONTROL_RE.test(raw)) return null;
    const normalized = raw
      .normalize("NFC")
      .replace(HORIZONTAL_SPACE_RUN_RE, " ")
      .replace(/ *\n */gu, "\n")
      .replace(/^[ \n]+|[ \n]+$/gu, "");
    const cpLen = contactCodePointLength(normalized);
    if (cpLen < 1 || cpLen > CONTACTS_LIMITS.noteMaxCodePoints) return null;
    if (utf8Encoder.encode(normalized).byteLength > CONTACTS_LIMITS.noteMaxUtf8Bytes) return null;
    return isCanonicalContactText(normalized, "note") ? normalized : null;
  }
  if (SINGLE_LINE_CONTROL_RE.test(raw)) return null;
  const normalized = raw
    .normalize("NFC")
    .replace(HORIZONTAL_SPACE_RUN_RE, " ")
    .replace(/^ +| +$/gu, "");
  const cpLen = contactCodePointLength(normalized);
  if (cpLen < 1 || cpLen > maxCodePointsFor(kind)) return null;
  return isCanonicalContactText(normalized, kind) ? normalized : null;
}

/**
 * Exact canonical wire predicate matching `spec/contacts/v1/contract.json` and `0635` SQL 1:1.
 */
export function isCanonicalContactText(value: string, kind: ContactTextFieldKind): boolean {
  if (value.normalize("NFC") !== value) return false;
  const cpLen = contactCodePointLength(value);
  if (cpLen < 1 || cpLen > maxCodePointsFor(kind)) return false;
  if (kind === "note") {
    if (utf8Encoder.encode(value).byteLength > CONTACTS_LIMITS.noteMaxUtf8Bytes) return false;
    return CANONICAL_NOTE_RE.test(value);
  }
  return CANONICAL_SINGLE_LINE_RE.test(value);
}

function canonicalTextField(kind: ContactTextFieldKind) {
  return z
    .string()
    .refine((value) => isCanonicalContactText(value, kind), `invalid canonical ${kind}`)
    .nullable();
}

const ContactIdSchema = z.string().regex(UUID_RE);
const MatrixUserSchema = z
  .string()
  .refine((v) => {
    const len = contactCodePointLength(v);
    return len >= 4 && len <= 1024;
  }, "invalid matrixUser length")
  .regex(MATRIX_USER_RE);
const IsoUtcSchema = z.string().regex(ISO_UTC_RE);
const BookRevisionSchema = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const ContactRevisionSchema = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);

export const ContactSubjectStateSchema = z.enum(["active", "unavailable"]);
export type ContactSubjectState = z.infer<typeof ContactSubjectStateSchema>;

export const ContactSubjectSchema = z.strictObject({
  matrixUser: MatrixUserSchema,
  state: ContactSubjectStateSchema,
});
export type ContactSubject = z.infer<typeof ContactSubjectSchema>;

export const ContactSchema = z.strictObject({
  contactId: ContactIdSchema,
  subject: ContactSubjectSchema,
  alias: canonicalTextField("alias"),
  relationship: canonicalTextField("relationship"),
  note: canonicalTextField("note"),
  revision: ContactRevisionSchema,
  createdAt: IsoUtcSchema,
  updatedAt: IsoUtcSchema,
});
export type Contact = z.infer<typeof ContactSchema>;

export const ContactsListResponseSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  bookRevision: BookRevisionSchema,
  contacts: z.array(ContactSchema).max(CONTACTS_MAX_COUNT),
});
export type ContactsListResponse = z.infer<typeof ContactsListResponseSchema>;

export const ContactReadResponseSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  bookRevision: BookRevisionSchema,
  contact: ContactSchema,
});
export type ContactReadResponse = z.infer<typeof ContactReadResponseSchema>;

export const ContactSaveRequestSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  expectedBookRevision: BookRevisionSchema,
  subject: z.strictObject({
    matrixUser: MatrixUserSchema,
  }),
  alias: canonicalTextField("alias").optional(),
  relationship: canonicalTextField("relationship").optional(),
  note: canonicalTextField("note").optional(),
});
export type ContactSaveRequest = z.infer<typeof ContactSaveRequestSchema>;

export const ContactSaveResponseSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  bookRevision: BookRevisionSchema,
  contact: ContactSchema,
});
export type ContactSaveResponse = z.infer<typeof ContactSaveResponseSchema>;

export const ContactUpdateRequestSchema = z
  .strictObject({
    schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
    expectedRevision: ContactRevisionSchema,
    alias: canonicalTextField("alias").optional(),
    relationship: canonicalTextField("relationship").optional(),
    note: canonicalTextField("note").optional(),
  })
  .refine(
    (value) => value.alias !== undefined || value.relationship !== undefined || value.note !== undefined,
    { message: "at least one editable field is required" },
  );
export type ContactUpdateRequest = z.infer<typeof ContactUpdateRequestSchema>;

export const ContactUpdateResponseSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  bookRevision: BookRevisionSchema,
  contact: ContactSchema,
});
export type ContactUpdateResponse = z.infer<typeof ContactUpdateResponseSchema>;

export const ContactRemoveRequestSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  expectedRevision: ContactRevisionSchema,
});
export type ContactRemoveRequest = z.infer<typeof ContactRemoveRequestSchema>;

export const ContactRemoveResponseSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  bookRevision: BookRevisionSchema,
  contactId: ContactIdSchema,
  removed: z.literal(true),
});
export type ContactRemoveResponse = z.infer<typeof ContactRemoveResponseSchema>;

export const ContactConflictScopeSchema = z.enum(["book", "contact"]);
export type ContactConflictScope = z.infer<typeof ContactConflictScopeSchema>;

export const ContactConflictResponseSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  error: z.literal("conflict"),
  scope: ContactConflictScopeSchema,
  current: ContactSchema.nullable(),
  bookRevision: BookRevisionSchema,
});
export type ContactConflictResponse = z.infer<typeof ContactConflictResponseSchema>;

export const ContactLimitReachedResponseSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  error: z.literal("limit_reached"),
  limit: z.literal(CONTACTS_MAX_COUNT),
  bookRevision: BookRevisionSchema,
});
export type ContactLimitReachedResponse = z.infer<typeof ContactLimitReachedResponseSchema>;

export const ContactErrorCodeSchema = z.enum([
  "invalid",
  "unauthenticated",
  "denied",
  "not_found",
  "subject_unavailable",
  "too_large",
  "rate_limited",
  "unavailable",
]);
export type ContactErrorCode = z.infer<typeof ContactErrorCodeSchema>;

export const ContactErrorResponseSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  error: ContactErrorCodeSchema,
});
export type ContactErrorResponse = z.infer<typeof ContactErrorResponseSchema>;

// ── Agent read payloads (Read A controller `contactFacts` & Read B host contacts) ─
// Never carries `note`; active subjects only, capped at CONTACTS_MAX_COUNT (500).

const MATRIX_ROOM_RE = /^![!-~]{1,1023}$/u;
const MATRIX_EVENT_RE = /^\$[!-~]{1,1023}$/u;
const PositiveSeqSchema = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);

export const ContactFactEntrySchema = z.strictObject({
  matrixUser: MatrixUserSchema,
  alias: canonicalTextField("alias"),
  relationship: canonicalTextField("relationship"),
  revision: ContactRevisionSchema,
});
export type ContactFactEntry = z.infer<typeof ContactFactEntrySchema>;

export const ContactFactsResponseSchema = z.strictObject({
  schemaVersion: z.literal(CONTACTS_SCHEMA_VERSION),
  bookRevision: BookRevisionSchema,
  contacts: z.array(ContactFactEntrySchema).max(CONTACTS_MAX_COUNT),
});
export type ContactFactsResponse = z.infer<typeof ContactFactsResponseSchema>;

export const ContactFactsControllerRequestSchema = z.strictObject({
  executorId: ContactIdSchema,
  operation: z.literal("contactFacts"),
  seq: PositiveSeqSchema,
  leaseToken: ContactIdSchema,
  invocationId: ContactIdSchema,
  roomId: z.string().regex(MATRIX_ROOM_RE),
  eventId: z.string().regex(MATRIX_EVENT_RE),
});
export type ContactFactsControllerRequest = z.infer<typeof ContactFactsControllerRequestSchema>;

export const HostContactsSourceSchema = z.strictObject({
  kind: z.literal("owner_turn"),
  room: z.string().regex(MATRIX_ROOM_RE),
  event: z.string().regex(MATRIX_EVENT_RE),
});
export type HostContactsSource = z.infer<typeof HostContactsSourceSchema>;
