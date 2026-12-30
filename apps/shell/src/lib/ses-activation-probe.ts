/**
 * Operator-only SES activation probe (docs/operations/team-space-invite-mail.md, "Activation").
 *
 * It sends a fixed test message through the SAME sender code, credentials, From address and configuration set as
 * the invitation mail, but never touches the outbox, the cron or the pause: it cannot release a queued invitation,
 * and it addresses only the SES mailbox simulator. A recipient outside the allowlist refuses the whole run before
 * anything is sent. Pure of I/O (the CLI in scripts/ses-activation-probe.mjs supplies the environment and the
 * transport), so the guarantees are unit-tested.
 */
import { inviteMailConfiguration, sendInviteMail, type InviteMailConfiguration, type InviteMessage, type SendOutcome } from "./company-email-invitation-mail.ts";

/** https://docs.aws.amazon.com/ses/latest/dg/send-an-email-from-console.html (mailbox simulator). */
export const SIMULATOR_RECIPIENTS = Object.freeze([
  "success@simulator.amazonses.com",
  "bounce@simulator.amazonses.com",
  "ooto@simulator.amazonses.com",
  "complaint@simulator.amazonses.com",
  "suppressionlist@simulator.amazonses.com",
] as const);

export type ProbeRefusal = "probe_not_configured" | "probe_recipient_not_simulator" | "probe_no_recipients";

export class ProbeRefused extends Error {
  readonly reason: ProbeRefusal;
  constructor(reason: ProbeRefusal) { super(reason); this.reason = reason; }
}

export interface ProbeResult { recipient: string; outcome: SendOutcome["result"]; messageId: string | null }

/** Exact, case-sensitive match against the allowlist: no display names, no plus-tags, no extra addresses. */
export function validateProbeRecipients(recipients: readonly string[]): string[] {
  if (recipients.length === 0) throw new ProbeRefused("probe_no_recipients");
  const unique = [...new Set(recipients)];
  for (const recipient of unique) {
    if (!(SIMULATOR_RECIPIENTS as readonly string[]).includes(recipient)) throw new ProbeRefused("probe_recipient_not_simulator");
  }
  return unique;
}

export function probeMessage(recipient: string): InviteMessage {
  const text = "Atum SES activation test. This message is sent to the SES mailbox simulator and contains no link.";
  return { to: recipient, subject: "Atum SES activation test", text, html: `<p>${text}</p>` };
}

export async function runActivationProbe(input: {
  env: Record<string, string | undefined>;
  recipients: readonly string[];
  send?: (configuration: InviteMailConfiguration, message: InviteMessage) => Promise<SendOutcome>;
}): Promise<ProbeResult[]> {
  // Validate everything first: one bad recipient means nothing is sent.
  const recipients = validateProbeRecipients(input.recipients);
  const configuration = inviteMailConfiguration(input.env);
  if (configuration === null) throw new ProbeRefused("probe_not_configured");
  const send = input.send ?? sendInviteMail;
  const results: ProbeResult[] = [];
  for (const recipient of recipients) {
    const outcome = await send(configuration, probeMessage(recipient));
    results.push({ recipient, outcome: outcome.result, messageId: outcome.result === "sent" ? outcome.messageId : null });
  }
  return results;
}
