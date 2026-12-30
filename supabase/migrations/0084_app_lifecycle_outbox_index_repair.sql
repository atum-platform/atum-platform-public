-- Repair two unique indexes that migration 0058 creates on
-- atum.app_claim_lifecycle_outbox but that the nonproduction project
-- (atum-dev-isolated) was found to lack on 2026-09-05, after its migration
-- ledger was reconciled with the repository. 0058's first statement had
-- already taken effect there (the column it adds existed), so the migration
-- could not be re-run; the ledger was marked applied and this forward delta
-- closes the gap. Production applied 0058 in full, so both statements are
-- no-ops there: `if not exists` makes this migration idempotent on every
-- environment. Definitions are verbatim from 0058.
create unique index if not exists app_lifecycle_outbox_identity_event_key
  on atum.app_claim_lifecycle_outbox (identity_event_id);
create unique index if not exists app_lifecycle_outbox_installation_epoch_key
  on atum.app_claim_lifecycle_outbox (installation_id, link_epoch);
