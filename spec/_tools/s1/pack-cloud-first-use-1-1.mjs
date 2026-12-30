// atum.cloud-first-use/1.1 — a text amendment to the merged, hand-written atum.cloud-first-use/1 for cloud at
// sign-up (owner decision 2026-10-19: "everyone gets cloud access, right upon signup, by default"; platform
// migration 0246 and apps/shell cloud-signup.ts). Two additive facts the base's shapes cannot say: the
// POST /assistant request may carry the disclosure version the person was shown, and the default agent's row in
// GET /agents may carry the sign-up's honest outcome. `{}` stays a valid request, and every base shape, message,
// fixture and invariant is unchanged; the base README's "changing anything here is /2" is about changing a shape,
// which this does not do.

const BASE_DIR = "spec/cloud-first-use/v1";

export const SIGNUP_OUTCOMES = ["placed", "pending_trust", "capacity", "no_offer", "consent_mismatch"];

const AMENDMENTS = [
  { id: "A1", sections: ["§2"], change: "the POST /assistant request body is exactly {} (unchanged) or exactly {disclosureVersion}, a positive integer of at most 2147483647 and no other key; any other body is 400. The response is bootstrap.response whatever happens after provisioning" },
  { id: "A2", sections: ["§2", "§3"], change: "with {disclosureVersion}, after the starter grant the platform also signs the default agent up for the cloud: only an agent that is the owner's default, answers local and has never had an executor of any kind; it accepts the one open trial when the disclosure version equals the trial terms' disclosureVersion from the same status read, creates the kind cloud enrollment, writes the agent's platform definition only if none exists, lets the controller create its room, and once the enrollment is active and trusted switches the agent's answering to cloud. Every step is idempotent and none can fail provisioning; with {} nothing of this happens" },
  { id: "A3", sections: ["§3"], change: "a disclosure version that differs from the one on offer accepts nothing, creates nothing and leaves the account Mac-first, outcome consent_mismatch; consent is never implied by a read or by an older request" },
  { id: "A4", sections: ["§2"], change: "GET /agents: the default agent's row may carry the optional string cloud_signup, one of placed, pending_trust, capacity, no_offer, consent_mismatch, only while that agent still answers local and the platform has an answer for it; absent otherwise, and a consumer ignores a value it does not know. pending_trust means getting ready, capacity means no seat right now (retried on a later sign-in), no_offer means there is no trial to start. The answering field, not this one, says where the agent answers" },
  { id: "A5", sections: ["§2"], change: "while the default agent answers local and a sign-up is waiting for the controller to trust its enrollment, every GET /agents read past a 20 second interval retries the answering switch (idempotent, expected mode local), so a client that only waits gets the cloud assistant without relaunching or re-consenting" },
];

export function buildCloudFirstUse11({ base }) {
  const b = base(BASE_DIR);
  const baseContract = b.contract ?? JSON.parse(b.files.get("contract.json").toString("utf8"));
  if (baseContract.contract_id !== "atum.cloud-first-use" || String(baseContract.version) !== "1") throw new Error(`${BASE_DIR} is not atum.cloud-first-use/1`);
  const contract = {
    contract_id: "atum.cloud-first-use", version: "1.1", status: "frozen",
    base: { contract: "atum.cloud-first-use/1", path: BASE_DIR, sha256: b.digest,
      rule: "text amendment: the shapes, messages, invariants, state machines and fixtures of /1 stay as written; A1 and A2 widen the POST /assistant request from {} to {} or {disclosureVersion}, A4 adds one optional string to the default agent's row, which the base's agent row (additional keys allowed) already admits" },
    row: "cloud at sign-up (owner, 2026-10-19), migration 0246",
    outcomes: SIGNUP_OUTCOMES,
    amendments: AMENDMENTS,
    types: {}, directions: {}, messages: {}, invariants: [], state_machines: {},
  };
  return { dir: "spec/cloud-first-use/v1.1", contract, fixtures: {}, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-first-use/1.1\`: cloud at sign-up (text amendment to \`/1\`)

- **Row:** ${c.row}. Authored on 2026-10-19 on the platform's \`feat/cloud-at-signup\` branch.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. It is not edited; this directory records the amendment beside it.
- **Shapes: as written.** Every type, message, invariant, state machine and fixture is the base's. \`POST /assistant\` with \`{}\` is exactly today's operation and \`bootstrap.response\` is its only response. The base's agent entry already allows additional keys, so a row with \`cloud_signup\` validates against \`/1\`.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## A1. The request

\`POST /assistant\` takes \`{}\` or \`{"disclosureVersion": n}\`: \`n\` the cloud disclosure version the person was shown, a positive integer of at most 2147483647. Any other key, type or range is \`400\`. The response is \`bootstrap.response\`, never extended.

## A2. What \`{disclosureVersion}\` does

After provisioning and the starter grant, and only for the owner's default agent while it answers \`local\` and has never had an executor (a Mac that is already set up is left alone), the platform:

1. accepts the open trial when \`n\` equals \`trial.terms.disclosureVersion\` of the same \`GET /cloud/status\` read (A3), or does nothing when access is already trial or paid;
2. writes the agent's platform definition (the primary assistant's own persona under the name it goes by — the desktop's exact bytes — and the model policy's own alias) only when none exists;
3. creates the \`cloud\` enrollment and lets the controller create the agent's room;
4. when the controller has made the enrollment \`active\` and \`trusted\`, switches the agent's answering to \`cloud\`.

Each step is idempotent under the same request, none can fail provisioning, and a refusal leaves the agent answering on the Mac.

## A3. Consent

The disclosure the person saw must be the one on offer. A different version accepts nothing and creates nothing: the outcome is \`consent_mismatch\` and the account keeps working Mac-first. A read, an older request or the absence of \`disclosureVersion\` never implies consent.

## A4. The outcome on the agent's row

\`GET /agents\`: the default agent's row may carry \`cloud_signup\`, one of ${c.outcomes.map((o) => `\`${o}\``).join(", ")}.

| Value | Say | Meaning |
|---|---|---|
| \`placed\` | your assistant is in the cloud | the switch landed (the row then answers \`cloud\`) |
| \`pending_trust\` | getting ready | the enrollment exists; the controller has not trusted it yet |
| \`capacity\` | no seat right now | the controller is full; retried by a later sign-in |
| \`no_offer\` | none | there is no trial to start (no open offer, declined, used or not startable) |
| \`consent_mismatch\` | none | the disclosure shown was not the one on offer, or consent was refused |

The field appears only while the agent answers \`local\` and the platform has an answer; it is best effort and absent otherwise. A consumer ignores a value it does not know, and reads \`answering\`, not this field, to learn where the agent answers.

## A5. Retry

While the default agent answers \`local\` and a sign-up is waiting, every \`GET /agents\` read past a 20 second interval retries the answering switch (idempotent: expected mode \`local\`), so a phone that only waits gets the cloud assistant without relaunching.
`;
}
