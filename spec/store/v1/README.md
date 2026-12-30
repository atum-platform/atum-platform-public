# atum.store/1 — installed Store wire baseline

Plan2 ST-0, owner-authorized 2026-10-06. Frozen after merge; amend by version.
Authority is Marketplace for catalog/purchases/entitlements, Shell for the account and
assistant binding, and the existing Proton ledger for money. Every amount is an exact
nonnegative safe-integer micro-Proton amount. Requests never name principal, payer or price.
Idempotency-Key is a UUID transport header; a retry reuses it and the identical intent.
Purchase-list pagination is not introduced. A cancellation request body is exactly {}.

This records the unchanged v0.18.2 validator (atum-app tag at ac37ee98370a32e552d46b13d418f750adfb95bf).
The test-only verbatim donor is packages/store-contract/test/installed-v0182-validator.ts,
SHA-256 b98d75679fe2ce5f5157914fb1695b116323cdaec3007e13a6685a606e91ef40.
Run both independent checkers and the actual platform and installed consumer imports:

    pnpm verify:store-contracts
    pnpm --filter @atum/store-contract test

Known consumer behavior: unknown response keys are stripped; request keys are strict.
delivery is cloud|bundled only; offer may already be null; pets have a null assistant
and subscription, skills have an assistant but no subscription, hires have both.
One invalid row rejects the entire list, so no partial list is returned. A granted or
completed result requires its entitlement and matching item/assistant identities.
Refusals are durable and happen before any hold: the frozen codes are in purchase_result.
already_owned has purchase:null and does not create a charge. Cancel stops renewal,
retains access until renewAt, and transitions to lapsed at period end. It never refunds.
The purchase machine starts when a facade purchase exists, after pre-hold refusals.
Completed cannot reopen delivery but can become reversed through an operator refund,
as the existing Marketplace reversePurchase path allows; reversed is terminal.

The data checkers describe canonical records and relations. They are not replacements
for the real parsers: dynamic locale keys and values, UTF-16 text bounds and calendar
parsing are proved by executable consumer tests. Unknown offer keys can be ignored by
installed parsers; offers in this canonical pack use only the published fields.
State loading/empty/error/partial/denied: empty is a valid successful list, unreadable
or invalid is an error, one bad row rejects all, and refused is a named result. Never
report an unavailable read as an empty list. The synthetic source:gift 0.18.3 stopgap
is accepted and stripped by installed parsers; it does not imply a grant ledger exists.
