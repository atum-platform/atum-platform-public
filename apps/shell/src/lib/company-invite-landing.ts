import "server-only";

import { inviteLinkTokenDigest } from "./invite-link-digest.ts";
import { createServiceRoleClient } from "./supabase/service.ts";

/**
 * What the public /j page may learn about a bearer: whether it is a live share link, a live
 * email-bound invite, or unavailable. `unknown` means the lookup itself failed, which the page
 * must never present as "expired" (an error is not an answer).
 */
/** `contact` is a personal "join Atum" invitation (0558). */
export type InviteLanding = "share" | "email" | "contact" | "unavailable" | "unknown";

export async function inviteLanding(token: string, env: Record<string, string | undefined> = process.env): Promise<InviteLanding> {
  try {
    const digest = inviteLinkTokenDigest(token, env.ATUM_MATRIX_COMPANY_INVITE_LINK_PEPPER);
    const service = createServiceRoleClient();
    if (digest === null || !service) return "unknown";
    const { data, error } = await service.schema("atum").rpc("company_invite_link_landing", { p_token_digest: digest });
    if (error) return "unknown";
    const kind = (data as { schemaVersion?: number; kind?: string } | null)?.kind;
    if ((data as { schemaVersion?: number } | null)?.schemaVersion !== 1
      || !(kind === "share" || kind === "email" || kind === "unavailable")) return "unknown";
    if (kind !== "unavailable") return kind;
    const contact = await service.schema("atum").rpc("contact_invitation_landing", { p_token_digest: digest });
    if (contact.error) return "unknown";
    const answer = contact.data as { schemaVersion?: number; kind?: string } | null;
    return answer?.schemaVersion === 1 && (answer.kind === "contact" || answer.kind === "unavailable") ? answer.kind : "unknown";
  } catch { return "unknown"; }
}
