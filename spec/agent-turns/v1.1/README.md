# `atum.agent-turns/1.1`: presentation signals (sent, seen, typing) for agent turns

- **Row:** Owner test of 0.18.2 (2026-10-06), trust-and-chat-state item 6 as its critique amended it: presentation signals (sent, seen, typing). Authored by the Claude coordinator on 2026-10-06 for desktop 0.18.3.
- **Base:** `atum.agent-turns/1` at `spec/agent-turns/v1`, pinned `0bf49e6a73c5dc241633861a1e5b5d3c604f6739daf0858b3da2fbe62fae922e`. That pack is merged and frozen and is not edited.
- **Additive:** every v1 type, message, invariant, state machine and fixture is carried unchanged (the authoring harness checks each base schema is kept, and each base fixture byte for byte). 1.1 adds three types, two directions, four messages, one state machine, and fixtures, two of them new refusals on v1's `client_turn`. Whatever conforms to `/1` conforms to `/1.1`; a client that knows only `/1` ignores the signals, as v1 §16 already says of fields it doesn't know.
- **Why a minor version.** v1 §16 says a change after merge is `/2`. The platform's rule for additive amendments (`spec/_tools/README.md`, "Amendments") is a minor version beside the base, as `agent-home/1.1` did; nothing here changes or narrows a v1 shape or rule.
- **Providers:** the executor that holds the agent's lease: the Mac (atum-app `electron/matrix`, desktop 0.18.3, profile M1) and, in C1, CX's cloud status outbox. Both use one shared emitter so they behave the same.
- **Consumers:** iOS; web; a Mac that is not executing; the desktop chat; Element X.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after. It builds no route, migration or service and changes nothing in production. v1's agreement note stands: CX must agree before C1 emits these from the cloud.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs` (`pack-agent-turns-1-1.mjs`). The TypeScript mirror is `packages/protocol/src/agent-turns.ts`.

## Why

Testing 0.18.2, the owner saw no "Sent" tick, and agents never marked a message seen or showed that they were typing. v1 §10 decides that a client shows outcomes only and never reads turn state from typing, but it does not say what an agent emits. 1.1 says it. Every signal is a standard Matrix one, so Element X and the iPhone app show them with no custom event types.

## P1. What a client shows

| Shown | From | Means |
|---|---|---|
| Sending | the client's own send | not yet accepted by the homeserver |
| Sent | the client's own send: the event has its server event ID | the homeserver has it. The agent sends nothing for this |
| Seen | the agent user's public `m.read` receipt covering the event (P2) | the agent took it, or has answered it or posted a status line about it |
| "… is typing" | the agent user's `m.typing` (P3) | the agent is working on a turn right now |
| Status line | v1 §2 `turn.status_notice_content`, edited in place (P4) | the turn is waiting, or was refused, and why |
| Answer | v1 §2 `turn.answer_content` | the outcome |

The owner's own receipts stay private (`m.read.private`), unchanged.

## P2. Seen: the agent's read receipt

