# `atum.agent-home/1.6`: effect-none cloud requeues are bounded by age

- **Row:** Turns-never-lost platform backstop: effect-none cloud requeues by age, migration 0257. Authored on 2026-10-20.
- **Base:** `atum.agent-home/1.3` at `spec/agent-home/v1.3`, pinned `bee482592b6a3a7fcc66adad77016cdbf7a6faf2ba0ed74514e730fbc403e58b`. Every 1.3 fixture is carried byte-for-byte; only the response/resume attempt bound widens.
- **Provider:** DA controller-agent authority (migration 0257). **Consumer:** the cloud controller release carrying atum-app `d686151018`.
- **Overlay:** 1.6 follows R3's requeue 1.3 line. The independently allocated 1.5 home/liveness overlay follows 1.4; consumers needing both vendor both pins.
- **Checked by:** the S1 author drift check, both independent contract-pack checkers, and `packages/protocol/test/agent-home-1.6.test.ts`.

A dispatched run that provably did nothing is safe to retry until time, not an arbitrary count, expires. Chat/follow-up items get 30 minutes; routine occurrences get 5 minutes. Runs that made model/tool progress retain the two-attempt fence, so work is never repeated blindly.

## 1. Age is the effect-none backstop

The first queue age survives later queue-wait resets through the private requeue log. The boundary is inclusive: a requeue at the window is accepted, one after it is refused `409 wrong_state`.

The widened attempt field is an additive wire change. Values 1 through 100 are representable; the controller's increasing retry delays make the age windows the operative bound.

## 2. Effectful runs stay fenced

A `read_only` or `side_effect_possible` request is still refused after two prior requeues in total. Earlier `none` attempts do not reset or evade that fence.

## 3. Rollout order

Apply migration 0257 before releasing the controller that depends on attempts above two. Releasing the controller first remains safe but preserves the old honest terminal notice until the platform migration lands.

## Routes

```
{
  "controller": {
    "base": "/api/matrix/v1/cloud/controller",
    "operations": {
      "POST /agent": [
        "agent.requeue.request"
      ]
    }
  }
}
```

## Messages

| Message | Direction | Fixtures |
|---|---|---|
| `agent.requeue.request` | controller → DA | 3 accept, 9 reject |
| `agent.requeue.response` | DA → controller | 4 accept, 2 reject |
| `resume.facts` | DA → controller | 4 accept, 4 reject |

## State machines

- **`queue_item_requeue`**: states `queued`, `waiting_device`, `taken`, `done`, `dropped`; terminal `done`, `dropped`.

## Parameters (frozen)

```
{
  "requeue_limit": 2,
  "resume_tools_max": 12,
  "none_requeue_attempt_max": 100,
  "chat_none_retry_window_ms": 1800000,
  "occurrence_none_retry_window_ms": 300000
}
```

## Reserved migration numbers

- **0239** — R3 cloud half: cloud_requeues, requeue on atum.cloud_controller_agent, resume on recover and the occurrence JSON, adopt and release of an earlier term's items.

Migration 0257 widens the stored attempt envelope and replaces only `atum.cloud_controller_agent`; it changes no public grant or role.

## Conformance

A provider or consumer proves conformance in its own tests by loading this pack's fixtures: every `accept` fixture is produced or accepted, and every `reject` fixture is refused with the violation category its `contract.json` entry names. The two checkers here prove only that the pack is self-consistent; they are not a harness for any service. The `*.case.json`, `*.facts.json` and `*.vectors.json` fixtures are typed conformance evidence, not wire payloads.
