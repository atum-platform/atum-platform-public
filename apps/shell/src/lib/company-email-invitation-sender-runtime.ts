import "server-only";

import { randomUUID } from "node:crypto";

import { inviteMailConfiguration, sendInviteMail } from "./company-email-invitation-mail.ts";
import { companyEmailInvitationSender, type InviteMailAuthority, type InviteMailItem } from "./company-email-invitation-sender.ts";
import { publicSiteOrigin } from "./hostnames.ts";
import { isWellFormedEncryptionKey, openEnvelope } from "./matrix-company-email-invitations.ts";
import { createServiceRoleClient } from "./supabase/service.ts";

/** Closed codes the cron route may surface; the runtime never throws anything else to the operator. */
export const INVITE_MAIL_OPERATOR_ERRORS = ["invite_mail_encryption_key_invalid"] as const;

/**
 * Returns null when the sender is not configured, so the cron stays quiet before SES is wired.
 * A key that is present but malformed is an operator error, not "not configured": it throws
 * BEFORE anything is claimed, so no row is touched and mail resumes once the key is fixed.
 */
export function runCompanyEmailInvitationSender(env: Record<string, string | undefined> = process.env) {
  return runInvitationSender("company_email_invitation_deliver", env);
}

/** Personal "join Atum" invitations (0558): the same sender, keys and SES identity, its own outbox. */
export function runContactEmailInvitationSender(env: Record<string, string | undefined> = process.env) {
  return runInvitationSender("contact_invitation_deliver", env);
}

function runInvitationSender(prefix: "company_email_invitation_deliver" | "contact_invitation_deliver",
  env: Record<string, string | undefined>) {
  const configuration = inviteMailConfiguration(env);
  const key = env.ATUM_MATRIX_COMPANY_EMAIL_INVITATION_KEY;
  const service = createServiceRoleClient();
  if (!configuration || !key || !service) return null;
  if (!isWellFormedEncryptionKey(key)) throw new Error("invite_mail_encryption_key_invalid");
  const rpc = async (name: string, args: Record<string, unknown>) => {
    const { data, error } = await service.schema("atum").rpc(name, args);
    if (error) throw new Error("invite_mail_store_unavailable");
    return data;
  };
  const authority: InviteMailAuthority = {
    async claim(workerId, limit) {
      const value = await rpc(`${prefix}_claim`, { p_worker: workerId, p_limit: limit }) as
        { schemaVersion?: number; items?: (InviteMailItem & { inviterName?: string })[] } | null;
      if (value?.schemaVersion !== 1 || !Array.isArray(value.items)) throw new Error("invite_mail_claim_invalid");
      // A contact item names its inviter; the mail builder reads it where a company's name goes.
      return value.items.map(({ inviterName, ...item }) =>
        item.kind === "contact" ? { ...item, companyName: inviterName ?? "" } : item);
    },
    async begin(workerId, outboxId) {
      return (await rpc(`${prefix}_begin`, { p_worker: workerId, p_outbox: outboxId })) === true;
    },
    async finish(workerId, outboxId, outcome) {
      await rpc(`${prefix}_finish`, { p_worker: workerId, p_outbox: outboxId, p_outcome: outcome });
    },
  };
  return companyEmailInvitationSender({
    authority,
    open: (label, sealed) => openEnvelope(label, sealed, key),
    send: (message) => sendInviteMail(configuration, message),
    origin: publicSiteOrigin(env),
    workerId: randomUUID(),
  });
}