- **The request** (`presentation.read_receipt`): `POST /_matrix/client/v3/rooms/{roomId}/receipt/m.read/{eventId}` with the body `{}`, as the agent's own Matrix user. A public `m.read`, never `m.read.private`.
- **Unthreaded.** The body carries no `thread_id`. `thread_id: "main"` is a different receipt slot from the unthreaded one, so a client reading unthreaded receipts would never see it.
- **Only after the checks pass.** The receipt is sent once the event has passed the trust check (v1 §1: a verified device), the fence (answering mode and local fences) and the lease (the executor holds the agent's lease and has claimed the turn). Never when a listener first sees the event, and never at the start of handling it. A Mac that does not hold the lease never sends one.
- **The receipt rule.** Matrix receipts are cumulative: `m.read` on E marks E and every earlier event read. So, for the agent's receipt on E:

  > Every owner event at or before E is either admitted (its turn will end in an outcome or a status line), or already has an outcome or a status line.

  An owner message refused with no status line (an unverified phone, a message in a thread, one past the claim window) therefore holds the receipt at the last event before it. The executor either posts the refusal's status line, after which the receipt may pass, or holds the receipt there. It never marks a refused message Seen with no reply. Once the agent posts any later message in the room (an answer to a later turn, or a status line), every owner event before that message is behind the conversation and no longer holds the receipt; without this, a refusal from before the status-line rule, or one past a status-line cap, would hold Seen forever.
- **Which events count.** The owner's `m.room.message` events, top-level or in a thread. Edits, reactions, redactions, state events and the agent's own events are passed over and are never the receipt's target. In a group conversation only the messages addressed to the agent are its turns: the others are passed over (nothing is owed), and the receipt lands only on a message addressed to the agent, so a public receipt never shows that the agent processed anything else.
- **Never backwards, and idempotent.** The receipt only moves forward. Receipts are per user, so two Macs, or a Mac and the cloud, may send the same one.
- **Worked table:** `fixtures/receipt-targets.vectors.json` (`presentation.receipt_vectors`), computed by `receiptTarget` in `pack-agent-turns-1-1.mjs`; `packages/protocol` `agentReceiptTarget` is the same function and its test runs every vector. Dispositions: `admitted`, `answered`, `status_shown` (targets); `not_a_turn` (passed over); `unchecked`, `refused_silently` (hold the receipt before them, unless a later `agent_message` follows); `agent_message` (the agent's own message: passed over, never a target, releases holds before it).
- **M1.** Seen means taken, not answered. An admitted turn whose Mac quits may still never be answered (v1 §2 M1), and the client's not-answered bound applies unchanged.

## P3. Working: typing

- **The request** (`presentation.typing`): `PUT /_matrix/client/v3/rooms/{roomId}/typing/{agentUserId}` with `{typing: true, timeout: 30000}`, renewed about every 20 seconds (`parameters.typing_renew_ms`) while the work goes on, and `{typing: false}` when it stops, on every path (outcome, failure, Stop, a lost lease) in a `finally`.
- **30 seconds at most.** The timeout is never above `parameters.typing_timeout_ms`, so typing left by an executor that crashed clears itself.
- **Only from the lease holder.** Only the executor holding the agent's lease for this turn sends typing.
- **Only while actively working.** On any wait state, such as waiting for a Mac (`pending_device`, `resuming_on_device`), waiting for a Touch ID approval or a standing grant (v1 §9), or queued behind another turn, typing stops and the agent posts one status line instead (P4). It starts again when the work resumes.
- **Typing never changes turn state.** v1 §10 stands: `m.typing` changes no receipt, badge or turn state, and no running state is inferred from it. A turn's state comes only from v1 §4, and its outcome only from v1 §2. v1's `client_turn` has no typing or receipt event: `client-typing-is-not-working` and `client-seen-is-not-answered` are refused.

## P4. Wait states: one status line

- Entering a wait state, the agent posts one status line: v1 §2's `m.notice` rich reply to E, which never carries `io.atum.result`.
- When the wait changes, the agent edits that notice in place (`presentation.status_notice_edit`: `m.new_content` plus `m.relates_to.rel_type: "m.replace"`) rather than posting another. At most one status line per state change (`parameters.status_lines_per_wait_state_change`). A client shows the edit's `m.new_content`.
- The wording belongs to the executor's locales, not this contract. It is plain and names what is awaited.

## P5. The executor's order

`executor_presentation`, per turn, on the lease holder: `observed` → `admitted` (the receipt may now cover it) → `working` (typing on, renewed) ⇄ `waiting` (typing off, one status line, edited on change) → `ended` (outcome published, typing off). A refusal goes `observed` → `refused` with its status line. Typing before admission, during a wait, or after the outcome is refused.

## Security and privacy

- Receipts and typing are unencrypted ephemeral events. They carry no message content.
- A public receipt shows that the agent processed a message, so it is sent only for the agent's own turns, after the trust check. A refused message is never shown as Seen without a status line.
- The direction `agent_presentation_to_homeserver` forbids `io.atum.result`, `thread_id` and any token at any depth.

## What does not change

Everything in v1: every route, shape, rule, state machine and fixture. v1 §10 is kept word for word; 1.1 adds what agents emit, not what clients may infer.
