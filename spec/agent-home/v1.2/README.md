# `atum.agent-home/1.2`: larger answer outboxes and 64 cloud schedules

- **Row:** Cloud parity P0b: larger answer outboxes and up to 64 cloud schedules. Authored on 2026-10-11.
- **Base:** `atum.agent-home/1.1` at `spec/agent-home/v1.1`, pinned `1008da8a46854551d602181b96713874311818f7ce0437ff96beb13f59788bab`. Every v1.1 shape and fixture is carried; only the three maxima below widen.
- **Provider(s):** DA (WS-1): queue, home pointer, outbox, in one transaction with the invocation ledger.
- **Consumer(s):** CX controller (WS-2): inbox, queue worker, home store, outbox publisher; Owner clients (desktop, phone): Stop of a follow-up or an occurrence.
- **Status:** unmerged 1.2 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both independent pack checkers, monotonic-bound tests and author drift check).

The limits release already makes the cloud controller preserve long answers in deterministic Matrix parts and exports up to 64 runnable schedules. This additive pack lets its durable home and outbox represent those values without changing routes, states, identifiers, trust, funding or publication semantics.

## 1. Widened bounds

`parameters.outbox_body_max_bytes` is 2,097,152 bytes (from 262,144). The `answer` variant of `outbox.body` accepts 524,288 Unicode code points (from 65,536). `home.manifest.controller.schedules` accepts 64 entries (from 16). Every smaller v1.1 value remains valid.

The authoring harness treats schema minima moving down, schema maxima moving up, and this named byte-ceiling parameter moving up as additive. Its regression tests reject the inverse and reject changes to unrelated scalar parameters.

## 2. Rollout and rollback floor

The platform pack lands before a controller advertises `atum.agent-home/1.2`. Once any home contains more than 16 schedules, or any outbox body uses the larger v1.2 limits, a v1.1 controller cannot safely take its lease: it would reject that durable state. Operations record that runtime floor and roll forward rather than handing such a home to an older controller.

This pack changes no production row and allocates no migration. Its concrete 64/65-schedule and 524,288/524,289-answer fixtures prove both sides of the new boundaries.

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
| `home.manifest` | controller → its own store | 2 accept, 3 reject |
| `outbox.body` | controller → its own store | 5 accept, 5 reject |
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
  "outbox_body_max_bytes": 2097152
}
```

## Reserved migration numbers

- **0181** — WS-1: occurrences per atum.cloud-execution/1 §9 (claim/dispatch/complete/published at /cloud/controller/occurrences), which enqueue into this pack's queue (reserved as 0177 in C0).
- **0182** — WS-1: cloud_agent_queue, cloud_agent_home, cloud_agent_home_history, cloud_agent_outbox, atum.cloud_controller_agent (reserved as 0175 in C0; after 0180 and 0181, which it references).

1.2 allocates no migration. The controller runtime and its vendored pack move together before the larger durable values are written.

## Conformance

A provider or consumer proves conformance in its own tests by loading this pack's fixtures: every `accept` fixture is produced or accepted, and every `reject` fixture is refused with the violation category its `contract.json` entry names. The two checkers here prove only that the pack is self-consistent; they are not a harness for any service. The `*.case.json`, `*.facts.json` and `*.vectors.json` fixtures are typed conformance evidence, not wire payloads.
