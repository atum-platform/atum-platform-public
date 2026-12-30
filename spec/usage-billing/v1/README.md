# `atum.usage-billing/1`: at-cost usage lines on the Proton ledger

Status: frozen. Contract slice C0 of the cost pass-through plan (COST-PT,
owner rulings 2026-11-01/02). Migration 0393 (slice P1) is the first provider:
it adds the rate table, the append-only usage-line table and the direct usage
charge. Nothing in this pack turns a meter on; P3 (cloud compute), P4 (daily
storage and invite email), P6 (standing and notices) and P7 (30-day purge)
activate their parts separately.

## What a user pays for

A user pays only for what they directly use for themselves (owner rule 2).
Every usage charge is a metered quantity times a published, at-cost unit rate,
and is final when charged. There is no shared-cost pool and no monthly true-up.
AI inference is not a usage-billing category: it keeps its existing 1.5×
gateway price (15,000 bps) and its existing hold/settle path.

| Category | Unit | Payer | Charged by |
|---|---|---|---|
| `cloud_compute` | `slot_second` (wall seconds of one sandbox slot) | turn's payer | P3, on the turn's existing settle |
| `agent_home_storage` | `byte_hour` | agent's owner or company | P4, daily direct charge |
| `drive_storage` | `byte_hour` | person (personal space) or company (company Drive) | P4, daily direct charge |
| `embeddings` | `token` | personal or company by source lineage | 0262 meter (P2 sets its markup to 10,000) |
| `invite_email` | `message` | the inviting company | P4, daily direct charge |
| `cloud_computer` | reserved | — | its own slice; no unit is defined yet, so every `cloud_computer` rate or record is refused |

## Price

One Proton is 1,000,000 micro-Protons; every amount is a nonnegative safe
integer. A rate revision states `supplierMicroUsd` per `perUnits` units, the
`usdVndRate` (27,000 today) and `markupBps`, which is exactly 10,000 (at cost)
for every usage category. The cost of a quantity is

```
costMicroProtons = floor(quantity × supplierMicroUsd × usdVndRate × markupBps / (perUnits × 10,000))
```

which is `atum_private.proton_charge` (0109) for the same micro-USD, in
micro-Protons, rounded down. Rounding down never charges above cost; the
remainder (under 1 µP per line) is Atum's. Storage rates use AWS units: a GB is
2^30 bytes and a month is 730 hours, so `perUnits` for a GB-month is
783,831,531,520 byte-hours.

Rates are revisions: `<category>@<yyyymmdd>.<n>`, each with an
`effectiveFrom`. A usage is priced by the revision in effect at its
`usageStart`. Revisions are append-only and only ever take effect in the future.

## Usage record and usage line

A meter (`meter_to_ledger`) names the payer, category, unit, quantity, usage
window, a source reference and its idempotency key. It never names a price,
rate, amount or split: the ledger derives all of them. The payer comes from the
usage's lineage, never from who asked: company work (a company channel,
project, brain, Drive, Company AI) is paid by the company wallet, and is never
charged to a member's wallet. The ledger refuses a `company` record whose payer
is a person and a `personal` record whose payer is a company.

The ledger answers with a `usage.record.result`: `recorded` with the stored
`usage.line`, or `nothing_due` (a quantity that costs less than 1 µP) with no
line and no ledger operation. The same idempotency key with the same record
returns the same line; the same key with any other value is refused
(`ledger_idempotency_conflict`). A line is never updated or deleted. A mistaken
charge is corrected by `ledger.reverse` of its operation, which returns to each
bucket (promo, earned, paid) exactly what it gave, once; a second reversal is
refused. The line stays as recorded and names that reverse operation in
`reversal` (null while it stands); the wallet entry shows `reversed`.

The quantity and every amount are JSON safe integers (at most 2^53 − 1); a
record whose quantity or price exceeds that is refused before anything moves.

Rate publication and usage recording are serialized per category: a new
revision takes effect strictly after it is published, a recording waits for a
publication in progress, and a revision that would re-price usage already
recorded at or after its start is refused. A stored line therefore always names
the revision that the published history selects for its `usageStart`.

A line accounts for its whole cost:
`costMicroProtons = chargedMicroProtons + coveredMicroProtons + shortfallMicroProtons`.

- `funding: wallet` debits the payer's available buckets in the ledger's spend
  order, promo first, then earned, then paid. `split` records exactly what came
  from each, so the promotion reserve can value the promo share at supplier
  cost. A line never overdraws: when the balance is short it charges what is
  available (`partial`) or nothing (`unfunded`), and the rest is
  `shortfallMicroProtons`, absorbed by Atum. A shortfall is the seam P6 reads
  to mark the payer suspended.
- `funding: trial` (the cloud trial's seconds) and `funding: included` (paid
  access until `paid_through`) charge nothing; the whole cost is
  `coveredMicroProtons` so the reserve report can value it.
- `operation` is the ledger operation that moved the Protons: the direct
  charge (kinds `usage_storage`, `usage_email`) or, for compute, the turn's
  settle. It is null exactly when nothing was charged, and `reversal` can be
  set only on a line that has an operation.

## Wallet projection, standing and notices

`wallet.usage.entry` is the owner-facing projection a later wallet history
(P8) shows: one line per payer, category and day for storage, one per turn for
compute. It carries no payer, source, supplier price or balance.

`payer_standing` is the per-payer lifecycle P6 and P7 implement:
`active → low → suspended → purging → purged`. A top-up returns any state
before `purged` to `active`; data a purge already erased stays erased.
`standing.notice` is the one-line message (low balance, suspended, 7 days and
1 day before the purge) and carries no Proton amount or balance. The purge's
own receipt is defined by the P7 amendment on the agent-home erase contract.
