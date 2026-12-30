import { z } from "zod";
import { canonicalJson } from "./host-fs.js";

export const AUDIENCE_TURN_VERSION = "atum.audience-turn/1";
const uuid = z.string().uuid();
export const AudienceDigestSchema = z.string().regex(/^[a-f0-9]{64}$/);
const revision = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const wireSize = (value: unknown) => new TextEncoder().encode(JSON.stringify(value)).byteLength;
export const AUDIENCE_SOURCE_JSON_BYTES = 6144;
export const AUDIENCE_RECEIPT_JSON_BYTES = 8192;
const wireText = (length: number) => z.string().min(1).refine(value =>
  [...value].length <= length && value.trim().length > 0 && !/[\u0000-\u0008\u000b-\u001f\u007f\p{Cs}]/u.test(value));
const bounded = (length: number) => z.string().normalize().pipe(wireText(length));
// Matrix evidence is hashed exactly as fetched. Only human-authored content is normalized on ingress.
export const AudienceSourceBodySchema = wireText(4000).refine(value => wireSize(value) <= AUDIENCE_SOURCE_JSON_BYTES);
const ref = z.string().regex(/^s[1-8]$/);
const skill = z.enum(["share", "relay", "message"]);
const itemKey = z.string().regex(/^(public_card|friends_context|share:[a-z0-9][a-z0-9_-]{0,39})$/);
const effectKinds = z.enum(["answer", "share", "relay", "message", "reply"]);

export const AudienceBindingSchema = z.object({
  owner: uuid, agent: uuid, audience: z.literal("friends"), channel: z.literal("personal_dm"),
}).strict();

export const AudienceCompiledScopeSchema = z.object({
  version: z.literal(AUDIENCE_TURN_VERSION), audience: z.literal("friends"),
  scope_revision: revision, scope_fence: revision, public_card: bounded(1000).nullable(),
  friends_context: bounded(2000).nullable(),
  shares: z.array(z.object({ ref, title: bounded(120) }).strict()).max(8),
  skills: z.array(skill).max(3),
}).strict().refine(value => wireSize(value) <= 14_000);

export const AudienceIntentSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("share"), ref }).strict(),
  z.object({ kind: z.literal("relay"), question: wireText(300) }).strict(),
  z.object({ kind: z.literal("message"), text: wireText(500) }).strict(),
]);
export const AudienceHostReceiptSchema = z.object({
  version: z.literal(AUDIENCE_TURN_VERSION), turn: uuid, input_digest: AudienceDigestSchema,
  scope_fence: revision, answer: wireText(2000), intents: z.array(AudienceIntentSchema).max(2)
    .refine(value => wireSize(value) <= 2048 && new Set(value.map(intent => intent.kind)).size === value.length
      && (!value.some(intent => intent.kind === "share") || value.length === 1)),
}).strict().refine(value => wireSize(value) <= AUDIENCE_RECEIPT_JSON_BYTES);

export const AudienceDeliverySchema = z.object({
  version: z.literal(AUDIENCE_TURN_VERSION), deliveryId: uuid,
  kind: effectKinds, room: z.string().startsWith("!"), recipient: z.string().startsWith("@"),
  sourceEvent: z.string().startsWith("$"), body: bounded(2100),
}).strict();

export const AudienceOperationSchema = z.discriminatedUnion("op", [
  z.object({ op: z.literal("put_intro"), target: z.enum(["public_card", "friends_context"]), value: bounded(2000) }).strict()
    .refine(value => value.target !== "public_card" || [...value.value].length <= 1000),
  z.object({ op: z.literal("put_share"), target: itemKey.regex(/^share:/), title: bounded(120), value: bounded(2000) }).strict(),
  z.object({ op: z.enum(["pause", "retire"]), target: itemKey }).strict(),
  z.object({ op: z.literal("set_enabled"), enabled: z.boolean() }).strict(),
  z.object({ op: z.literal("set_skill"), skill, enabled: z.boolean() }).strict(),
  z.object({ op: z.literal("set_cap"), cap: z.number().int().min(0).max(10) }).strict(),
]);
export const AudienceOpsSchema = z.array(AudienceOperationSchema).min(1).max(6);
export const AudienceEditSchema = z.object({ base: revision, operations: AudienceOpsSchema }).strict();
export const AudienceDraftSchema = z.object({
  action: z.literal("propose"), operations: AudienceOpsSchema, selected: z.array(z.number().int().min(0).max(5)).min(1).max(6),
}).strict().refine(value => value.selected.every((i, index) => i < value.operations.length
  && (index === 0 || i > value.selected[index - 1]!)));

export const AudienceCardDisplaySchema = z.object({
  binding: AudienceBindingSchema, base: revision, operations: AudienceOpsSchema,
  selected: z.array(z.number().int().min(0).max(5)).min(1).max(6),
  changes: z.array(z.object({
    operation: AudienceOperationSchema, before: z.union([z.string(), z.boolean(), revision,
      z.object({ title: bounded(120).nullable(), value: bounded(2000), state: z.enum(["live", "paused", "retired"]) }).strict()]).nullable(),
    warnings: z.array(z.enum(["phone", "email", "link"])).max(3),
  }).strict()).min(1).max(6),
  subject: z.object({ room: z.string().startsWith("!"), event: z.string().startsWith("$"), generation: revision }).strict(),
}).strict();
export const AudienceProposalCardSchema = z.object({
  proposalId: uuid, digest: AudienceDigestSchema, display: AudienceCardDisplaySchema, expiresAt: z.string(),
}).strict();

export const AudienceRequestCardSchema = z.object({
  requestId: uuid, digest: AudienceDigestSchema, kind: z.enum(["relay", "message"]),
  room: z.string().startsWith("!"), recipient: z.string().startsWith("@"),
  text: bounded(500), replies: z.array(z.enum(["Yes", "No", "Please ask me later"])).max(3),
  status: z.enum(["open", "answered"]), expiresAt: z.string(),
}).strict();
export const AudienceReplySchema = z.object({
  digest: AudienceDigestSchema,
  reply: z.union([
    z.object({ choice: z.enum(["Yes", "No", "Please ask me later"]) }).strict(),
    z.object({ text: bounded(500) }).strict(),
  ]),
}).strict();

/** UTF-8 bytes of this canonical JSON are hashed with SHA-256 by SQL and Shell. */
export function canonicalAudienceDigestInput(display: z.infer<typeof AudienceCardDisplaySchema>): string {
  return canonicalJson(AudienceCardDisplaySchema.parse(display));
}
