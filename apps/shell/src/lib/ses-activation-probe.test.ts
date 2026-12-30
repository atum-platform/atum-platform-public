import assert from "node:assert/strict";
import test from "node:test";

import { SIMULATOR_RECIPIENTS, ProbeRefused, probeMessage, runActivationProbe, validateProbeRecipients } from "./ses-activation-probe.ts";

const env = {
  ATUM_COMPANY_INVITE_MAIL_FROM: "Atum <invites@atumplatform.com>",
  ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID: "AKIAEXAMPLEEXAMPLE1",
  ATUM_COMPANY_INVITE_MAIL_SECRET_ACCESS_KEY: "example-secret-access-key-value-0000000000",
  ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: "atum-team-space-invites",
};
const refused = (reason: string) => (error: unknown) => error instanceof ProbeRefused && error.reason === reason;

test("only the five SES mailbox simulator addresses are accepted, exactly", () => {
  assert.deepEqual(validateProbeRecipients([...SIMULATOR_RECIPIENTS]), [...SIMULATOR_RECIPIENTS]);
  for (const bad of [
    "person@example.com", "success@simulator.amazonses.com.evil.example", "SUCCESS@simulator.amazonses.com",
    "success+x@simulator.amazonses.com", "Atum <success@simulator.amazonses.com>", " success@simulator.amazonses.com",
    "success@simulator.amazonses.com,person@example.com", "success@simulator.amazonses.com\nBcc: a@b.co", "",
    "bounce@sub.simulator.amazonses.com", "x@simulator.amazonses.com",
  ]) assert.throws(() => validateProbeRecipients([bad]), refused("probe_recipient_not_simulator"), bad);
  assert.throws(() => validateProbeRecipients([]), refused("probe_no_recipients"));
});

test("one bad recipient refuses the whole run before anything is sent", async () => {
  const sent: string[] = [];
  await assert.rejects(runActivationProbe({
    env, recipients: ["success@simulator.amazonses.com", "real.person@example.com"],
    send: async (_c, m) => { sent.push(m.to); return { result: "sent", messageId: "x" }; },
  }), refused("probe_recipient_not_simulator"));
  assert.deepEqual(sent, []);
});

test("it needs the same complete configuration as the sender, configuration set included", async () => {
  const sent: string[] = [];
  const send = async (_c: unknown, m: { to: string }) => { sent.push(m.to); return { result: "sent" as const, messageId: "x" }; };
  const { ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: _set, ...withoutSet } = env;
  for (const bad of [{}, withoutSet, { ...env, ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID: "" }]) {
    await assert.rejects(runActivationProbe({ env: bad, recipients: ["success@simulator.amazonses.com"], send }), refused("probe_not_configured"));
  }
  assert.deepEqual(sent, []);
});

test("it sends one fixed, link-free message per simulator address through the real configuration and reports ids only", async () => {
  const seen: Array<{ to: string; set: string; from: string; text: string }> = [];
  const results = await runActivationProbe({
    env, recipients: ["bounce@simulator.amazonses.com", "bounce@simulator.amazonses.com", "complaint@simulator.amazonses.com"],
    send: async (configuration, message) => {
      seen.push({ to: message.to, set: configuration.configurationSet, from: configuration.from, text: message.text });
      return { result: "sent", messageId: `id-${seen.length}` };
    },
  });
  assert.deepEqual(results, [
    { recipient: "bounce@simulator.amazonses.com", outcome: "sent", messageId: "id-1" },
    { recipient: "complaint@simulator.amazonses.com", outcome: "sent", messageId: "id-2" },
  ]);
  assert.ok(seen.every((row) => row.set === "atum-team-space-invites" && row.from === "Atum <invites@atumplatform.com>"));
  assert.ok(seen.every((row) => !/https?:|\/j#|atum:\/\//u.test(row.text)));
  assert.deepEqual(probeMessage("success@simulator.amazonses.com").subject, "Atum SES activation test");
});

test("a non-sent outcome carries no message id", async () => {
  const [row] = await runActivationProbe({ env, recipients: ["success@simulator.amazonses.com"], send: async () => ({ result: "rejected" }) });
  assert.deepEqual(row, { recipient: "success@simulator.amazonses.com", outcome: "rejected", messageId: null });
});
