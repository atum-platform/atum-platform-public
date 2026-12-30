# Vendored pgledger

Upstream copies of the double-entry core used by the Proton ledger
(`spec/proton-ledger/v1`). Kept byte-for-byte so future upstream changes can be
diffed. Migration `supabase/migrations/0142_proton_ledger_core.sql` installs them
in schema `ledger` and adds only hardening (fixed `search_path`, no public execute).

| File | Upstream | Licence |
|---|---|---|
| `pgledger.sql` | github.com/pgr0ss/pgledger, `pgledger.sql` at `5e2c1fe2ee7b` (2026-09-11) | MIT (`LICENSE`) |
| `uuid-to-ulid.sql` | pgledger `vendor/scoville-pgsql-ulid/uuid-to-ulid.sql` at the same commit | BSD-3-Clause (`LICENSE.scoville-pgsql-ulid`) |
