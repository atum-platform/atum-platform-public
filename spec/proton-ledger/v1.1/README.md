# Proton ledger C1 additive contract (Apple source)

Built, not deployed: migration `0439_apple_proton_purchases.sql`, Phase 1 of
`atum.mobile-purchases/1` d1. The v1 contract remains unchanged. All amounts,
locking, spend order, replay/conflict behavior and balance invariants remain v1.

Additional system account: `topup_apple` (`system:topup_apple`, `PROTON_MICRO`),
a source allowed to go negative but never positive. Apple credits never draw
from PayOS's `topup` source.

`ledger.topup_apple(p_principal uuid, p_amount bigint, p_reference text, p_key text)`
credits the principal's paid bucket from `topup_apple`. It uses the existing
`topup` operation kind and records `source: "topup_apple"` in its result.
References are `apple:<environment>:<transactionId>:paid` **only for the key**;
the operation reference is `apple-<environment>:<transactionId>`. The source is
internal: no API role may invoke this function. The service-only atomic
`atum.apple_record_transaction(text,uuid,jsonb,jsonb)` wrapper is its only
application entry point, recording the transaction row and both ledger legs
in one commit. The bonus uses `ledger.grant_promo` and the `:bonus` key.

Apple bonuses and paid credits never expire. No refund execution is added.
C2 must use the recorded original source, rather than assuming that a `topup`
operation came from PayOS. Refund/clawback implementation, consumption reporting
and reconciliation remain Phase 2. Recorded shortfall columns represent Atum's
loss; later purchases must never silently pay it back.

Owner amendment 2026-11-10: `spec/mobile-purchases/v1.2` and migration 0440
supersede the Sandbox half of this earlier draft. `topup_apple` is now
Production-only. Sandbox uses internal `ledger.grant_apple_sandbox` from
`topup_apple_sandbox` directly into promo, kind `grant_promo`, with source and
environment tags and `apple:sandbox:<transactionId>:promo`. Operator eligibility
and a monotonic per-principal lifetime quota guard the atomic transaction RPC.
No service API can call the primitive or manage/reset quota. The first sandbox
deployment must include both 0439 and 0440; 0440 refuses old Sandbox paid rows.
