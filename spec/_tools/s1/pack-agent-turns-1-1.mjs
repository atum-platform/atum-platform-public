// atum.agent-turns/1.1 — atum.agent-turns/1 plus "Presentation signals": what an agent emits
// so a client can show Sent, Seen and typing for a turn (owner test of 0.18.2, 2026-10-06;
// durable fix design trust-and-chat-state item 6, as its critique amended it). The base is a
// merged, hand-written pack; this version carries every v1 type, message, machine and fixture
// unchanged and only adds. All signals are standard Matrix, so Element X shows them unmodified.
import { arr, constant, enumOf, int, obj, oneOf, ref, str } from "./lib.mjs";

const BASE_DIR = "spec/agent-turns/v1";

export const TYPING_TIMEOUT_MS = 30_000;
export const TYPING_RENEW_MS = 20_000;

/** How the executor stands with one owner event, for the receipt rule (README P2). */
export const DISPOSITIONS = ["admitted", "answered", "status_shown", "not_a_turn", "unchecked", "refused_silently", "agent_message"];
const TARGETS = new Set(["admitted", "answered", "status_shown"]);
const HOLDS = new Set(["unchecked", "refused_silently"]);

/**
 * The event the agent's unthreaded m.read receipt may move to, or null to send none.
 * Receipts are cumulative, so it never passes an event the owner is still owed something
 * for without a status line, it lands only on an event that is a turn of this agent, and
 * it never moves back to or before `previous` (the receipt already sent).
 * packages/protocol `agentReceiptTarget` is the same function.
 */
export function receiptTarget(events, previous = null) {
  let target = null;
  // An owner event the agent has since spoken after (any later agent message) is behind it.
  let spoke = -1;
  events.forEach((event, index) => { if (event.disposition === "agent_message") spoke = index; });
  for (const [index, event] of events.entries()) {
    if (index > spoke && HOLDS.has(event.disposition)) break;
    if (TARGETS.has(event.disposition)) target = event.eventId;
  }
  if (target === null || previous === null) return target;
  const at = (eventId) => events.findIndex((event) => event.eventId === eventId);
  return at(target) > at(previous) ? target : null;
}

const TYPES11 = {
  user_id: str(4, 1024, "@[!-9;-~]+:[!-~]+"),
  disposition: enumOf(DISPOSITIONS),
  replace_relation: obj({ rel_type: constant("m.replace"), event_id: ref("event_id") }),
};

const DIRECTIONS11 = {
  agent_presentation_to_homeserver: {
    description: "The executing agent's presentation signals, sent as the agent's own Matrix user: a public read receipt and typing. Ephemeral display only, never authority or turn state.",
    forbidden_fields: ["io.atum.result", "thread_id", "leaseToken", "accessToken", "token", "credential"],
  },
  conformance: { description: "Worked examples; not wire payloads.", forbidden_fields: [] },
};

const MESSAGES11 = {
  // POST /_matrix/client/v3/rooms/{roomId}/receipt/m.read/{eventId}, body {}.
  "presentation.read_receipt": {
    direction: "agent_presentation_to_homeserver",
    schema: obj({ roomId: ref("room_id"), eventId: ref("event_id"), receiptType: constant("m.read"), body: obj({}) }),
  },
  // PUT /_matrix/client/v3/rooms/{roomId}/typing/{userId}.
  "presentation.typing": {
    direction: "agent_presentation_to_homeserver",
    schema: obj({
      roomId: ref("room_id"),
      userId: ref("user_id"),
      body: oneOf(
        obj({ typing: constant(true), timeout: int(1, TYPING_TIMEOUT_MS) }),
        obj({ typing: constant(false) }),
      ),
    }),
  },
  // The one status line of a wait state, edited in place when the wait changes.
  "presentation.status_notice_edit": {
    direction: "agent_status_to_room",
    schema: obj({
      msgtype: constant("m.notice"),
      body: str(1, 1002),
      "m.new_content": obj({ msgtype: constant("m.notice"), body: str(1, 1000) }),
      "m.relates_to": ref("replace_relation"),
    }, undefined, true),
  },
  "presentation.receipt_vectors": {
    direction: "conformance",
    schema: obj({ vectors: arr(obj({
      name: str(1, 120),
      events: arr(obj({ eventId: ref("event_id"), disposition: ref("disposition") }), { min: 1, max: 16 }),
      previous: oneOf(ref("event_id"), { type: "null" }),
      target: oneOf(ref("event_id"), { type: "null" }),
    }), { min: 1, max: 32 }) }),
  },
};

