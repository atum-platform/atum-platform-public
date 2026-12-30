import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

// atum.agent-chats/1.1 (spec/agent-chats/v1.1): the read-only live chat view an owner's agent reads.
// The shaper is apps/shell src/lib/chat-view.ts; these are the wire shapes both route fronts
// (cloud controller `.../executors/{id}/chats`, native `/api/matrix/v1/chats`) accept and return.
export const AGENT_CHATS_PROFILE_V1 = "atum.agent-chats/1" as const;
export const AGENT_CHATS_PROFILE = "atum.agent-chats/1.1" as const;
export const AGENT_CHATS_LIMITS_V1 = {
  listDefault: 20,
  listMax: 40,
  readDefault: 20,
  readMax: 40,
  searchDefault: 10,
  searchMax: 20,
  sinceMaxMs: 5_184_000_000,
  queryMaxChars: 200,
  textMaxChars: 1024,
  previewMaxChars: 160,
  snippetMaxChars: 240,
  labelMaxChars: 120,
  nameMaxChars: 64,
  membersMax: 5,
  responseMaxBytes: 24_576,
  ratePerMinute: 30,
} as const;
export const AGENT_CHATS_LIMITS = {
  ...AGENT_CHATS_LIMITS_V1,
  sinceMaxMs: 31_536_000_000,
} as const;
const L = AGENT_CHATS_LIMITS;

const roomId = z.string().check(utf16Min(2)).check(utf16Max(1024)).regex(/^![!-~]+$/u);
// Opaque to the agent: a `read` cursor is bound to its room, a `list` cursor is a position in the room order.
const pageToken = z.string().min(1).check(utf16Max(1536)).regex(/^[!-~]+$/u);
const eventId = z.string().check(utf16Min(2)).check(utf16Max(512)).regex(/^\$[!-~]+$/u);
const timestamp = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const count = z.number().int().min(0).max(1_000_000);
const displayName = z.string().min(1).check(utf16Max(L.nameMaxChars));
const companyId = z.string().uuid();

export const AgentChatsRoomKindSchema = z.enum(["agent", "person", "group", "app"]);
export const AgentChatsMessageKindSchema = z.enum(["text", "notice", "emote", "image", "video", "audio", "file", "location", "other"]);
export const AgentChatsErrorCodeSchema = z.enum(["invalid", "not_found", "rate_limited", "unavailable"]);
export const AgentChatsCompanySpaceSchema = z.object({
  kind: z.literal("company"),
  companyId,
  name: z.string().min(1).check(utf16Max(L.labelMaxChars)),
}).strict();

export const AgentChatsListRequestSchema = z.object({
  op: z.literal("list"),
  unreadOnly: z.boolean().optional(),
  sinceMs: timestamp.optional(),
  limit: z.number().int().min(1).max(L.listMax).optional(),
  before: pageToken.optional(),
}).strict();

export const AgentChatsReadRequestSchema = z.object({
  op: z.literal("read"),
  id: roomId,
  limit: z.number().int().min(1).max(L.readMax).optional(),
  before: pageToken.optional(),
}).strict();

export const AgentChatsSearchRequestSchema = z.object({
  op: z.literal("search"),
  query: z.string().min(1).check(utf16Max(L.queryMaxChars)),
  id: roomId.optional(),
  limit: z.number().int().min(1).max(L.searchMax).optional(),
}).strict();

export const AgentChatsRequestSchema = z.discriminatedUnion("op", [
  AgentChatsListRequestSchema, AgentChatsReadRequestSchema, AgentChatsSearchRequestSchema,
]);

const roomBase = {
  id: roomId,
  label: z.string().check(utf16Max(L.labelMaxChars)),
  kind: AgentChatsRoomKindSchema,
  members: z.array(displayName).max(L.membersMax),
  memberCount: count,
  // Synapse's counts, null when Synapse did not say: never a 0 that would read as "nothing".
  notifications: count.nullable(),
  highlights: count.nullable(),
  lastAt: timestamp.nullable(),
  // Present only for a room owned by a current company space. Personal rooms retain the v1 shape.
  space: AgentChatsCompanySpaceSchema.optional(),
};

export const AgentChatsRoomSchema = z.discriminatedUnion("encrypted", [
  z.object({
    ...roomBase,
    last: z.union([
      z.object({ eventId, from: displayName, mine: z.boolean(), text: z.string().check(utf16Max(L.previewMaxChars)) }).strict(),
      z.object({ eventId, from: displayName, mine: z.boolean(), text: z.null(), redacted: z.literal(true) }).strict(),
    ]).nullable(),
    encrypted: z.literal(false),
  }).strict(),
  z.object({
    ...roomBase,
    last: z.object({ eventId, from: displayName, mine: z.boolean(), text: z.null() }).strict().nullable(),
    encrypted: z.literal(true),
  }).strict(),
]);

export const AgentChatsMessageSchema = z.union([
  z.object({
    eventId, at: timestamp, from: displayName, mine: z.boolean(), kind: AgentChatsMessageKindSchema,
    text: z.string().check(utf16Max(L.textMaxChars)), edited: z.literal(true).optional(),
  }).strict(),
  z.object({
    eventId, at: timestamp, from: displayName, mine: z.boolean(), kind: AgentChatsMessageKindSchema,
    text: z.null(), redacted: z.literal(true),
  }).strict(),
  z.object({
    eventId, at: timestamp, from: displayName, mine: z.boolean(), kind: z.literal("encrypted"), text: z.null(),
  }).strict(),
]);

export const AgentChatsHitSchema = z.object({
  id: roomId, eventId, label: z.string().check(utf16Max(L.labelMaxChars)), at: timestamp, from: displayName, mine: z.boolean(),
  snippet: z.string().min(1).check(utf16Max(L.snippetMaxChars)),
}).strict();

export const AgentChatsListResponseSchema = z.object({
  rooms: z.array(AgentChatsRoomSchema).max(L.listMax), truncated: z.boolean(), next: pageToken.optional(),
}).strict();
export const AgentChatsReadResponseSchema = z.object({
  id: roomId, label: z.string().check(utf16Max(L.labelMaxChars)),
  messages: z.array(AgentChatsMessageSchema).max(L.readMax), next: pageToken.optional(),
}).strict();
export const AgentChatsSearchResponseSchema = z.object({
  hits: z.array(AgentChatsHitSchema).max(L.searchMax),
}).strict();
export const AgentChatsErrorResponseSchema = z.object({ error: AgentChatsErrorCodeSchema }).strict();

export type AgentChatsRequest = z.infer<typeof AgentChatsRequestSchema>;
export type AgentChatsRoom = z.infer<typeof AgentChatsRoomSchema>;
export type AgentChatsCompanySpace = z.infer<typeof AgentChatsCompanySpaceSchema>;
export type AgentChatsMessage = z.infer<typeof AgentChatsMessageSchema>;
export type AgentChatsHit = z.infer<typeof AgentChatsHitSchema>;
export type AgentChatsListResponse = z.infer<typeof AgentChatsListResponseSchema>;
export type AgentChatsReadResponse = z.infer<typeof AgentChatsReadResponseSchema>;
export type AgentChatsSearchResponse = z.infer<typeof AgentChatsSearchResponseSchema>;
export type AgentChatsErrorCode = z.infer<typeof AgentChatsErrorCodeSchema>;
