// atum.agent-lifecycle/1.1 — a text amendment to the merged, hand-written atum.agent-lifecycle/1 for agents created
// later (owner decision 2026-10-19: "everyone gets cloud access, right upon signup, by default", and agents created
// afterwards must behave the same; slice C2; apps/shell cloud-agent-create.ts). The Mac creates agents with
// POST /agents, not with the phone's /agents/lifecycle: this records that POST /agents may ask for the same cloud
// placement and say what happened. Nothing in /1 changes: its routes, shapes, messages and fixtures stay as written,
// and a POST /agents without the new key is today's request. No migration: the placement is /1's own lifecycle.

const BASE_DIR = "spec/agent-lifecycle/v1";

export const AGENT_PLACEMENTS = ["placed", "pending_trust", "capacity", "no_access", "consent_mismatch"];
export const AGENT_CREATE_OWNER_DEVICE = "atum-agent-create";

const AMENDMENTS = [
  { id: "A1", sections: ["routes"], change: "POST /agents (create another agent, 0146): the request body is exactly {requestId, displayName} (unchanged) or exactly {requestId, displayName, disclosureVersion}, a positive integer of at most 2147483647 and no other key; any other body is 400" },
  { id: "A2", sections: ["routes"], change: "with disclosureVersion, while the cloud is on and the lifecycle capability of /1 says available and its disclosureVersion equals the request's, the platform runs /1's own composition under the request's UUID with owner device atum-agent-create before it answers: identity, default definition, cloud enrollment, controller-made room, and the answering switch once the controller has made the enrollment active and trusted. Creating an agent never starts a trial; an account without trial or paid access is Mac-run. Without disclosureVersion, with the cloud off, or for the browser adapter, none of this happens" },
  { id: "A3", sections: ["routes"], change: "the response is the existing agent entry and may add the optional string cloud_placement, one of placed, pending_trust, capacity, no_access, consent_mismatch. placed and pending_trust: the platform owns where this agent answers and a client sets up no local executor, room or definition for it. capacity, no_access and consent_mismatch: the agent was made exactly as today and answers on the Mac; the value says why. The field is absent when disclosureVersion is absent, the cloud is off, or there is nothing honest to say; a consumer ignores a value it does not know" },
  { id: "A4", sections: ["routes"], change: "POST /agents stays idempotent per requestId: a repeat resumes /1's lifecycle for that UUID and answers the same agent with the placement it has reached, whatever capacity or access look like by then. A refusal after the agent exists leaves a Mac-run agent with no enrollment, never a cloud enrollment without its agent" },
  { id: "A5", sections: ["routes"], change: "GET /agents: rows are unchanged. While an agent placed this way still answers local, every read past a 20 second interval retries the answering switch once the controller has trusted its enrollment (idempotent, expected mode local), so a client that only waits sees answering become cloud" },
];

export function buildAgentLifecycle11({ base }) {
  const b = base(BASE_DIR);
  const baseContract = b.contract ?? JSON.parse(b.files.get("contract.json").toString("utf8"));
  if (baseContract.contract_id !== "atum.agent-lifecycle" || String(baseContract.version) !== "1") throw new Error(`${BASE_DIR} is not atum.agent-lifecycle/1`);
  const contract = {
    contract_id: "atum.agent-lifecycle", version: "1.1", status: "frozen",
    base: { contract: "atum.agent-lifecycle/1", path: BASE_DIR, sha256: b.digest,
      rule: "text amendment: the routes, shapes, messages, invariants and fixtures of /1 stay as written; A1 widens POST /agents from two keys to two or three, A3 adds one optional string to its response, which the agent entry (additional keys allowed) already admits" },
    row: "agents created later (owner, 2026-10-19), slice C2",
    placements: AGENT_PLACEMENTS,
    ownerDevice: AGENT_CREATE_OWNER_DEVICE,
    amendments: AMENDMENTS,
    types: {}, directions: {}, messages: {}, invariants: [], state_machines: {},
  };
  return { dir: "spec/agent-lifecycle/v1.1", contract, fixtures: {}, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.agent-lifecycle/1.1\`: agents created later (text amendment to \`/1\`)

- **Row:** ${c.row}. Authored on 2026-10-20 on the platform's \`feat/agents-created-in-cloud\` branch.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. It is not edited; this directory records the amendment beside it.
- **Shapes: as written.** Every route, type, message, invariant and fixture is \`/1\`'s. \`POST /agents\` with its two keys is exactly today's operation. The phone is unaffected: it creates through \`/agents/lifecycle\`, which this does not touch.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## A1. The request

\`POST /agents\` takes \`{"requestId": uuid, "displayName": string}\` or the same plus \`"disclosureVersion": n\`: \`n\` the cloud disclosure version the person was shown, a positive integer of at most 2147483647. Any other key, type or range is \`400\`.

## A2. What \`disclosureVersion\` does

When the cloud is on, the lifecycle capability of \`/1\` is \`available\` and its \`disclosureVersion\` equals \`n\`, the platform runs the composition of \`/1\` under the request's UUID, with owner device \`${c.ownerDevice}\`, before it answers:

1. the agent's identity (the existing idempotent create);
2. its default definition when none exists (a client's own persona write, fenced by revision, still lands afterwards);
3. the \`cloud\` enrollment, bound to the request;
4. the controller's room bootstrap;
5. the answering switch to \`cloud\`, once the controller has made the enrollment \`active\` and \`trusted\` (later reads finish it, A5).

Creating an agent starts no trial: access is the account's trial or paid access from sign-up. Any other account, a missing \`n\`, the cloud off and the browser adapter all get today's Mac-run agent.

## A3. The answer

The agent entry, plus optionally \`cloud_placement\`:

| Value | Say | A client |
|---|---|---|
| \`placed\` | in the cloud | sets up no local executor, room or definition for it |
| \`pending_trust\` | getting ready | the same; the platform finishes the switch |
| \`capacity\` | no seat right now | the agent answers on the Mac, as today |
| \`no_access\` | none | the same |
| \`consent_mismatch\` | none | the same; the disclosure shown is not the active one |

Absent when \`disclosureVersion\` is absent, the cloud is off, or there is nothing honest to say. A consumer ignores a value it does not know and reads \`answering\` on \`GET /agents\`, not this field, to learn where the agent answers.

## A4. Repeat and refusal

A repeat of the same \`requestId\` resumes \`/1\`'s lifecycle for that UUID and answers the same agent with the placement it has reached, whatever capacity or access look like by then. A refusal after the agent exists (a seat taken in between) leaves an ordinary Mac-run agent with no enrollment; an error that is not a refusal fails the request and the same request resumes.

## A5. Retry on read

While an agent placed this way still answers \`local\`, every \`GET /agents\` read past a 20 second interval retries the answering switch once the controller has trusted its enrollment (idempotent: expected mode \`local\`).
`;
}
