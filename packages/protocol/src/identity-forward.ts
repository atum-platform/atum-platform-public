import { z } from "zod";

/**
 * `atum.identity-forward/1` (spec/identity-forward/v1): one person sends one Drive item to one
 * other person and can take it back. Every object is closed. The Matrix room event carries only
 * a grant ID and a kind; names, sizes, URLs and credentials reach the recipient only through the
 * authenticated open and receipt responses.
 */
export const IDENTITY_FORWARD_CONTRACT = "atum.identity-forward/1" as const;
export const IDENTITY_FORWARD_WIRE_HEADER = "Atum-Identity-Forward";
export const IDENTITY_FORWARD_WIRE = "1";
export const DRIVE_SHARE_EVENT_KEY = "io.atum.drive_share" as const;
export const DRIVE_SHARE_EVENT_BODY = "Shared a Drive item with you in Atum." as const;
export const DRIVE_SHARE_TRANSACTION_PREFIX = "atum-ds-" as const;
export const DRIVE_SHARE_STREAM_GRANT_TTL_MS = 120_000;
export const DRIVE_SHARE_PREPARED_ORPHAN_AFTER_SECONDS = 86_400;
export const DRIVE_SHARE_STREAM_HEADER = "Atum-Drive-Share-Grant";
export const DRIVE_SHARE_MAX_PREPARED_PER_GRANTOR = 20;
export const DRIVE_SHARE_MAX_CREATED_PER_GRANTOR_PER_DAY = 200;

const uuid = z.string().regex(/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/u);
const matrixUser = z.string().min(4).max(512).regex(/^@[!-9;-~]{1,255}:[!-~]{1,255}$/u);
const roomId = z.string().min(4).max(512).regex(/^![!-9;-~]{1,255}:[!-~]{1,255}$/u);
const eventId = z.string().min(2).max(512).regex(/^\$[!-~]{1,511}$/u);
const transactionId = z.string().length(44).regex(/^atum-ds-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/u);
const printable = (max: number) => z.string().min(1).max(max).regex(/^[!-~]+$/u);
const revision = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const epochMs = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const displayName = z.string().min(1).max(255).regex(/^[^/\\\u0000-\u001f]+$/u);

export const DriveShareKindSchema = z.enum(["file"]);
export const DriveShareStateSchema = z.enum(["prepared", "active", "revoked", "cancelled"]);
export type DriveShareState = z.infer<typeof DriveShareStateSchema>;

/** The grantor's deterministic Matrix transaction ID for a prepare request. */
export function driveShareTransactionId(requestId: string): string {
  return `${DRIVE_SHARE_TRANSACTION_PREFIX}${uuid.parse(requestId)}`;
}

export const DriveShareEventContentSchema = z.object({
  msgtype: z.literal("m.text"),
  body: z.literal(DRIVE_SHARE_EVENT_BODY),
  [DRIVE_SHARE_EVENT_KEY]: z.object({ v: z.literal(1), grant_id: uuid, kind: DriveShareKindSchema }).strict(),
}).strict();
export type DriveShareEventContent = z.infer<typeof DriveShareEventContentSchema>;

/** The one shape every client sends; the platform returns it ready-made from prepare. */
export function driveShareEventContent(grantId: string): DriveShareEventContent {
  return DriveShareEventContentSchema.parse({
    msgtype: "m.text",
    body: DRIVE_SHARE_EVENT_BODY,
    [DRIVE_SHARE_EVENT_KEY]: { v: 1, grant_id: grantId, kind: "file" },
  });
}

export const DriveSharePrepareRequestSchema = z.object({
  requestId: uuid, roomId, recipientMatrixUser: matrixUser, itemId: printable(1024),
}).strict();

export const DriveSharePrepareResponseSchema = z.object({
  schemaVersion: z.literal(1),
  state: z.enum(["prepared", "active"]),
  grantId: uuid,
  requestId: uuid,
  revision,
  kind: DriveShareKindSchema,
  matrixTransactionId: transactionId,
  event: DriveShareEventContentSchema,
  replayed: z.boolean(),
}).strict().superRefine((value, ctx) => {
  if (value.event[DRIVE_SHARE_EVENT_KEY].grant_id !== value.grantId) {
    ctx.addIssue({ code: "custom", path: ["event"], message: "the event must name this grant" });
  }
  if (value.event[DRIVE_SHARE_EVENT_KEY].kind !== value.kind) {
    ctx.addIssue({ code: "custom", path: ["event"], message: "the event kind must equal the grant kind" });
  }
  if (value.matrixTransactionId !== `${DRIVE_SHARE_TRANSACTION_PREFIX}${value.requestId}`) {
    ctx.addIssue({ code: "custom", path: ["matrixTransactionId"], message: "the transaction ID derives from the request ID" });
  }
});

export const DriveShareConfirmRequestSchema = z.object({
  grantId: uuid, roomId, eventId, matrixTransactionId: transactionId,
}).strict();
export const DriveShareConfirmResponseSchema = z.object({
  schemaVersion: z.literal(1), state: z.literal("active"), grantId: uuid, revision, replayed: z.boolean(),
}).strict();

