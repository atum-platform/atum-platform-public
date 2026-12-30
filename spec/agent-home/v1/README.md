# `atum.agent-home/1`: the agent queue, home pointer, status outbox, S3 layout and hydration allowlist

- **Row:** S1 C0 (one agent everywhere). Authored by the launch coordinator on 2026-10-04 as part of the one contracts PR (P-1).
- **Provider(s):** DA (WS-1): queue, home pointer, outbox, in one transaction with the invocation ledger.
- **Consumer(s):** CX controller (WS-2): inbox, queue worker, home store, outbox publisher.
- **Status:** unmerged v1 candidate; frozen only when merged. `contract.json` uses the checker's `frozen` enum for a pin-ready candidate, not evidence of merge or deployment. It defines wire shapes, states and rules; it builds no route, migration, service or host and changes nothing in production.
- **Canonical JSON** is the one platform function, `packages/protocol/src/host-fs.ts` `canonicalJson` (NFC, sorted keys, no whitespace, safe integers). atum-app vendors this pack's fixtures with their pinned SHA under `packages/device-protocol/fixtures/<pack>/`.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

This pack freezes the controller `agent` resource (S1 build plan §3.5): the per-agent FIFO queue, the durable home generation pointer, the status outbox, the S3 object layout, the home manifest and the hydration allowlist. DA (WS-1) provides it; the cloud brain (WS-2) consumes it. C0 data only.

One writer, one queue per agent. `commit` runs the pointer update, its history, the outbox row and the invocation `complete` **in one transaction**, fenced by the lease term and the expected home generation; a stale controller is refused with `stale_term` or `stale_generation`. Every outcome publishes something, so a turn never ends in silence.

## The queue and the home

`enqueue` is idempotent on the queue's unique keys (`(agent, room, event)`, `(agent, occurrence)`, `(agent, parent, waitDevice)`). `take` returns the oldest queued item and the `stale` seqs of items a prior generation took; `dispatched`, `release`, `commit`, `learn` and `abandon` move it through the `queue_item` machine. `commit` and `learn` advance the pointer by exactly one generation (`expectedGeneration + 1`), the pack's two arithmetic invariants.

Queue limits are 100 live items per agent and 200 per owner (`queue_full`). `abandon` of a dispatched item completes as `uncertain` (a reservation exists); a pre-dispatch item is dropped. Both write a status outbox row.

## S3 layout and sealing

Home bytes, manifests and sealed outbox bodies live in `atum-agent-homes-<account>`, versioned, no delete. Blobs are content-addressed so unchanged files deduplicate. Each object is AES-256-GCM-sealed under a per-agent HKDF subkey of the workload key, with the object kind and plaintext SHA-256 as associated data (see `s3.sealing`). Prompt content never lands in DA.

## The home manifest and hydration

The manifest separates `hermes/` (written by the sandbox, untrusted) from `controller/` (written only by the controller, never hydrated). On hydrate the allowlist admits only `state.db`, the other Hermes `*.db` stores, `SOUL.md`, `memories/**`, the agent's own `skills/**` and `cron/jobs.json`; everything else — `config.yaml`, `.env`, `auth.json`, `plugins/`, sidecars, non-regular files, anything outside the list — is denied. The `hydration.vectors` file is the worked decision table, caps 512 MiB / 20,000 files / 512-byte paths.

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
| `agent.take.response` | DA → controller | 2 accept, 0 reject |
| `agent.dispatched.request` | controller → DA | 1 accept, 0 reject |
| `agent.release.request` | controller → DA | 1 accept, 0 reject |
| `agent.commit.request` | controller → DA | 4 accept, 4 reject |
| `agent.commit.response` | DA → controller | 1 accept, 0 reject |
| `agent.learn.request` | controller → DA | 1 accept, 1 reject |
| `agent.learn.response` | DA → controller | 1 accept, 0 reject |
| `agent.abandon.request` | controller → DA | 1 accept, 0 reject |
| `agent.abandon.response` | DA → controller | 2 accept, 0 reject |
| `agent.outbox.request` | controller → DA | 1 accept, 0 reject |
| `agent.outbox.response` | DA → controller | 1 accept, 0 reject |
| `agent.published.request` | controller → DA | 1 accept, 0 reject |
| `agent.home.request` | controller → DA | 1 accept, 0 reject |
| `agent.home.response` | DA → controller | 2 accept, 0 reject |
| `agent.ok.response` | DA → controller | 1 accept, 0 reject |
| `agent.error` | DA → any caller | 3 accept, 0 reject |
| `home.manifest` | controller → its own store | 1 accept, 2 reject |
| `outbox.body` | controller → its own store | 2 accept, 1 reject |
| `hydration.vectors` | test vectors | 1 accept, 0 reject |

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

No SQL ships in C0; these numbers are reserved so the lanes do not collide. If another lane lands first, renumber at merge — the migrations are additive and independent.

## Conformance

A provider or consumer proves conformance in its own tests by loading this pack's fixtures: every `accept` fixture is produced or accepted, and every `reject` fixture is refused with the violation category its `contract.json` entry names. The two checkers here prove only that the pack is self-consistent; they are not a harness for any service. The `*.case.json`, `*.facts.json` and `*.vectors.json` fixtures are typed conformance evidence, not wire payloads.
