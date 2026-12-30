import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";

export type TurnContextPolicy = "owner_only" | "addressed_only";

/**
 * Private context requires a positively identified, normal owner/app pair.
 * Read the parent and its complete membership in one statement. In particular,
 * do not filter departed rows: neither departure nor a failed lookup can turn
 * a shared conversation into an owner's private conversation.
 *
 * `*` deliberately reads a future server-owned kind without requiring the G1
 * migration to precede this privacy fix. Legacy rows are authorized by their
 * immutable creator + specialist binding and exact membership, not by the
 * absence of a group marker. Unknown kinds never authorize private context.
 */
export async function loadTurnContextPolicy(
  service: SupabaseClient,
  input: { conversationId: string; userId: string; specialist: string },
): Promise<TurnContextPolicy | "unavailable"> {
  try {
    const { data, error } = await service.schema("atum").from("conversations")
      .select("*, conversation_participants(*)")
      .eq("id", input.conversationId).maybeSingle();
    if (error) return "unavailable";
    if (!data || data.mode !== "normal" || data.user_id !== input.userId
      || data.specialist !== input.specialist
      || (data.kind != null && data.kind !== "specialist")) return "addressed_only";
    const members = data.conversation_participants;
    if (!Array.isArray(members) || members.length !== 2) return "addressed_only";
    const owner = members.find((member) => member.participant_type === "user"
      && member.user_id === input.userId && member.specialist === null && member.left_at == null);
    const app = members.find((member) => member.participant_type === "specialist"
      && member.specialist === input.specialist && member.user_id === null && member.left_at == null);
    return owner && app ? "owner_only" : "addressed_only";
  } catch {
    return "unavailable";
  }
}
