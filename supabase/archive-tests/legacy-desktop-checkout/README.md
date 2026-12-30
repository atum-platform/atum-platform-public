# Retired legacy desktop checkout tests

These suites document the historical legacy desktop wallet checkout contract
(`0106_proton_wallet.sql`, `0110_proton_creation_recovery.sql`,
`0127_proton_order_payment_details.sql`): server-priced orders, one unresolved
order per owner, exactly-once PayOS creation claims, payment-details capture and
idempotent settlement into `atum_private.proton_wallets`.

The checkout was retired on 2026-10-05 by
`supabase/migrations/0191_retire_desktop_checkout.sql`; see
`docs/archive/legacy-desktop-checkout/README.md`. These files are excluded from
current `supabase/tests` runs and cannot pass against a database at or after
0191, where `legacy_desktop_checkout_retired` forbids enabling checkout and the
order functions are revoked from every API role. Applied migrations and
historical orders, ledger rows and wallet balances remain unchanged.

| Archived file | Origin |
|---|---|
| `0106_proton_wallet.test.sql` | full original `supabase/tests/0106_proton_wallet.test.sql` (its non-checkout table, privilege and default assertions stay active there) |
| `0110_proton_creation_recovery.test.sql` | the `PROTON RECOVERY FIXTURE` block of `supabase/tests/0109_proton_metered_spending.test.sql` |
| `0127_proton_order_payment_details.test.sql` | full original `supabase/tests/0127_proton_order_payment_details.test.sql` |

Current coverage: `0191_retire_desktop_checkout.test.sql` proves the switches are
off, checkout cannot be turned on, no API role can execute a legacy order or
payment function, the read-only wallet view still answers, and every Matrix
top-up function keeps its service grant. Matrix top-ups are covered by
`scripts/prove-matrix-proton-checkout.sh` and the 0164 suites.
