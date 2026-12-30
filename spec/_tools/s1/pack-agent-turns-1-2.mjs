// atum.agent-turns/1.2 — a text amendment to the merged, frozen atum.agent-turns/1.1 (and through it
// atum.agent-turns/1). Reliability program R3 (owner, 2026-10-17: a turn that ends without an answer
// is resumed or said once, never silence). The turn ledger gains one transition, dispatched ->
// claimed, and one operation on the existing invocations route, `requeue`, so the executor that holds
// a spent fence can queue the message again and say what the spent run is known to have done.
// Migration 0237. No shape of /1 or /1.1 changes; the wire is given in text.

const BASE_DIR = "spec/agent-turns/v1.1";

const AMENDMENTS = [
  { id: "A1", sections: ["turn_ledger"], change: "the turn ledger gains the transition dispatched -> claimed on the event requeue: the executor holding the spent fence queues the message again under a new fence; it can happen at most twice per message (a third attempt is refused), only while the row is dispatched and has no transaction or published answer" },
  { id: "A2", sections: ["routes"], change: "POST /api/matrix/v1/.../invocations accepts operation requeue with the binding (roomId, eventId, requestHash, senderDevice, executorId), invocationId = the spent fence, effect in none | read_only | side_effect_possible, and tools = at most 12 tool names matching ^[A-Za-z0-9_.:/-]{1,64}$ (names only, no arguments, no content); effect and tools are refused on every other operation; the response is the usual grant with state claimed, the new fence as invocationId and an expiresAt already past" },
  { id: "A3", sections: ["routes"], change: "once a message has been requeued, every grant of the invocation route and every recover read returns resume: {attempt (1 or 2), effect, tools} of the latest requeue; a never-requeued message has no resume key" },
  { id: "A4", sections: ["routes"], change: "requeue needs the executor to be active and unexpired but NOT to hold the agent's lease, and it resets the row's admission and lease token so the next claim, by any executor under any admission, takes it; the spent fence can no longer dispatch, complete, publish or requeue" },
  { id: "A5", sections: ["routes"], change: "requeue is refused with matrix_denied for a row that is not dispatched, whose fence or executor is not the caller's, that has a transaction or published answer, that belongs to a cloud executor, an app proxy, a named-agent task or a group turn, or that has already been requeued twice; for an agent that answers in the cloud every operation including requeue stays denied; a malformed effect or tools is matrix_invalid" },
  { id: "A6", sections: ["client_turn"], change: "a client that cannot requeue (refused, unavailable, an older platform) treats the message as not queued and tells the owner once; it never guesses and never runs the message again without a queued claim" },
];

