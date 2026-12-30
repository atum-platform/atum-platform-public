import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";

export const PARTICIPANT_REFS_CONTRACT = "atum.participant-ref/1" as const;
export const PARTICIPANT_REFS_HEADER = "x-atum-participant-refs" as const;
const id = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu).transform(value => value.toLowerCase());

/** Existing IDs only. An app is qualified by its existing per-user installation. */
export const ParticipantRefSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("user"), id }).strict(),
  z.object({ kind: z.literal("assistant"), id }).strict(),
  z.object({ kind: z.literal("app"), id, app_installation_id: id }).strict(),
]);
export type ParticipantRef = z.infer<typeof ParticipantRefSchema>;

const displayName = z.string().trim().min(1).check(utf16Max(256));
const avatar = z.string().check(utf16Max(2048)).url().refine(value => {
  const url = new URL(value);
  return url.protocol === "https:" && !url.username && !url.password;
}).optional();
const owned = { id, display_name: displayName, owner_user_id: id, owner_display_name: displayName.optional(), avatar_url: avatar };

/** Server-authored, flat display metadata. It grants no invocation authority. */
export const ParticipantSnapshotSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("user"), id, display_name: displayName, avatar_url: avatar }).strict(),
  z.object({ kind: z.literal("assistant"), ...owned }).strict(),
  z.object({ kind: z.literal("app"), ...owned }).strict(),
]);
export type ParticipantSnapshot = z.infer<typeof ParticipantSnapshotSchema>;
