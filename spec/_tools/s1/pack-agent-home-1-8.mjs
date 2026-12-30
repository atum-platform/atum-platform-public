// atum.agent-home/1.8 — occurrence-only silent delivery over the current 1.7 home line.
// Existing delivered commit variants stay byte-for-byte valid and continue to require an outbox.
import { buildAgentHome17 } from "./pack-agent-home-1-7.mjs";
import { registerIntro } from "./readme.mjs";

const BASE_DIR = "spec/agent-home/v1.7";

export function buildAgentHome18({ base }) {
  const v17 = buildAgentHome17({ base });
  const contract = structuredClone(v17.contract);
  if (contract.contract_id !== "atum.agent-home" || contract.version !== "1.7")
    throw new Error(`${BASE_DIR} is not atum.agent-home/1.7`);

  contract.version = "1.8";
  contract.base = {
    contract: "atum.agent-home/1.7",
    path: BASE_DIR,
    sha256: base(BASE_DIR).digest,
    rule: "additive: every 1.7 type, message, invariant, machine and fixture is carried unchanged; agent.commit.request adds one strict occurrence-only silent variant",
  };
  contract.row = "Background follow-up sweep: useful routine occurrences may complete without Matrix delivery";

  const deliveredOccurrence = contract.messages["agent.commit.request"].schema.anyOf[1];
  const silentOccurrence = structuredClone(deliveredOccurrence);
  delete silentOccurrence.required.outbox;
  silentOccurrence.required.outcome = { const: "answered" };
  silentOccurrence.required.delivery = { const: "silent" };
  contract.messages["agent.commit.request"].schema.anyOf.push(silentOccurrence);
  contract.amendments = [
    ...(contract.amendments ?? []),
    {
      id: "A14",
      sections: ["agent.commit.request", "queue_item", "outbox_row"],
      change: "commit adds exactly one occurrence-only variant: occurrenceId, outcome answered and delivery silent, with no outbox. It is invalid for Matrix turns, follow-ups, any non-answered outcome, or any request carrying outbox. In one transaction it completes the occurrence as answered, advances the optional home exactly as delivered commit does, records the delivery disposition, and moves the queue item to done/answered without creating an outbox row or requiring published. Replay returns the original transactionId and homeGeneration; changing delivered versus silent conflicts. Billing remains answered. Controller requirement: a silent commit refused with matrix_conflict/wrong_state (stale term, stopped or already-ended occurrence) leaves the queue item dispatched and must never be dropped; the controller falls back to an ordinary delivered commit or its existing stop/uncertain handling",
    },
  ];

  const fixtures = structuredClone(v17.fixtures);
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const delivered = structuredClone(fixtures["fixtures/commit-occurrence.request.json"].value);
  const { outbox: _outbox, ...silent } = delivered;
  silent.delivery = "silent";
  silent.outcome = "answered";
  add("commit-occurrence-silent.request.json", "agent.commit.request", silent);
  add("commit-occurrence-silent-with-outbox.request.json", "agent.commit.request", { ...silent, outbox: delivered.outbox }, "reject", "variant");
  add("commit-occurrence-silent-stopped.request.json", "agent.commit.request", { ...silent, outcome: "stopped" }, "reject", "variant");
  const { occurrenceId: _occurrence, ...silentWithoutOccurrence } = silent;
  add("commit-turn-silent.request.json", "agent.commit.request", { ...silentWithoutOccurrence, invocationId: delivered.occurrenceId }, "reject", "variant");
  const { delivery: _delivery, ...silentWithoutDisposition } = silent;
  add("commit-occurrence-without-outbox.request.json", "agent.commit.request", silentWithoutDisposition, "reject", "variant");

  return { dir: "spec/agent-home/v1.8", carriesBase: BASE_DIR, contract, fixtures };
}

registerIntro("atum.agent-home/1.8", {
  title: "`atum.agent-home/1.8`: silent delivery for answered routine occurrences",
  meta: c => [
    `- **Row:** ${c.row}. Owner-approved on 2026-10-24.`,
    `- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every 1.7 fixture is carried byte-for-byte.`,
    "- **Provider:** DA agent-home transaction. **Consumer:** cloud controller after explicit profile negotiation.",
    "- **Checked by:** the S1 author drift check, both contract-pack checkers and `packages/protocol/test/agent-home-1.8.test.ts`.",
  ],
  summary: [
    "Routine work can be useful without producing a Matrix message. The run is still answered; only its delivery disposition is silent.",
  ],
  sections: [
    ["1. Strict commit union", [
      "The existing delivered commit forms are unchanged and require `outbox`. The new form requires `occurrenceId`, `outcome: \"answered\"` and `delivery: \"silent\"`, and forbids `outbox`. It is invalid for ordinary Matrix turns, follow-ups and every non-answered outcome.",
    ]],
    ["2. Atomicity, replay and accounting", [
      "Silent commit completes the occurrence, advances the optional home pointer, records the disposition and finishes the queue item in the same transaction. It creates no outbox row and needs no `published` call. A same-disposition replay returns the original transaction and home generation; a delivered/silent mismatch conflicts.",
      "The occurrence outcome remains `answered`, so existing answered billing and routine-history semantics are unchanged. Routine-run reads expose `deliveryDisposition` when the platform recorded one.",
    ]],
    ["3. Controller requirement: a refused silent commit is never dropped", [
      "A silent commit can be refused after the run produced its result: a stale lease token or lease generation, a wrong `expectedGeneration`, an occurrence the watchdog already ended `uncertain`, or an owner Stop. The platform then changes nothing and the queue item stays dispatched. On `matrix_conflict` / `wrong_state` the controller MUST fall back to an ordinary delivered commit (with its outbox) or to its existing stop/uncertain handling; it MUST NOT drop the run or treat the refusal as success.",
      "A silent completion also ends the occurrence's invocation claim window at commit time, so the unpublished completion is not counted as busy by the cloud-to-Mac move checks.",
    ]],
    ["4. Negotiation and rollout", [
      "A controller sends the new variant only after negotiating exact profile `atum.agent-home/1.8`. Platform migration 0275 lands before controller activation. Older controllers keep sending the unchanged delivered form and remain compatible.",
    ]],
  ],
});