export function buildAgentTurns12({ base }) {
  const b = base(BASE_DIR);
  const baseContract = b.contract ?? JSON.parse(b.files.get("contract.json").toString("utf8"));
  if (baseContract.contract_id !== "atum.agent-turns" || baseContract.version !== "1.1") throw new Error(`${BASE_DIR} is not atum.agent-turns/1.1`);
  const contract = {
    contract_id: "atum.agent-turns", version: "1.2", status: "frozen",
    base: { contract: "atum.agent-turns/1.1", path: BASE_DIR, sha256: b.digest,
      rule: "text amendment: the shapes, messages, invariants, state machines and fixtures of /1 and /1.1 stay as written; A1 adds one ledger transition and A2 to A5 one operation of the invocations route, given in text" },
    row: "Reliability program R3 (owner, 2026-10-17: a turn that ends without an answer is resumed, not refused), migration 0237",
    amendments: AMENDMENTS,
    types: {}, directions: {}, messages: {}, invariants: [], state_machines: {},
  };
  return { dir: "spec/agent-turns/v1.2", contract, fixtures: {}, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.agent-turns/1.2\`: a dispatched turn can be queued again (text amendment to \`/1.1\`)

- **Row:** ${c.row}. Authored on 2026-10-17.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`, which adds presentation signals to the merged, frozen \`atum.agent-turns/1\`. Neither is edited; this directory records the amendment beside them.
- **Shapes: as written, plus one ledger transition and one operation given in text.** Every type, message, invariant, state machine and fixture is the base's. \`turn_ledger\` (v1) gains \`dispatched -> claimed\` on \`requeue\` (A1), and the executor invocations route gains the operation \`requeue\` (A2). The route's body is not a pack message (it never was: \`claim\`, \`dispatch\`, \`complete\`, \`published\` and \`recover\` are the platform's Shell route, \`apps/shell/src/lib/matrix-authority.ts\`); \`packages/protocol\` \`agent-turns.ts\` mirrors the new fields and the test checks them against this text.
- **Status:** unmerged 1.2 candidate; frozen when merged, and never edited after. Provider: the platform (migration 0237, Shell route). Consumer: the Mac executor (atum-app \`fix/r3-resume-instead-of-refuse\`), which asked for exactly this in its session log of 2026-10-17.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## Why

A turn that is dispatched and then ends without an answer (the Mac quits or crashes, a host is lost, Hermes fails) stays \`dispatched\` for ever: no executor may run it again and nobody says anything. The Mac now decides, from what the spent run is known to have done, to run it again silently (nothing reached Hermes, or only model calls and read-only tools ran), to run it again with the facts of what already ran, or to tell the owner once. The first two need the ledger to let the message be claimed again. That is all this amendment adds; the decision stays on the Mac.

## A1. The ledger transition

\`dispatched -> claimed\` on \`requeue\`. The row keeps its identity (room, event, agent, owner, request hash). It gets a **new fence**, a claim that has already lapsed, a counter of requeues (at most 2), and the facts the next run is told. Nothing else about the row changes: it is still one invocation, one ledger row, one eventual answer.

## A2. The operation

\`\`\`json
{ "operation": "requeue", "roomId": "!…", "eventId": "$…", "requestHash": "<64 hex>",
  "senderDevice": "<device>", "executorId": "<uuid>", "invocationId": "<the spent fence>",
  "effect": "none" | "read_only" | "side_effect_possible",
  "tools": ["terminal", "write_file"],
  "protocol": 2, "admission": "automatic" }
\`\`\`

\`effect\` is what the spent run is known to have done: \`none\` (nothing reached Hermes), \`read_only\` (only model calls and read-only tools), \`side_effect_possible\` (anything else). \`tools\` are tool **names** only, at most 12, each matching \`^[A-Za-z0-9_.:/-]{1,64}$\`; no arguments, no results, no message content ever crosses. \`effect\` and \`tools\` are required here and refused on every other operation. The response is the usual grant: \`state: "claimed"\`, \`invocationId\` = the new fence, \`expiresAt\` already past, plus \`resume\` (A3).

## A3. \`resume\`

\`resume: { "attempt": 1 | 2, "effect": "…", "tools": ["…"] }\` is returned by every grant of the route and by \`recover\` for a message that has been requeued, carrying the latest requeue's facts. The executor that takes the message tells its run what already happened. A message that was never requeued has no \`resume\` key, so a consumer that does not know it sees what it saw before.

## A4. Authority

Only the executor that holds the spent fence can requeue (the route's common checks: the row, its owner, the request hash, the executor, the sender and agent devices, and \`invocationId\` equal to the fence). It does **not** need the agent's lease: the usual reason for a requeue is a lost lease. It needs its executor to be active and unexpired. The row's admission and lease token are cleared, so the next \`claim\`, by any executor and under any admission, renews the lapsed claim through the existing code. The spent fence can no longer dispatch, complete, publish or requeue.

## A5. Refusals

\`matrix_denied\` for: a row that is not \`dispatched\`; a fence or an executor that is not the caller's; a row with a transaction or a published answer; a third requeue; a cloud executor, an app proxy, a named-agent task, or a group turn (money and routing stay where they were: nothing here creates, moves or releases a cloud reservation or model grant). For an agent that answers in the cloud every local operation stays denied, requeue included. \`matrix_invalid\` for a malformed \`effect\` or \`tools\`.

## A6. What a client does with a refusal

A client that cannot requeue treats the message as not queued: it never guesses, never runs the message again without a queued claim, and tells the owner once. A platform that has not shipped \`requeue\` answers it \`matrix_invalid\` (400), and the desktop's behaviour is then the notice, never silence. The platform and desktop halves can ship in either order.

## What does not change

Every other route, shape, state machine, error and fixture of the base, and the leases, fences, admission and billing of every other operation. The migration is additive: three columns on the invocation row and two function bodies; its rollback restores the previous bodies byte for byte (refused while a requeued message is in flight).
`;
}
