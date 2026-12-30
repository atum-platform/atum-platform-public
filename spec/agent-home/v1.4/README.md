# `atum.agent-home/1.4`: P2.9 turn and access status vocabulary

- **Row:** Cloud parity P2.9: turn/access completion and never-silent access-mode notices. Authored on 2026-10-15; renumbered from the unmerged C1 /1.3 candidate on 2026-10-18 because merged R3 owns /1.3.
- **Base:** `atum.agent-home/1.2` at `spec/agent-home/v1.2`, pinned `bf0e20d7ee57549eba6c9434a230a76862db0e89b0dc57fbdf0a27818eb93881`. Every v1.2 fixture is carried byte-for-byte.
- **Provider:** DA status/outbox authority. **Consumers:** cloud controller, desktop and mobile status renderers.
- **Boundary:** contract and fixtures only. No migration, runtime, copy activation or production action is included.
- **Checked by:** the S1 author drift check plus both independent contract-pack checkers.

P2.9 adds four closed status codes without renaming any existing code. This is an additive overlay on /1.2 independent of R3's /1.3 requeue amendment; consumers that need both must vendor both pins. The controller publishes rendered user text; these wire values remain product-neutral and contain no Hermes or Matrix wording.

## 1. Four additive outcomes

`turn_limit` completes a bounded turn after preserving its home and partial conversation; a later owner message may continue it. `reminder_missed` completes one skipped occurrence and is published once against that job/event.

`stuck` keeps the owner's pending message and may appear only after five continuous minutes under one unchanged non-access refusal. `access_final` keeps the pending message but ends session rotation after 30 continuous days with access unavailable; normal assignment may attach again after access returns.

## 2. Copy and access remedy

`accessRemedy` is a consumer-owned five-locale copy key, not a client-settable authority field. `trial_expired` and `unfunded` append it; `stuck` and `access_final` use their own copy. The Matrix event body carries rendered text so an older client still shows the notice even when it does not know the new code.

The provider emits no claim that an operator was paged. Dedupe is per turn, occurrence, refusal episode or access lapse as frozen in `access-status.vectors.json`.

## 3. Rollout floor

A provider migration must widen both 0182 status checks before a controller emits these values. Desktop/mobile may learn the codes earlier because unknown status text remains renderable. Rollback first stops all 1.4 emitters, then proves no durable 1.4-only row would be made unreadable.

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
| `outbox.body` | controller → its own store | 9 accept, 6 reject |
| `hydration.vectors` | test vectors | 1 accept, 0 reject |
| `stop.vectors` | test vectors | 1 accept, 0 reject |
| `access.status.vectors` | test vectors | 1 accept, 0 reject |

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

The contract remains data-only. Its provider implementation is allocated migration 0240 after the merged Sprint R chain through 0239; Google custody follows at 0241.

## Conformance

A provider or consumer proves conformance in its own tests by loading this pack's fixtures: every `accept` fixture is produced or accepted, and every `reject` fixture is refused with the violation category its `contract.json` entry names. The two checkers here prove only that the pack is self-consistent; they are not a harness for any service. The `*.case.json`, `*.facts.json` and `*.vectors.json` fixtures are typed conformance evidence, not wire payloads.
