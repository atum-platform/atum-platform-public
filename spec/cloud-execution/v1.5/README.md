# `atum.cloud-execution/1.5`: settlement closes an unbilled call at its held ceiling (text amendment to `/1.4`)

- **Row:** Cloud parity P1b (owner decision P-D1 approved 2026-10-11), migration 0217. Authored on 2026-10-11.
- **Base:** `atum.cloud-execution/1.4` at `spec/cloud-execution/v1.4`, pinned `8693dd97359b9a1943cc5c82a1fcaf667bc590c068a69bc2936950c0f02c648c`, which amends `/1.3` and through it the earlier frozen versions. None is edited; this directory records the amendment beside them, and all earlier amendments still apply.
- **Shapes: unchanged.** Every type, message, invariant, state machine and fixture is the base's. This amendment fixes the accounting meaning of an already-allocated call at settlement and the gateway's handling of its later callback.
- **Status:** unmerged 1.5 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## A1. Normal settlement conservatively closes an allocated, unbilled call

Inside the reservation's existing row-locked settlement transaction,
`atum.cloud_admission_settle` sets every allocated model call whose
`charged_micro_protons` is still null to that call's
`ceiling_micro_protons`, then sums the calls and closes the reservation. This
is the same conservative money rule expiry already uses. It applies to every
funding source and closes the Stop, deadline, abandon, background-delegation and
bounded after-answer-review races without losing the turn's durable answer.

The DA completion wrappers read their receipts from the model-call table just
before settlement. Therefore the exact pre-close receipt may contain
`chargedMicroProtons: null` for an in-flight call. For comparison and for the
settlement fingerprint, that null is canonicalized to the call's held ceiling.
After the first transaction commits, both the exact original body with its null
and a retry that reads the ceiling now stored in the table produce the same
canonical fingerprint. The same settlement key then replays; a different key
or any other receipt still conflicts.

Each call was admitted only inside the reservation's remaining held model
budget, and the close function still rejects a total above the reservation
ceiling. Settlement can consume the hold but can never charge more than it.

## A2. A later model callback is an expected closed code

After settlement, `atum.cloud_admission_charge` continues to return
`{state: "denied", reason: "reservation_closed"}`. It never changes the
ceiling booked by A1. The gateway records this specific result as the expected
`reservation_closed` code and considers the callback handled; other malformed
or denied charge results remain `atum_cloud_accounting_unavailable`.

## What does not change

The reservation ceiling, per-call ceilings, compute settlement, trial-first
funding, wallet opt-in, expiry rule, keys, grants, routes and wire shapes are
unchanged. Fully billed completion behaves byte-for-byte as before. Rolling
0217 back restores the earlier normal-settlement refusal for an unbilled call;
already settled reservations remain settled and immutable.