export const DriveShareOpenRequestSchema = z.object({ grantId: uuid }).strict();
export const DriveShareOpenResponseSchema = z.object({
  schemaVersion: z.literal(1),
  state: z.literal("ready"),
  grantId: uuid,
  revision,
  item: z.object({
    kind: DriveShareKindSchema,
    name: displayName,
    size: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
    contentType: z.string().min(3).max(128).regex(/^[A-Za-z0-9!#$&^_.+-]{1,64}\/[A-Za-z0-9!#$&^_.+-]{1,63}$/u).optional(),
  }).strict(),
  streamGrant: z.object({
    value: z.string().regex(/^[A-Za-z0-9_-]{43}$/u),
    issuedAtMs: epochMs,
    expiresAtMs: epochMs,
  }).strict(),
}).strict().superRefine((value, ctx) => {
  const { issuedAtMs, expiresAtMs } = value.streamGrant;
  if (expiresAtMs <= issuedAtMs || expiresAtMs - issuedAtMs > DRIVE_SHARE_STREAM_GRANT_TTL_MS) {
    ctx.addIssue({ code: "custom", path: ["streamGrant", "expiresAtMs"], message: "a stream grant lives at most 120 seconds" });
  }
});

export const DriveShareRevokeRequestSchema = z.object({ grantId: uuid, requestId: uuid }).strict();
export const DriveShareRevokeResponseSchema = z.object({
  schemaVersion: z.literal(1), state: z.enum(["revoked", "cancelled"]), grantId: uuid, revision, replayed: z.boolean(),
}).strict();

export const DriveShareReceiptSchema = z.object({
  schemaVersion: z.literal(1),
  grantId: uuid,
  role: z.enum(["grantor", "recipient"]),
  state: DriveShareStateSchema,
  revision,
  kind: DriveShareKindSchema,
  counterpartMatrixUser: matrixUser,
  name: displayName.optional(),
  createdAtMs: epochMs,
  activatedAtMs: epochMs.optional(),
  endedAtMs: epochMs.optional(),
}).strict();
export type DriveShareReceipt = z.infer<typeof DriveShareReceiptSchema>;

export const DriveShareListResponseSchema = z.object({
  schemaVersion: z.literal(1),
  items: z.array(DriveShareReceiptSchema).max(100),
  nextCursor: z.union([z.null(), printable(512)]),
}).strict();

export const DRIVE_SHARE_ERROR_REASONS = [
  "recipient_unavailable", "room_not_direct", "item_not_owned", "item_unavailable", "grant_exists",
  "delivery_unconfirmed", "share_unavailable", "share_revoked", "grant_state_conflict",
  "stream_grant_expired", "revision_stale", "rate_limited", "provider_unavailable",
] as const;
export type DriveShareErrorReason = (typeof DRIVE_SHARE_ERROR_REASONS)[number];

export const DriveShareErrorSchema = z.object({
  schemaVersion: z.literal(1),
  error: z.enum(["matrix_400", "matrix_401", "matrix_403", "matrix_404", "matrix_409", "matrix_410", "matrix_429", "matrix_503"]),
  reason: z.enum(DRIVE_SHARE_ERROR_REASONS),
  grantId: uuid.optional(),
  retryAfterSeconds: z.number().int().min(1).max(86_400).optional(),
}).strict();

/** What the platform tells the Drive ingress for one byte request. It names no person. */
export const DriveShareIngressCheckSchema = z.object({
  schemaVersion: z.literal(1),
  operation: z.literal("read"),
  grantId: uuid,
  revision,
  resource: z.object({ storage: printable(255), space: printable(255), opaque: printable(255) }).strict(),
  name: displayName,
}).strict();

/** Allowed lifecycle transitions: prepared -> active|cancelled, active -> revoked. Terminal states have none. */
const DRIVE_SHARE_TRANSITIONS: Readonly<Record<DriveShareState, readonly DriveShareState[]>> = {
  prepared: ["active", "cancelled"],
  active: ["revoked"],
  revoked: [],
  cancelled: [],
};
export function driveShareCanTransition(from: DriveShareState, to: DriveShareState): boolean {
  return DRIVE_SHARE_TRANSITIONS[from].includes(to);
}

/**
 * Reference rule for what `open` answers. Anyone who is not the named recipient, and anyone before the
 * grant is active, gets the same answer as for a grant that never existed; only the recipient is told
 * that the grantor stopped sharing.
 */
export function driveShareOpenOutcome(grant: { state: DriveShareState } | null, viewer: "recipient" | "other"):
  { status: 200 } | { status: 404; reason: "share_unavailable" } | { status: 410; reason: "share_revoked" } {
  if (grant === null || viewer !== "recipient") return { status: 404, reason: "share_unavailable" };
  if (grant.state === "active") return { status: 200 };
  if (grant.state === "revoked") return { status: 410, reason: "share_revoked" };
  return { status: 404, reason: "share_unavailable" };
}
