/**
 * Cron worker that delivers queued Team Space invitation mail.
 *
 * Shape follows the private-CoS erasure worker: a database `authority` (service-role RPCs) and a
 * `mailer`, both injected. Delivery is at-most-once per attempt: `begin` commits a durable marker
 * before the provider call, so a crash between the call and `finish` leaves an attempt the
 * database later records as `unconfirmed` and never resends. The worker never logs the address,
 * the join link or a provider response; it returns aggregate counts only.
 *
 * A sealed value that cannot be opened is NOT a property of the mail: with a well-formed key it
 * means the key is wrong (rotation, wrong environment) or one row is damaged. Either way nothing
 * was sent and nothing may be destroyed, so the row is `defer`red (kept queued, ciphertext intact,
 * claim not counted) and the sweep reports `deferred` so the cron route can raise an operator-visible
 * error. Sending resumes by itself once the key is fixed.
 */
import { randomUUID } from "node:crypto";

import { buildInviteMail, type InviteMessage, type SendOutcome } from "./company-email-invitation-mail.ts";

export interface InviteMailItem {
  outboxId: string;
  kind: "invite" | "notice" | "contact";
  locale: "vi" | "en";
  /** The company's name; for `contact`, the inviter's @name (may be empty). */
  companyName: string;
  expiresAt: number;
  recipientCiphertext: string;
  tokenCiphertext: string | null;
}

export interface InviteMailAuthority {
  claim(workerId: string, limit: number): Promise<InviteMailItem[]>;
  /** False when the lease was lost or the attempt was already begun: do not send. */
  begin(workerId: string, outboxId: string): Promise<boolean>;
  finish(workerId: string, outboxId: string, outcome: SendOutcome): Promise<void>;
}

export interface InviteMailSweepResult {
  claimed: number; sent: number; retried: number; rejected: number; unconfirmed: number; skipped: number;
  /** Rows whose sealed values could not be opened; left queued and intact. Non-zero means operator action. */
  deferred: number;
}

export async function companyEmailInvitationSender(input: {
  authority: InviteMailAuthority;
  /** Opens a sealed value; throws if it cannot be authenticated. */
  open(label: "recipient" | "token", sealed: string): string;
  send(message: InviteMessage): Promise<SendOutcome>;
  /** First-party origin, no trailing slash. */
  origin: string;
  workerId?: string;
  limit?: number;
  now?: () => number;
}): Promise<InviteMailSweepResult> {
  const workerId = input.workerId ?? randomUUID();
  const now = input.now ?? Date.now;
  const result: InviteMailSweepResult = { claimed: 0, sent: 0, retried: 0, rejected: 0, unconfirmed: 0, skipped: 0, deferred: 0 };
  const items = await input.authority.claim(workerId, input.limit ?? 5);
  result.claimed = items.length;
  for (const item of items) {
    // Phase 1 - prepare. A sealed value that cannot be opened is deferred (see above), never terminal.
    let message: InviteMessage | null = null;
    try {
      const to = input.open("recipient", item.recipientCiphertext);
      let joinUrl: string | null = null;
      if (item.kind !== "notice") {
        if (item.tokenCiphertext === null) throw new Error("invite_mail_token_missing");
        // The token rides in the URL fragment: a browser never sends it to the server, so it cannot
        // reach a hosting access log. The /j page reads it client-side.
        joinUrl = `${input.origin}/j#${input.open("token", item.tokenCiphertext)}`;
      }
      const days = Math.max(1, Math.round((item.expiresAt * 1000 - now()) / 86_400_000));
      message = {
        to, ...buildInviteMail({
          kind: item.kind, locale: item.locale, companyName: item.companyName, joinUrl,
          downloadUrl: `${input.origin}/download`, validDays: item.kind !== "notice" ? days : null,
        }),
      };
    } catch { message = null; }

    let outcome: SendOutcome;
    if (message === null) {
      outcome = { result: "defer" };
    } else {
      // Phase 2 - fence. If the fence cannot be written, nothing was sent: leave the lease to expire.
      try {
        if (!(await input.authority.begin(workerId, item.outboxId))) { result.skipped += 1; continue; }
      } catch { result.skipped += 1; continue; }
      // Phase 3 - send. From here the outcome may be unknowable; a throw is exactly that.
      try { outcome = await input.send(message); } catch { outcome = { result: "unconfirmed" }; }
    }
    try {
      await input.authority.finish(workerId, item.outboxId, outcome);
    } catch {
      // Left unrecorded on purpose: the lease expires and the database treats it as unconfirmed.
      result.skipped += 1;
      continue;
    }
    if (outcome.result === "sent") result.sent += 1;
    else if (outcome.result === "retry") result.retried += 1;
    else if (outcome.result === "rejected") result.rejected += 1;
    else if (outcome.result === "defer") result.deferred += 1;
    else result.unconfirmed += 1;
  }
  return result;
}
