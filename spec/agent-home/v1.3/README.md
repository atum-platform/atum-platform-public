# `atum.agent-home/1.3`: a dispatched cloud turn can be put back in the queue, and the next holder resumes it (text amendment to `/1.2`)

- **Row:** Reliability program R3, cloud half (owner, 2026-10-17: a turn that ends without an answer is resumed, not refused), migration 0239. Authored on 2026-10-17.
- **Base:** `atum.agent-home/1.2` at `spec/agent-home/v1.2`, pinned `bf0e20d7ee57549eba6c9434a230a76862db0e89b0dc57fbdf0a27818eb93881`. Neither it nor `/1`, `/1.1` is edited; this directory records the amendment beside them.
- **Shapes: as written, plus one operation, three guards and the facts a resumed run is told.** Every type, message, invariant, state machine and fixture of the base is the base's. This pack adds the messages `agent.requeue.request`, `agent.requeue.response` and `resume.facts` (with accepted and rejected fixtures), the machine `queue_item_requeue` (the base's `queue_item` plus the edge `taken -> queued` on `requeue`) and the route delta below, and gives the rest in text (A1 to A10). It is not an additive minor version because the harness keeps a base's `routes` and machines as written.
- **Status:** unmerged 1.3 candidate; frozen when merged, and never edited after. Provider: the platform (migration 0239, Shell route `apps/shell/src/lib/agent-home-authority.ts`). Consumer: the cloud controller (atum-app `fix/r3-cloud-resume`, `packages/cloud-controller`), which asked for exactly this in its session log of 2026-10-17 (`docs/session-logs/2026-10-17-r3-cloud-resume.md`, "The platform request", items 1 to 4; item 5, billing, is migration 0238).
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`. `packages/protocol` `agent-home.ts` mirrors the new shapes and `test/agent-home-1.3.test.ts` checks them against this pack's fixtures.

## Why

A cloud turn that is dispatched and then ends without an answer (the controller restarts, a host is lost, Hermes fails) used to stay `taken` and `dispatched` until the next term abandoned it with "couldn't confirm": nobody could run it again. The controller now decides, from what the spent run is known to have done, to put the message back silently (nothing reached Hermes, or only model calls and read-only tools ran), to put it back with the facts of what already ran, or to tell the owner once. The first two need the platform to let the message be claimed again, to tell the next run what happened, and to let the next holder deliver an answer or release an item an earlier holder left. That is all this amendment adds; the decision stays in the controller.

## Route delta

```
POST /api/matrix/v1/cloud/controller/agent
  adds: agent.requeue.request
```

## Messages added

| Message | Direction |
|---|---|
| `agent.requeue.request` | controller → DA |
| `agent.requeue.response` | DA → controller |
| `resume.facts` | DA → controller |

```json
{ "executorId": "<uuid>", "operation": "requeue", "seq": 15, "leaseToken": "<the agent's current lease>",
  "leaseGeneration": 41, "invocationId": "<the spent invocation>"  /* or "occurrenceId" */,
  "effect": "none" | "read_only" | "side_effect_possible", "tools": ["read_file", "web_search"] }
