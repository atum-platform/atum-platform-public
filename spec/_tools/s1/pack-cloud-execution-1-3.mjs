// atum.cloud-execution/1.3 — a text amendment to atum.cloud-execution/1.2 that records migration
// 0209 (2026-10-08, one conversation per agent) in the contract. 0209 widened two shapes of the
// base without a pack: an `acquire`'s `readiness` may carry `agentConversation` (only `true`), and
// the owner's enrollment carries the derived boolean `conversationReady`. The Shell's own copy of
// the lease rule was not widened with it, so the 0.20 controller (which sends the key for every
// agent) got `400 invalid` on every acquire on 2026-10-11. The base's schemas stay as written, as
// /1.1 and /1.2 do: the chain's base is a text amendment, so the widening is given in text.

const BASE_DIR = "spec/cloud-execution/v1.2";

const AMENDMENTS = [
  { id: "A1", sections: ["§4.2", "§5"], change: "lease.request: an acquire's readiness may also carry agentConversation, whose only accepted value is the JSON boolean true (the controller runs the agent as one conversation, atum.agent-conversation/1); absent keeps the base meaning; false, null, a string, a number or any other readiness key is 400 {error:invalid}, at the Shell and in SQL alike; runtime-revision matching still reads only runtimeRevision, capabilities and definitionRevision; release is unchanged" },
  { id: "A2", sections: ["§3.1", "§3.2"], change: "enrollment.response and enrollment.list.response: every enrollment carries conversationReady, a boolean the platform derives and a client never sends; true only for a cloud enrollment that is active and trusted whose executor holds the agent's unexpired lease and whose latest lease attempt, made in that lease term, carried agentConversation true; false for an owner reader and for every absent, stale, released or mismatched case" },
];

export function buildCloudExecution13({ base }) {
  const b = base(BASE_DIR);
  const baseContract = b.contract ?? JSON.parse(b.files.get("contract.json").toString("utf8"));
  if (baseContract.contract_id !== "atum.cloud-execution" || baseContract.version !== "1.2") throw new Error(`${BASE_DIR} is not atum.cloud-execution/1.2`);
  const contract = {
    contract_id: "atum.cloud-execution", version: "1.3", status: "frozen",
    base: { contract: "atum.cloud-execution/1.2", path: BASE_DIR, sha256: b.digest,
      rule: "text amendment: the shapes, messages, invariants, state machines and fixtures of /1 (through /1.2) stay as written; A1 adds one optional readiness key to lease.request and A2 one derived field to the owner's enrollment, both given in text and both already served by migration 0209" },
    row: "one conversation per agent (Plan 7, migration 0209, 2026-10-08); recorded after the 0.20 controller rollback of 2026-10-11",
    amendments: AMENDMENTS,
    types: {}, directions: {}, messages: {}, invariants: [], state_machines: {},
  };
  return { dir: "spec/cloud-execution/v1.3", contract, fixtures: {}, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.3\`: one-conversation readiness on the lease and the enrollment (text amendment to \`/1.2\`)

- **Row:** ${c.row}. Authored on 2026-10-11.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`, which amends \`/1.1\` and through it the merged, frozen \`atum.cloud-execution/1\`. None of them is edited; this directory records the amendment beside them, and \`/1.1\`'s A1 to A4 and \`/1.2\`'s A1 to A6 still apply.
- **Shapes: widened in text.** Every type, message, invariant, state machine and fixture is the base's. The base's \`readiness\` and \`enrollment\` types are closed objects, so a validator built from \`/1\` alone refuses the two keys below; a consumer that validates these bodies must accept them as written here. Migration 0209 (2026-10-08) already serves both; this pack is the contract it lacked.
- **Status:** unmerged 1.3 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## A1. \`POST /lease\`: an acquire may say the agent runs as one conversation

An \`acquire\`'s \`readiness\` may carry one more key, \`agentConversation\`. Its only accepted value is the JSON boolean \`true\`: the controller runs this agent as one conversation (\`atum.agent-conversation/1\`). Absent keeps the base meaning (no claim). \`false\`, \`null\`, a string such as \`"true"\`, a number, or any other key in \`readiness\` is \`400 {"error":"invalid"}\`. The Shell's controller route and \`atum.cloud_controller_lease\` (0209) apply the same rule, so neither admits a body the other refuses.

The key is readiness, not eligibility: §5's runtime-revision match still reads only \`runtimeRevision\`, \`capabilities\` and \`definitionRevision\`, and \`upgrade_required\` is unchanged. A renewal (an \`acquire\` with its \`leaseToken\`) may carry it like a first acquire. \`release\` is unchanged: exactly \`operation\`, \`executorId\`, \`protocol\` and \`leaseToken\`, and no \`readiness\`.

## A2. The owner's enrollment says whether the agent is ready as one conversation

\`enrollment.response\` and every entry of \`enrollment.list.response\` carry \`conversationReady\`, a boolean. The platform derives it; an owner request never sends it. It is \`true\` only for an enrollment of kind \`cloud\` that is \`active\` and trusted, whose executor holds the agent's unexpired lease, and whose latest lease attempt was made in that lease term with \`readiness\` carrying \`agentConversation: true\` (A1). The platform keeps one attempt per executor, so a later renewal without the key turns it back to \`false\`. It is \`false\` for an owner reader, and whenever the lease is absent, expired, released, held by another executor, or was taken in a term without that claim. The readiness object itself stays private to the platform; owners see only this boolean. \`atum.agent-conversation/1.1\` A1 reads it before a cloud-capable agent's move.

## What does not change

Every other route, shape, state machine, error, bound and fixture of the base, and every conformance duty in its §13. Rolling 0209 back makes SQL refuse the key again and drops \`conversationReady\` (an older desktop reads its absence as \`false\`), so a controller must stop sending \`agentConversation\` before 0209 is rolled back. The amendments are also listed in \`contract.json\` \`amendments\`.
`;
}
