# `atum.agent-home/1.1`: `atum.agent-home/1` plus full stale items, `reply_unreadable`, and Stop by synthetic event

- **Row:** Cloud program P-1 (cloud program plan §4.4): agent-home/1.1, stale items, reply_unreadable, Stop by synthetic event. Authored by the launch coordinator on 2026-10-05 in the cloud program's contracts PR (P-1).
- **Base:** `atum.agent-home/1` at `spec/agent-home/v1`, pinned `cb624861e0fa3c04a33f3ba7d6be141e05fb6fbd0935c6884d018877d7556fd9`. **Additive:** every v1 type, message, invariant, state machine and fixture is carried unchanged (the authoring harness checks that each base schema is kept or only widened, and that each base fixture is carried byte for byte); 1.1 adds one optional field to `agent.take.response`, a fourth variant to `outbox.body` (a `resuming_on_device` notice with `stopEvent`), one value to `status_code`, and the `stop.vectors` conformance shape.
- **Provider(s):** DA (WS-1): queue, home pointer, outbox, in one transaction with the invocation ledger.
- **Consumer(s):** CX controller (WS-2): inbox, queue worker, home store, outbox publisher; Owner clients (desktop, phone): Stop of a follow-up or an occurrence.
- **Status:** unmerged 1.1 candidate; frozen when merged, and never edited after (an amendment is a new version directory). It defines wire shapes, states and rules; it builds no route, migration, service or host and changes nothing in production.
- **Canonical JSON** is the one platform function, `packages/protocol/src/host-fs.ts` `canonicalJson`. atum-app vendors this pack in place of v1 (it is a superset) under `packages/device-protocol/fixtures/`. `version` is the string `"1.1"`.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

WS-2 built the cloud brain against `atum.agent-home/1` and recorded three gaps that only the contract can close (its session log, follow-ups 2 and 3). 1.1 closes them without changing anything v1 already says. **The owner is still always a person**: an organization owner or payer (the company AI release) is a later, additive `agent-home/2`, not part of 1.1.

## 1. `take` names its stale items

In v1, `agent.take.response.stale` lists only the sequence numbers of items an older lease term took. A controller that lost its local state (a restart onto a fresh volume, a restore) cannot tell the owner what happened to them: it has no room to post in, so each stays `taken` forever (it does not block the queue). 1.1 adds `staleItems`: for each seq in `stale`, in the same order and with the same seqs, the item's `source`, the `takenLeaseGeneration`, whether it was `dispatched`, and, when the queue row has them, its `roomId`, `eventId`, `occurrenceId`, `parentInvocationId`, `waitDeviceServiceId` and `invocationId`. That is enough to abandon the item with a `couldnt_confirm` notice in the right room, replying to the right message, and to name the computers a dispatched invocation may have reached (S1 build plan §5, test 7).

DA (0182, P-2) sends `staleItems` whenever `stale` is non-empty. It is optional only so every v1 fixture stays valid: a controller whose response parser is strict must speak 1.1 before a DA that sends it is deployed (A-1 vendors this pack before P-2 deploys; neither is in production today). The checkers cannot relate the two arrays, so the rule is the controller's: it ignores a `staleItems` entry whose seq is not in `stale`, and handles a seq in `stale` that has no entry as v1 does (from its own record, or not at all).

## 2. `reply_unreadable`

A reply carries the words it quotes. When the quoted message can't be read and checked (it is gone, or not the owner's or the agent's), the controller never answers the bare words; in v1 the only notice it could post was `failed`. 1.1 adds the status code `reply_unreadable`: the controller abandons the item (`reason: "unsupported"`) with a `status` outbox row carrying it, and the owner reads "I can't read the message you replied to". It is a `status` code only: an `answer` row or body never carries it. DA's `status_code` checks (0182, P-2) admit it.

## 3. Stopping a follow-up or an occurrence

A follow-up (a turn resumed when a Mac comes back) and a scheduled occurrence are claimed in the invocation ledger under **synthetic events**, not under an owner's message: `$atum-followup-<parentInvocationId>.<waitDeviceServiceId>` in the item's room, and `$atum-occurrence-<occurrenceId>` in the schedule's room (`synthetic_events` in `contract.json`). The queue item of a follow-up still names the owner's message, which is re-read, and the answer still replies to it. So an owner's Stop that names the owner's message reaches only the original turn, which ended with `resuming_on_device` and answers `completed`; the follow-up runs on.

To stop one, the owner's client sends `atum.cloud-execution/1` `POST /cloud/stop` with the unchanged turn target `{kind: "turn", roomId, eventId}` naming the **synthetic event**. DA records it under `(room, event, agent)` like any turn's stop. A follow-up's later claim is refused `403 stopped`, and an occurrence's dispatch is skipped as `stopped` (0181 already checks this key; P-2); the controller then abandons the item with a `stopped` notice. One already dispatched is `stop_requested`. No route or SQL changes: the deployed route and `atum.cloud_stop_request` already accept any `$`-prefixed event. `stop.vectors` gives the target for each kind of item.