const MACHINES11 = {
  // Per turn, on the executor that holds the agent's lease.
  executor_presentation: {
    states: ["observed", "refused", "admitted", "working", "waiting", "ended"],
    initial: ["observed"],
    terminal: ["refused", "ended"],
    transitions: [
      ["observed", "refused", "refused_with_status_line"],
      ["observed", "admitted", "trust_fence_lease_passed"],
      ["admitted", "working", "work_started"],
      ["admitted", "waiting", "wait_state"],
      ["admitted", "ended", "outcome_published"],
      ["working", "working", "typing_renewed"],
      ["working", "waiting", "wait_state"],
      ["working", "ended", "outcome_published"],
      ["waiting", "waiting", "wait_state_changed"],
      ["waiting", "working", "work_resumed"],
      ["waiting", "ended", "outcome_published"],
    ],
  },
};

const PARAMETERS = {
  typing_timeout_ms: TYPING_TIMEOUT_MS,
  typing_renew_ms: TYPING_RENEW_MS,
  status_lines_per_wait_state_change: 1,
};

const ROOM = "!assistantRoomA:atum.test";
const AGENT = "@agent-a:atum.test";
const E = (letter) => `$turnEvent${letter}`;
const steps = (...edges) => ({ steps: edges.map(([from, to, event]) => ({ from, to, event })) });