```

`effect` is what the spent run is known to have done: `none` (nothing reached Hermes), `read_only` (only model calls and read-only tools), `side_effect_possible` (anything else). `tools` are tool **names** only, at most 12; no arguments, no results, no message content ever crosses. The response is `{ "seq": 15, "state": "queued", "attempt": 1 }` (`attempt` is 1 or 2).

## Amendments

### A1. state_machines.queue_item

The queue item gains the transition taken -> queued on requeue (machine queue_item_requeue below, the base machine plus that edge): a dispatched item goes back in the queue, keeps its seq (so it runs before later messages), and is taken again by whichever term holds the lease next; its dispatched flag, invocation and lease stamp are cleared, its enqueued_at restarts, and it can happen at most twice per item.

### A2. routes

POST /api/matrix/v1/cloud/controller/agent accepts operation requeue (agent.requeue.request): {executorId, operation, seq, leaseToken, leaseGeneration, invocationId | occurrenceId, effect, tools}; effect is none | read_only | side_effect_possible (what the spent run is known to have done); tools are at most 12 tool NAMES matching [A-Za-z0-9_.:/-]{1,64}, never arguments or content; the response is agent.requeue.response {seq, state: queued, attempt (1 or 2)}.

### A3. agent.commit.request, agent.abandon.request

The writer fence of commit and abandon applies to requeue: the leaseToken is the agent's current lease and leaseGeneration equals the current generation (403 stale_term otherwise); the item may have been taken by ANY earlier term of this agent, because a stale item is the main use; it must be taken and dispatched, and invocationId (a message) or occurrenceId (an occurrence) must be exactly the item's, else 409 not_taken (the item is queued) or 409 wrong_state (anything else, including a third requeue and the owner's Stop recorded for the turn, its room or its event).

### A4. agent.abandon.response

Money: the spent run's reservation is settled in the same transaction exactly as the abandon of a dispatched item settles it (outcome uncertain, no compute seconds, under the completion's own key), so a turn that delivered nothing is released and one with a published answer is charged; a reservation closed any other way stays as it was closed, but one the expiry fence closed (its deadline passed before the requeue arrived, so it charged the unbilled calls at their ceilings and the whole compute hold) is credited back once, so the spent run of a turn that delivered nothing costs nothing whoever closed it (never when an answer for the turn was published); its model grant is deleted so its token buys nothing; NO outbox row and NO transaction ID are minted; the settled and the credited amounts are recorded with the requeue.

### A5. routes

The ledger: a message's invocation goes dispatched -> claimed under a NEW fence with a claim that has already lapsed, its admission and lease token cleared, so the next claim by this executor renews it and the spent fence can never complete, publish or dispatch again, and the new fence (which recover returns to whoever holds the controller's credential) is not authority by itself: the invocations route's complete for a put-back message that is not yet completed names the agent's current lease (this executor's token, unexpired) or is refused 403 stale_term, which the agent home's commit and abandon satisfy with the lease they already proved, and a replay of a completed turn is answered as before; an occurrence goes dispatched -> claimed and keeps its ID (its ledger row is removed and the next dispatch inserts it again, keyed by that ID, which every earlier term knows, so the same lease rule applies to the invocations route's complete for the ledger row of a put-back occurrence); the next admission of either is keyed by its attempt, so the spent run's settled reservation is never handed back. A turn the server's watchdog ended as uncertain with no answer and no outbox row can be put back too.

### A6. routes

Resume: once an item has been put back, every response of the invocations route about its message from the next claim on (claim, dispatch, complete, published, as in atum.agent-turns/1.2) and its recover, and every response about its occurrence (claim, dispatch, complete, published), carry resume {attempt (1 or 2), effect, tools} of the latest requeue (the shape of message resume.facts); an item never put back has no resume key, so a consumer that does not know it sees what it saw before.

### A7. agent.commit.request

Adopt: commit by the current term of an earlier term's DISPATCHED item is accepted when invocationId (or occurrenceId) is exactly the item's; the item is re-stamped to the committing term. The caller already proved it holds the agent's lease now and the earlier term's lease is gone, so only one term can ever commit it. The answer an earlier term produced just before a restart is delivered, not lost. dispatched by another term's item stays refused (403 stale_term).

### A8. agent.release.request

Release is accepted for an earlier term's item that was never dispatched, whoever took it (the item goes back to queued); an earlier term's DISPATCHED item still cannot be released (403 stale_term): it is put back with requeue or abandoned.

### A9. routes

A put-back occurrence belongs to no term's claim: whichever term holds the agent's lease and takes the item may dispatch it, and it is a resumed run, never a missed start (the catch-up window of its schedule does not apply to it); and because an occurrence keeps its ID, the occurrences route's complete is refused (403 wrong_state) for an occurrence that has been put back unless it only replays a completed one: a put-back occurrence is completed by commit (lease token, lease generation and queue item), and the invocations route's complete for its ledger row (room, "$atum-occurrence-<id>", the definition's digest) names the agent's current lease or is refused 403 stale_term as for a put-back message, so a stale process cannot end its new run by either route.

### A10. client

A controller whose requeue is refused or unanswered treats the item as it did before this amendment (a notice, never silence, never a run without a queued claim); a platform that has not shipped requeue answers it 400 invalid; a repeat of an applied requeue is answered with what was recorded (seq, queued, attempt) while the item is still where that requeue left it (queued, or taken again and not yet dispatched, on that attempt); once it has run again, been put back again or finished, the retry is obsolete and is refused as any requeue of such an item (409 not_taken or wrong_state). The platform and the controller can ship in either order.

## Rollout and rollback

The platform and the controller ship in either order (A10). Before the platform half, every new operation is refused and the controller behaves as it did. The migration is additive: a counter on the queue and on the occurrence, the occurrence's resume facts, a log table and five function bodies; its rollback restores the bodies byte for byte and is refused while a put-back message still awaits its next dispatch. Runbook: `docs/operations/2026-10-17-r3-cloud-platform-ops.md`.

## What does not change

Every other operation, shape, state machine, error and fixture of the base; the leases, fences, admission and billing of every other operation; the Mac executor's route (`atum.agent-turns/1.2`), which has its own `requeue`.