The client learns the synthetic event from the notice: a `resuming_on_device` status body may carry `stopEvent` (a fourth `outbox.body` variant, in which `statusCode` can only be `resuming_on_device`), and the controller publishes it beside `status` as `io.atum.result.stopEvent`. No other status code carries it: `resuming_on_device` is the only notice about work that has not ended. An occurrence that has published nothing yet can be stopped only by a client that already knows its ID.

## Routes

```
{
  "controller": {
    "base": "/api/matrix/v1/cloud/controller",
    "operations": {
      "POST /agent": [
        "agent.abandon.request",
        "agent.commit.request",
        "agent.dispatched.request",
        "agent.enqueue.request",
        "agent.home.request",
        "agent.learn.request",
        "agent.outbox.request",
        "agent.published.request",
        "agent.receipt.request",
        "agent.release.request",
        "agent.take.request",
        "agent.wake.request"
      ]
    }
  }
}
```

## Messages

| Message | Direction | Fixtures |
|---|---|---|
| `agent.enqueue.request` | controller → DA | 4 accept, 2 reject |
| `agent.enqueue.response` | DA → controller | 2 accept, 0 reject |
| `agent.receipt.request` | controller → DA | 1 accept, 0 reject |
| `agent.wake.request` | controller → DA | 1 accept, 0 reject |
| `agent.wake.response` | DA → controller | 1 accept, 0 reject |
| `agent.take.request` | controller → DA | 1 accept, 0 reject |
| `agent.take.response` | DA → controller | 4 accept, 2 reject |
| `agent.dispatched.request` | controller → DA | 1 accept, 0 reject |
| `agent.release.request` | controller → DA | 1 accept, 0 reject |
| `agent.commit.request` | controller → DA | 4 accept, 4 reject |
| `agent.commit.response` | DA → controller | 1 accept, 0 reject |
| `agent.learn.request` | controller → DA | 1 accept, 1 reject |
| `agent.learn.response` | DA → controller | 1 accept, 0 reject |
| `agent.abandon.request` | controller → DA | 2 accept, 0 reject |
| `agent.abandon.response` | DA → controller | 2 accept, 0 reject |
| `agent.outbox.request` | controller → DA | 1 accept, 0 reject |
| `agent.outbox.response` | DA → controller | 2 accept, 0 reject |
| `agent.published.request` | controller → DA | 1 accept, 0 reject |
| `agent.home.request` | controller → DA | 1 accept, 0 reject |
| `agent.home.response` | DA → controller | 2 accept, 0 reject |
| `agent.ok.response` | DA → controller | 1 accept, 0 reject |
| `agent.error` | DA → any caller | 3 accept, 0 reject |
| `home.manifest` | controller → its own store | 1 accept, 2 reject |
| `outbox.body` | controller → its own store | 4 accept, 4 reject |
| `hydration.vectors` | test vectors | 1 accept, 0 reject |
| `stop.vectors` | test vectors | 1 accept, 0 reject |

## State machines

- **`queue_item`**: states `queued`, `waiting_device`, `taken`, `done`, `dropped`; terminal `done`, `dropped`.
- **`outbox_row`**: states `committed`, `published`; terminal `published`.

## Parameters (frozen)

```
{
  "live_items_per_agent": 100,
  "live_items_per_owner": 200,
  "claim_ms": 120000,
  "home_max_bytes": 536870912,
  "home_max_files": 20000,
  "home_path_max_bytes": 512,
  "quiesce_max_ms": 60000,
  "outbox_body_max_bytes": 262144
}
```

## Reserved migration numbers

- **0181** — WS-1: occurrences per atum.cloud-execution/1 §9 (claim/dispatch/complete/published at /cloud/controller/occurrences), which enqueue into this pack's queue (reserved as 0177 in C0).
- **0182** — WS-1: cloud_agent_queue, cloud_agent_home, cloud_agent_home_history, cloud_agent_outbox, atum.cloud_controller_agent (reserved as 0175 in C0; after 0180 and 0181, which it references).

1.1 reserves no new number: 0182 (WS-1, unmerged) implements `staleItems` and admits `reply_unreadable` in its `status_code` checks before it is first applied.

## Conformance

A provider or consumer proves conformance in its own tests by loading this pack's fixtures: every `accept` fixture is produced or accepted, and every `reject` fixture is refused with the violation category its `contract.json` entry names. The two checkers here prove only that the pack is self-consistent; they are not a harness for any service. The `*.case.json`, `*.facts.json` and `*.vectors.json` fixtures are typed conformance evidence, not wire payloads.