export function buildAgentTurns11({ base }) {
  const b = base(BASE_DIR);
  const c1 = b.contract;
  if (c1.contract_id !== "atum.agent-turns" || c1.version !== 1) throw new Error(`${BASE_DIR} is not atum.agent-turns/1`);
  for (const [kind, added, existing] of [["type", TYPES11, c1.types], ["direction", DIRECTIONS11, c1.directions],
    ["message", MESSAGES11, c1.messages], ["machine", MACHINES11, c1.state_machines]]) {
    for (const key of Object.keys(added)) if (existing[key]) throw new Error(`${kind} ${key} already exists in ${BASE_DIR}`);
  }

  // Every v1 fixture, carried as it is (the harness checks them byte for byte).
  const fx = {};
  for (const entry of c1.fixtures) {
    fx[entry.file] = { ...(entry.message ? { message: entry.message } : { machine: entry.machine }),
      value: JSON.parse(b.files.get(entry.file).toString("utf8")), expect: entry.expect,
      ...(entry.violation ? { violation: entry.violation } : {}) };
  }
  const add = (file, kind, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fx[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fx[path] = { ...kind, value, expect, ...(violation ? { violation } : {}) };
  };
  const message = (name) => ({ message: name });
  const machine = (name) => ({ machine: name });

  // P2. Seen: a public, unthreaded m.read.
  const receipt = { roomId: ROOM, eventId: E("A"), receiptType: "m.read", body: {} };
  add("receipt.request.json", message("presentation.read_receipt"), receipt);
  add("receipt-threaded-main.request.json", message("presentation.read_receipt"),
    { ...receipt, body: { thread_id: "main" } }, "reject", "forbidden_field");
  add("receipt-private.request.json", message("presentation.read_receipt"),
    { ...receipt, receiptType: "m.read.private" }, "reject", "const");

  // P3. Working: typing from the lease holder, 30 s at most.
  add("typing-start.request.json", message("presentation.typing"),
    { roomId: ROOM, userId: AGENT, body: { typing: true, timeout: TYPING_TIMEOUT_MS } });
  add("typing-stop.request.json", message("presentation.typing"), { roomId: ROOM, userId: AGENT, body: { typing: false } });
  add("typing-too-long.request.json", message("presentation.typing"),
    { roomId: ROOM, userId: AGENT, body: { typing: true, timeout: 120_000 } }, "reject", "variant");
  add("typing-without-timeout.request.json", message("presentation.typing"),
    { roomId: ROOM, userId: AGENT, body: { typing: true } }, "reject", "variant");

  // P4. A wait state's one status line, edited in place.
  const waitText = "Mình đang chờ máy Mac của bạn mở lại để làm tiếp.";
  const edit = { msgtype: "m.notice", body: `* ${waitText}`, "m.new_content": { msgtype: "m.notice", body: waitText },
    "m.relates_to": { rel_type: "m.replace", event_id: "$statusNoticeA" } };
  add("status-notice-edit.content.json", message("presentation.status_notice_edit"), edit);
  add("status-notice-edit-as-outcome.content.json", message("presentation.status_notice_edit"),
    { ...edit, "io.atum.result": { invocation: "2d3e4f50-6172-4839-94a5-b6c7d8e9f0a1", transaction: "atum-a-1b2c3d4e" } },
    "reject", "forbidden_field");

  // P5. The executor's order per turn.
  add("presentation-answered.sequence.json", machine("executor_presentation"), steps(
    ["observed", "admitted", "trust_fence_lease_passed"], ["admitted", "working", "work_started"],
    ["working", "working", "typing_renewed"], ["working", "ended", "outcome_published"]));
  add("presentation-wait-then-resume.sequence.json", machine("executor_presentation"), steps(
    ["observed", "admitted", "trust_fence_lease_passed"], ["admitted", "working", "work_started"],
    ["working", "waiting", "wait_state"], ["waiting", "waiting", "wait_state_changed"],
    ["waiting", "working", "work_resumed"], ["working", "ended", "outcome_published"]));
  add("presentation-refused.sequence.json", machine("executor_presentation"), steps(
    ["observed", "refused", "refused_with_status_line"]));
  add("presentation-typing-before-admission.sequence.json", machine("executor_presentation"), steps(
    ["observed", "working", "work_started"]), "reject", "transition");
  add("presentation-typing-while-waiting.sequence.json", machine("executor_presentation"), steps(
    ["observed", "admitted", "trust_fence_lease_passed"], ["admitted", "waiting", "wait_state"],
    ["waiting", "waiting", "typing_renewed"]), "reject", "transition");
  add("presentation-typing-after-outcome.sequence.json", machine("executor_presentation"), steps(
    ["observed", "admitted", "trust_fence_lease_passed"], ["admitted", "ended", "outcome_published"],
    ["ended", "working", "work_resumed"]), "reject", "transition");

  // §10 stands: neither typing nor a receipt moves the client's turn.
  add("client-typing-is-not-working.sequence.json", machine("client_turn"), steps(
    ["sent", "working", "agent_typing"]), "reject", "transition");
  add("client-seen-is-not-answered.sequence.json", machine("client_turn"), steps(
    ["sent", "answered", "agent_read_receipt"]), "reject", "transition");

  // P2. The receipt rule, worked.
  const cases = [
    ["an admitted message is seen", [["A", "admitted"]], null],
    ["a phone message refused without a status line holds the receipt before it, even when a later message is admitted",
      [["A", "answered"], ["B", "refused_silently"], ["C", "admitted"]], null],
    ["a refusal that posted its status line lets the receipt pass", [["A", "answered"], ["B", "status_shown"], ["C", "admitted"]], null],
    ["edits, reactions and messages addressed to someone else are passed over, never targeted",
      [["A", "admitted"], ["B", "not_a_turn"], ["C", "not_a_turn"]], null],
    ["a message not yet through trust, fence and lease holds the receipt", [["A", "answered"], ["B", "unchecked"], ["C", "admitted"]], null],
    ["nothing is owed a receipt yet", [["A", "refused_silently"], ["B", "admitted"]], null],
    ["a silent refusal the agent has since spoken after no longer holds the receipt",
      [["A", "refused_silently"], ["B", "answered"], ["C", "agent_message"], ["D", "admitted"]], null],
    ["the receipt never moves back or repeats", [["A", "answered"], ["B", "admitted"]], "B"],
    ["the receipt moves on from where it is", [["A", "answered"], ["B", "admitted"]], "A"],
  ];
  const vectors = cases.map(([name, list, previous]) => {
    const events = list.map(([letter, disposition]) => ({ eventId: E(letter), disposition }));
    const prev = previous === null ? null : E(previous);
    return { name, events, previous: prev, target: receiptTarget(events, prev) };
  });
  add("receipt-targets.vectors.json", message("presentation.receipt_vectors"), { vectors });

  const contract = {
    contract_id: c1.contract_id, version: "1.1", status: "frozen",
    base: { contract: "atum.agent-turns/1", path: BASE_DIR, sha256: b.digest,
      rule: "additive: every v1 type, message, invariant, machine and fixture is carried unchanged; 1.1 only adds" },
    row: "Owner test of 0.18.2 (2026-10-06), trust-and-chat-state item 6 as its critique amended it: presentation signals (sent, seen, typing)",
    providers: [...c1.providers, "the Mac executor (atum-app electron/matrix, desktop 0.18.3)"],
    consumers: [...c1.consumers, "the desktop chat", "Element X"],
    routes: c1.routes,
    proposals: c1.proposals,
    parameters: PARAMETERS,
    types: { ...c1.types, ...TYPES11 },
    directions: { ...c1.directions, ...DIRECTIONS11 },
    messages: { ...c1.messages, ...MESSAGES11 },
    invariants: c1.invariants,
    state_machines: { ...c1.state_machines, ...MACHINES11 },
  };
  return { dir: "spec/agent-turns/v1.1", carriesBase: BASE_DIR, contract, fixtures: fx, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.agent-turns/1.1\`: presentation signals (sent, seen, typing) for agent turns

- **Row:** ${c.row}. Authored by the Claude coordinator on 2026-10-06 for desktop 0.18.3.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. That pack is merged and frozen and is not edited.
- **Additive:** every v1 type, message, invariant, state machine and fixture is carried unchanged (the authoring harness checks each base schema is kept, and each base fixture byte for byte). 1.1 adds three types, two directions, four messages, one state machine, and fixtures, two of them new refusals on v1's \`client_turn\`. Whatever conforms to \`/1\` conforms to \`/1.1\`; a client that knows only \`/1\` ignores the signals, as v1 §16 already says of fields it doesn't know.
- **Why a minor version.** v1 §16 says a change after merge is \`/2\`. The platform's rule for additive amendments (\`spec/_tools/README.md\`, "Amendments") is a minor version beside the base, as \`agent-home/1.1\` did; nothing here changes or narrows a v1 shape or rule.
- **Providers:** the executor that holds the agent's lease: the Mac (atum-app \`electron/matrix\`, desktop 0.18.3, profile M1) and, in C1, CX's cloud status outbox. Both use one shared emitter so they behave the same.
- **Consumers:** ${c.consumers.join("; ")}.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after. It builds no route, migration or service and changes nothing in production. v1's agreement note stands: CX must agree before C1 emits these from the cloud.
- **Checked by** \`pnpm verify:s1-contracts\` (both \`spec/_tools/contract_pack.*\` checkers). Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\` (\`pack-agent-turns-1-1.mjs\`). The TypeScript mirror is \`packages/protocol/src/agent-turns.ts\`.

## Why

Testing 0.18.2, the owner saw no "Sent" tick, and agents never marked a message seen or showed that they were typing. v1 §10 decides that a client shows outcomes only and never reads turn state from typing, but it does not say what an agent emits. 1.1 says it. Every signal is a standard Matrix one, so Element X and the iPhone app show them with no custom event types.

## P1. What a client shows

| Shown | From | Means |
|---|---|---|
| Sending | the client's own send | not yet accepted by the homeserver |
| Sent | the client's own send: the event has its server event ID | the homeserver has it. The agent sends nothing for this |
| Seen | the agent user's public \`m.read\` receipt covering the event (P2) | the agent took it, or has answered it or posted a status line about it |
| "… is typing" | the agent user's \`m.typing\` (P3) | the agent is working on a turn right now |
| Status line | v1 §2 \`turn.status_notice_content\`, edited in place (P4) | the turn is waiting, or was refused, and why |
| Answer | v1 §2 \`turn.answer_content\` | the outcome |

The owner's own receipts stay private (\`m.read.private\`), unchanged.

## P2. Seen: the agent's read receipt

- **The request** (\`presentation.read_receipt\`): \`POST /_matrix/client/v3/rooms/{roomId}/receipt/m.read/{eventId}\` with the body \`{}\`, as the agent's own Matrix user. A public \`m.read\`, never \`m.read.private\`.
- **Unthreaded.** The body carries no \`thread_id\`. \`thread_id: "main"\` is a different receipt slot from the unthreaded one, so a client reading unthreaded receipts would never see it.
- **Only after the checks pass.** The receipt is sent once the event has passed the trust check (v1 §1: a verified device), the fence (answering mode and local fences) and the lease (the executor holds the agent's lease and has claimed the turn). Never when a listener first sees the event, and never at the start of handling it. A Mac that does not hold the lease never sends one.
- **The receipt rule.** Matrix receipts are cumulative: \`m.read\` on E marks E and every earlier event read. So, for the agent's receipt on E:

  > Every owner event at or before E is either admitted (its turn will end in an outcome or a status line), or already has an outcome or a status line.

  An owner message refused with no status line (an unverified phone, a message in a thread, one past the claim window) therefore holds the receipt at the last event before it. The executor either posts the refusal's status line, after which the receipt may pass, or holds the receipt there. It never marks a refused message Seen with no reply. Once the agent posts any later message in the room (an answer to a later turn, or a status line), every owner event before that message is behind the conversation and no longer holds the receipt; without this, a refusal from before the status-line rule, or one past a status-line cap, would hold Seen forever.
- **Which events count.** The owner's \`m.room.message\` events, top-level or in a thread. Edits, reactions, redactions, state events and the agent's own events are passed over and are never the receipt's target. In a group conversation only the messages addressed to the agent are its turns: the others are passed over (nothing is owed), and the receipt lands only on a message addressed to the agent, so a public receipt never shows that the agent processed anything else.
- **Never backwards, and idempotent.** The receipt only moves forward. Receipts are per user, so two Macs, or a Mac and the cloud, may send the same one.
- **Worked table:** \`fixtures/receipt-targets.vectors.json\` (\`presentation.receipt_vectors\`), computed by \`receiptTarget\` in \`pack-agent-turns-1-1.mjs\`; \`packages/protocol\` \`agentReceiptTarget\` is the same function and its test runs every vector. Dispositions: \`admitted\`, \`answered\`, \`status_shown\` (targets); \`not_a_turn\` (passed over); \`unchecked\`, \`refused_silently\` (hold the receipt before them, unless a later \`agent_message\` follows); \`agent_message\` (the agent's own message: passed over, never a target, releases holds before it).
- **M1.** Seen means taken, not answered. An admitted turn whose Mac quits may still never be answered (v1 §2 M1), and the client's not-answered bound applies unchanged.

## P3. Working: typing

- **The request** (\`presentation.typing\`): \`PUT /_matrix/client/v3/rooms/{roomId}/typing/{agentUserId}\` with \`{typing: true, timeout: 30000}\`, renewed about every 20 seconds (\`parameters.typing_renew_ms\`) while the work goes on, and \`{typing: false}\` when it stops, on every path (outcome, failure, Stop, a lost lease) in a \`finally\`.
- **30 seconds at most.** The timeout is never above \`parameters.typing_timeout_ms\`, so typing left by an executor that crashed clears itself.
- **Only from the lease holder.** Only the executor holding the agent's lease for this turn sends typing.
- **Only while actively working.** On any wait state, such as waiting for a Mac (\`pending_device\`, \`resuming_on_device\`), waiting for a Touch ID approval or a standing grant (v1 §9), or queued behind another turn, typing stops and the agent posts one status line instead (P4). It starts again when the work resumes.
- **Typing never changes turn state.** v1 §10 stands: \`m.typing\` changes no receipt, badge or turn state, and no running state is inferred from it. A turn's state comes only from v1 §4, and its outcome only from v1 §2. v1's \`client_turn\` has no typing or receipt event: \`client-typing-is-not-working\` and \`client-seen-is-not-answered\` are refused.

## P4. Wait states: one status line

- Entering a wait state, the agent posts one status line: v1 §2's \`m.notice\` rich reply to E, which never carries \`io.atum.result\`.
- When the wait changes, the agent edits that notice in place (\`presentation.status_notice_edit\`: \`m.new_content\` plus \`m.relates_to.rel_type: "m.replace"\`) rather than posting another. At most one status line per state change (\`parameters.status_lines_per_wait_state_change\`). A client shows the edit's \`m.new_content\`.
- The wording belongs to the executor's locales, not this contract. It is plain and names what is awaited.

## P5. The executor's order

\`executor_presentation\`, per turn, on the lease holder: \`observed\` → \`admitted\` (the receipt may now cover it) → \`working\` (typing on, renewed) ⇄ \`waiting\` (typing off, one status line, edited on change) → \`ended\` (outcome published, typing off). A refusal goes \`observed\` → \`refused\` with its status line. Typing before admission, during a wait, or after the outcome is refused.

## Security and privacy

- Receipts and typing are unencrypted ephemeral events. They carry no message content.
- A public receipt shows that the agent processed a message, so it is sent only for the agent's own turns, after the trust check. A refused message is never shown as Seen without a status line.
- The direction \`agent_presentation_to_homeserver\` forbids \`io.atum.result\`, \`thread_id\` and any token at any depth.

## What does not change

Everything in v1: every route, shape, rule, state machine and fixture. v1 §10 is kept word for word; 1.1 adds what agents emit, not what clients may infer.
`;
}
