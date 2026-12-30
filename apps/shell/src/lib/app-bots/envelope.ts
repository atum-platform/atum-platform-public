import { createHash, createHmac } from "node:crypto";
import { canonicalJson, TurnMemoryRequestSchema, TurnMemoryV2RequestSchema, TurnRoomRequestSchema } from "@atum/protocol";

export interface BotTurnInput {
  v: 1; instance: string; room_id: string; event_id: string; event_ts: number;
  sender: string; sender_device: string;
  room: { kind: "direct" | "group"; member_count: number };
  invocation: { kind: "direct" | "mention" | "reply"; text: string };
  quote: { source: "bot" | "explicit"; event_id: string; text: string } | null;
  request_hash: string;
}
export interface FrozenBotTurn {
  turn_id: string; app_id: string; app_version_id: string; sender_principal: string;
  profile: "atum.turn-memory/1" | "atum.turn-memory/2" | "atum.turn-room/1";
  subject_id: string; installation_id: string; authority: "guest" | "linked" | null;
  guest_consent_at: string | null; link_epoch: number | null;
  locale: "vi" | "en"; display_name: string;
  conversation_id: string; memory_context_id: string | null;
  room_kind: "direct" | "group"; invocation_kind: "direct" | "mention" | "reply";
  quote_source: "bot" | "explicit" | null; quote_event_id: string | null;
  request_hash: string; envelope_sha256: string; dispatch_deadline: string; retrieval_enabled: boolean;
}
export const sha256 = (value: string) => createHash("sha256").update(value, "utf8").digest("hex");
export function botRequestHash(slug: string, input: BotTurnInput): string {
  return sha256(JSON.stringify(["atum.app-bot.turn/1", slug, input.room_id, input.event_id,
    input.sender, input.sender_device, input.room.kind, input.invocation.kind, input.invocation.text,
    input.quote === null ? null : [input.quote.source, input.quote.event_id, input.quote.text]]));
}
export function botUuid8(key: Uint8Array, message: string): string {
  if (key.byteLength !== 32) throw new Error("conversation_key_invalid");
  const bytes = createHmac("sha256", key).update(message, "utf8").digest().subarray(0, 16);
  bytes[6] = (bytes[6]! & 15) | 128; bytes[8] = (bytes[8]! & 63) | 128;
  const hex = bytes.toString("hex");
  return `${hex.slice(0,8)}-${hex.slice(8,12)}-${hex.slice(12,16)}-${hex.slice(16,20)}-${hex.slice(20)}`;
}
export function botEnvelope(frozen: FrozenBotTurn, input: BotTurnInput) {
  if (input.request_hash !== frozen.request_hash || input.room.kind !== frozen.room_kind
    || input.invocation.kind !== frozen.invocation_kind
    || (input.quote?.source ?? null) !== frozen.quote_source
    || (input.quote?.event_id ?? null) !== frozen.quote_event_id) throw new Error("turn_conflict");
  const subject = { subject_id: frozen.subject_id, installation_id: frozen.installation_id,
    locale: frozen.locale, display_name: frozen.display_name };
  const capabilities = { version: 1, enabled: [] };
  if (frozen.profile === "atum.turn-memory/1") return TurnMemoryRequestSchema.parse({ profile: frozen.profile, turn_id: frozen.turn_id,
      conversation_id: frozen.conversation_id, subject,
      message: { text: input.invocation.text, attachments: [] }, context: { channel: "atum", client: "desktop",
        capabilities, memory: { state: "not_supplied", context_id: frozen.memory_context_id, entries: [] }, handoff: null } });
  if (frozen.profile === "atum.turn-memory/2") return TurnMemoryV2RequestSchema.parse({
    profile: frozen.profile, turn_id: frozen.turn_id, conversation_id: frozen.conversation_id,
    subject: frozen.authority === "linked"
      ? { ...subject, authority: "linked", link_epoch: frozen.link_epoch }
      : { ...subject, authority: frozen.authority },
    message: { text: input.invocation.text, attachments: [] }, context: { channel: "atum", client: "desktop",
      capabilities, memory: { state: "not_supplied", context_id: frozen.memory_context_id, entries: [] }, handoff: null },
  });
  return TurnRoomRequestSchema.parse({ profile: frozen.profile, turn_id: frozen.turn_id,
      conversation_id: frozen.conversation_id, subject: { ...subject, link_epoch: frozen.link_epoch },
      invocation: { kind: frozen.invocation_kind, text: input.invocation.text },
      quote: input.quote === null ? null : { text: input.quote.text },
      context: { channel: "atum", client: "desktop", room: { policy: "addressed_only" }, capabilities } });
}
/** The ledger freezes all metadata, while request_hash separately binds readable text. */
export function botEnvelopeHash(envelope: ReturnType<typeof botEnvelope>): string {
  const metadata = structuredClone(envelope) as any;
  if (metadata.message) delete metadata.message.text;
  if (metadata.invocation) delete metadata.invocation.text;
  if (metadata.quote) delete metadata.quote.text;
  return sha256(canonicalJson(metadata));
}
