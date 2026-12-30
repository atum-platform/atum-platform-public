# Apple refund clawback — mobile-purchases/1.3

Owner amendment, 2026-11-11. Supersedes v1 §8 C2 and O2, and adds an opt-in total-only public projection to v1/v1.2. The earlier frozen packs remain historical bytes.
Migration 0445 implements this amendment; source only, verified on disposable native PostgreSQL, not deployed.

## Refund authority

Apple REFUND removes exactly the original transaction's credited total, even
when it has been spent. The wallet can become negative. No new spend, reservation,
direct usage charge, company transfer or trial spend is allowed while
the available wallet total is negative. Credits and reservation releases can repay
it. An already-open hold may settle to usage, revenue or any settlement
destination: it does not debit available value or deepen available debt. Ordinary spends cannot create debt. No shortfall is absorbed by Atum.

`atum.apple_refund_transaction(environment, transaction_id, notification_uuid)`
is service-only and reads a retained verified notice bound to that environment
and transaction. The existing `apple_record_transaction_v12` RPC persists verified
facts/notices and calls it atomically. Daily reconciliation supplies verified
`revocationDate` through that same RPC without a notification; this is the null
notification primitive path. The daily scheduler and Apple Server API client are
not implemented in this change.

| Notification | Effect |
|---|---|
| REFUND | One exact debit, state revoked. An unseen transaction becomes revoked with no credit. |
| REFUND_REVERSED | Restore precisely the prior refund's transfer legs, state credited, reference `apple-<env>:<transactionId>:reinstate:<n>` from 1. No original credit means no reinstatement; orphaned/tombstoned bindings never reinstate. |
| Redelivery / daily repeat | No additional movement. UUID deduplication plus transaction locks and event ordering cover distinct notification UUIDs and concurrent delivery. |

Refund ordering uses signed `revocationDate`, falling back to notification
`signedDate` when absent. Reversals use `signedDate`. Older/equal events cannot
undo a newer effect; a reversal received before its refund remains pending and
is applied with that older refund. Conversely, a newer REFUND received while
revoked remains pending and is applied after an older reinstatement. A reversal
received before first purchase delivery is retained and leaves `received` unchanged. A later genuine refund/reversal cycle gets
the next ordinal. Reconciliation must preserve Apple's event timestamps, never
substitute its observation time. A refund lacking revocationDate must retain
its original notification UUID/signedDate for replay.

PR #459 merged on 2026-10-05. Its migration 0190 remains held on the documented
production lineage; 0445 neither applies nor depends on it. Its original-transfer,
balanced-movement approach is reused. Its `ledger.claw_back` is deliberately not
called: it caps recovery, cannot overdraw, and permits only one refund per original
operation. Existing non-Apple operator refund policy is unchanged. In particular, operator
`ledger.reverse` of a purchase settlement stays blocked when its seller is in
Apple debt: only Apple authority can create debt.

Each Apple adjustment is one balanced operation with original immutable credit
legs. A private receipt authorizes only its exact accounts and amounts. All user
accounts retain `allow_negative_balance=false`; the core check admits only debt
backed by outstanding Apple refund receipts, and the shared movement function
refuses every ordinary debit that would use that exception. Negative bucket
balances may coexist with a recovered non-negative total; allocation uses only
positive buckets and checks the net total. Held balances remain non-negative.
`ledger.check_invariants()` retains its zero-sum, held and revenue checks and
replaces the unconditional user non-negativity check with refund-backed debt.

## Public projections

Clients opt in with **`X-Atum-Wallet-Projection: 1.3`** on every wallet and Apple
store/purchase request. Only that exact header value selects this pack's total-only
projection: products return `microProtons`, transaction `credited` returns
`microProtons`, and wallet/transaction `balances` return signed `available` and
non-negative `held`. The server validates the internal signed components and sum.
No split or exchange rate reaches opted-in responses. Account-token responses and
notification acknowledgements are unchanged in either mode. Wallet history shows
one total per Apple adjustment, with internal references stripped.

Without the header (including an unknown version), return the exact legacy JSON
keys, numeric types, values and serialization order from v1/v1.2 for ordinary
wallets: products/credited keep `paidMicroProtons` and `bonusMicroProtons`, balances
keep `available`, `paid`, `earned`, `promo`, `held`. Shipped iOS decoders reject both
missing and additional keys, and iOS/desktop balance decoders reject negatives.
The sole exception is legacy numeric clamping when Apple debt makes a field
invalid: `available=max(0, signed available)`; allocate that total over positive
buckets in spend order (promo, earned, paid), so each is nonnegative and their sum
still equals legacy available. Negative debt therefore appears as zero spendable
balance; after net recovery negative buckets are offset without overstating funds.
`held` and purchase-credit amounts retain their original meanings. The ledger and
the opted-in signed total are never clamped. This is display compatibility, not
spending authorization; all spends remain enforced in the shared ledger.

Adopting the header in iOS is a follow-up, **not a Shell deploy gate**. Legacy
clients continue to decode the default shape. Frozen v1/v1.1/v1.2 bytes are unchanged.

Sandbox refunds can be verified after allowlist removal. They cannot issue new
purchase value; reinstatement is bounded to an existing refund. Sandbox issuance
remains promo-only, and neither refund nor reinstatement resets lifetime usage.
Production remains closed: `check(environment='sandbox' or not apple_checkout_enabled)`
is unchanged. Opening it requires a separate owner decision.

## Verification and rollout

Run both contract checkers against this pack. The pgTAP suite
`supabase/tests/0445_apple_refund_clawback.test.sql` and
`scripts/test-apple-refund-races.py` require a disposable fully migrated DB; they
have passed in the disposable native harness (see the session log for counts). The race runner connects only to loopback,
to a disposable database named `apple_refund_tests`; it does not start a server.

Installation takes ACCESS EXCLUSIVE on Apple transactions for constant-default
columns (no table rewrite); new foreign keys take SHARE ROW EXCLUSIVE only on
referenced Apple tables. There are no new FKs into hot ledger accounts/operations
and no blocking table-level lock on any hot ledger table in 0445. Exact `_move`
leg checks and `_record` enforce the corresponding ledger integrity. Locks last
until commit, bounded by 5-second lock and 60-second statement timeouts. No balance
scan/backfill, no change to another product's schema or ledger source accounts,
no hot ledger table rewrite. Runtime refunds lock one transaction and the sorted
union of affected wallet/system account rows. Ordinary movement now locks all
wallet accounts of affected principals (including trial owners).

Apply only after independent review and disposable DB/concurrency tests. Do not
replay historical refunds automatically: reconcile retained verified notifications
through the RPC in a separately authorized operational pass. Do not roll back the
debt guard while any debt exists; corrections must use balanced entries. No remote
migration, Production opening, deploy, or service call is authorized by this pack.
