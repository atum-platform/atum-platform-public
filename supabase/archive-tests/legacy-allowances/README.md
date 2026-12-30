# Retired free model allowance tests

These suites document the historical free-allowance issuance, adjustment and
threshold contract, retired by migration `0128_proton_managed_concurrency.sql`.
They are excluded from current `supabase test db supabase/tests` runs. Applied
migrations and historical financial records remain unchanged.

Current coverage: `0128_proton_managed_concurrency.test.sql` proves Proton-only
authority, five active provider requests, queue/idempotency/recovery and unknown
holds. `0057`, `0062`, `0066`, `0075`, `0107`, `0109`, `0114` remain active with
financial, account authorization, provider pricing, correction/refund and
revocation assertions ported to the current wallet contract. Independent
connection races run through `scripts/managed-concurrency-race.mjs`.
