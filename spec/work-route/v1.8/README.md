# `atum.work-route/1.8` — Shared Company `T3 Work` Device-Services Operations & Personal Acceptance Floor

This additive amendment extends `atum.work-route/1.7` (base pin `ce5866d6ba8145e6a477fc775cfb07bac7a67a75f1256c1c063e30aaefc6e849`) with the **eleven** device-services POST operations and the versioned Personal acceptance floor refusal required by `REQ-SPACE-WORK-SPLIT-01` Phase 2 (`atum.company-work/1`, pinned `ea76cb7fee5e2e4ba2ffccdc61c5922f15fee125c747ab65e9235985fb525ffc`). All `/1` through `/1.7` shapes, rules, and fixtures remain byte-identical.

## 1. Added Device-Services Operations (`POST /api/matrix/v1/device-services`)

Platform derives the authenticated caller from the verified owner bearer token and enforces the client-trust invariant: custodian, designation identity, epochs, `agen`, actor attribution, funding state, settlement results, and authoritative timestamps are written by SQL only.

| # | Operation | Auth / Proof | Rollout Gate | Request / Response |
|---|---|---|---|---|
| 1 | `work_floor_read` | Owner bearer only (Personal read) | **Exempt** (§20 Amendment R4-2: always callable while Unit 2 is installed, even with rollout off or entitlement removed and Work block absent) | `work.1.8.floor_read.request` / `.response` |
| 2 | `company_work_host_designate` | Signed `DesignateRequest` (Mac identity P-256 P1363; first designation & in-place resume) | Enforced | `work.1.8.company_host_designate.request` / `.response` |
| 3 | `company_work_host_statement_set` | `HostOp` proof + signed `HostStatement` + Ed25519 `environmentSig` (`ttlMs` `1..900,000` ms) | Enforced | `work.1.8.company_host_statement_set.request` / `.response` |
| 4 | `company_work_host_sync` | `HostOp` proof (30 s cadence; accepts last known epoch in non-final states) | Enforced | `work.1.8.company_host_sync.request` / `.response` |
| 5 | `company_work_ticket_redeem` | `HostOp` proof (online commit point & 120 s conditional recovery) | Enforced | `work.1.8.company_ticket_redeem.request` / `.response` |
| 6 | `company_work_ticket_settle` | `HostOp` proof (host-reported outcome; server clock writes `settledAt`) | Enforced | `work.1.8.company_ticket_settle.request` / `.response` |
| 7 | `company_work_run_open` | `HostOp` proof (serial daily pool + company ledger hold; fresh random 43-char grant delivery) | Enforced | `work.1.8.company_run_open.request` / `.response` |
| 8 | `company_work_run_close` | `HostOp` proof (transitions run to `closing`/`settled`, 10-minute late-usage grace) | Exempt for already-open runs | `work.1.8.company_run_close.request` / `.response` |
| 9 | `company_work_cleanup_claim` | Signed `CleanupClaim` by claimant's own device key (bound to `homeId`, `transition`, `kind`) | **Exempt** (§9.5, works when company closed) | `work.1.8.company_cleanup_claim.request` / `.response` |
| 10 | `company_work_cleanup_receipt` | Signed `CleanupReceipt` by claimant device (`seal`/`sealed` never releases custody; `erase`/`erased` releases custody and discharges earlier superseded/historical obligations per §20 Amendment R4-1) | **Exempt** (§9.5, works when company closed) | `work.1.8.company_cleanup_receipt.request` / `.response` |
| 11 | `company_work_cleanup_status` | Owner bearer (content-free: `resumable` \| `erase_required` \| `none`) | **Exempt** (§9.5, works when company closed) | `work.1.8.company_cleanup_status.request` / `.response` |

## 2. Versioned Personal Acceptance Floor Refusal (`Atum-Work-Floor: 1`, §4.4)

When a Personal Work operation carries header `Atum-Work-Floor: 1` and is blocked by the durable acceptance floor (`personal_floor_epoch`), Platform returns HTTP `409` with `work.1.8.personal_floor_refusal.response`:

```json
{
  "error": "fresh_acceptance_required",
  "details": {
    "reason": "fresh_acceptance_required",
    "minimumAcceptanceEpoch": 8
  }
}
```

Without `Atum-Work-Floor: 1`, Platform returns legacy refusal bytes (`stale_epoch` or `route_closed`) unchanged.

## 3. Amendment conformance

Register `evaluateCompanyWorkSchemaInvariants` from `@atum/protocol/company-work` for the Ajv 2020 keyword `x-atum-invariants`. This includes the inherited numeric checks. `amendment-cases.json` supplies conformance inputs for two additional schemas. These inputs model server state and never travel in a device request.

- For one home with all runs settled, a seal keeps B1 and Unit 1 rollback blocked. Work off at transition 2, resume, then release and erase at 3 must discharge both transitions and clear their device references. Only server history can establish completeness.
- With Unit 2 installed, the owner bearer alone can recover floor 8 at route epoch 7 even when rollout and entitlement are off and the optional Work block is absent. Drain at 7 before fresh acceptance at 8. An advanced route counter alone never proves acceptance.

## 4. Verification

```bash
pnpm verify:company-work-contract
```
