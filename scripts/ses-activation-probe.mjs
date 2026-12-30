#!/usr/bin/env node
// Operator-only SES activation probe. Sends a fixed no-link test message to the SES MAILBOX SIMULATOR through the
// same sender code, From address and configuration set as the invitation mail, with the mailer's own credentials.
// It does not read or write the outbox, does not call the cron and does not change the pause: a queued invitation
// can never be released by it. Anything but a simulator address is refused before any send.
//
//   node --experimental-strip-types scripts/ses-activation-probe.mjs \
//     --credentials-file <dir>/key.json --from 'Atum <invites@atumplatform.com>' \
//     --configuration-set atum-team-space-invites [--region ap-southeast-1] <simulator address>...
//
// The credentials file is the JSON `aws iam create-access-key` printed (mode 600, written by
// scripts/ses-install-mailer-key.sh). Secrets are read into this process only and never printed.
import { readFileSync, statSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
const { ProbeRefused, runActivationProbe } = await import(join(here, "../apps/shell/src/lib/ses-activation-probe.ts"));

const args = process.argv.slice(2);
const flags = {};
const recipients = [];
for (let i = 0; i < args.length; i += 1) {
  if (args[i].startsWith("--")) flags[args[i].slice(2)] = args[++i];
  else recipients.push(args[i]);
}
const fail = (message) => { console.error(message); process.exit(2); };
if (!flags["credentials-file"] || !flags.from || !flags["configuration-set"]) fail("usage: --credentials-file F --from ADDRESS --configuration-set NAME [--region R] <simulator address>...");
let mode;
try { mode = statSync(flags["credentials-file"]).mode; } catch { fail("credentials file not found"); }
if ((mode & 0o077) !== 0) fail("refusing: the credentials file must be mode 600");
let key;
try { key = JSON.parse(readFileSync(flags["credentials-file"], "utf8")).AccessKey; } catch { fail("credentials file is not create-access-key JSON"); }
if (!key?.AccessKeyId || !key?.SecretAccessKey) fail("credentials file has no access key");

const env = {
  ATUM_COMPANY_INVITE_MAIL_FROM: flags.from,
  ATUM_COMPANY_INVITE_MAIL_REGION: flags.region ?? "ap-southeast-1",
  ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID: key.AccessKeyId,
  ATUM_COMPANY_INVITE_MAIL_SECRET_ACCESS_KEY: key.SecretAccessKey,
  ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: flags["configuration-set"],
};
try {
  for (const row of await runActivationProbe({ env, recipients })) {
    console.log(`${row.recipient}\t${row.outcome}\t${row.messageId ?? "-"}`);
  }
} catch (error) {
  if (error instanceof ProbeRefused) fail(`refused: ${error.reason}`);
  fail("probe failed");
}
