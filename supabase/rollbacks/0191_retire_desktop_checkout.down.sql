-- Rollback of 0191_retire_desktop_checkout.sql.  Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0191_retire_desktop_checkout.down.sql
-- It restores service_role EXECUTE on the legacy order and payment functions exactly as
-- 0106, 0110 and 0127 granted them, and drops the legacy_desktop_checkout_retired check.
--
-- It does NOT turn any switch back on. checkout_enabled, spending_enabled and
-- awards_enabled stay false; turning one on is a separate, deliberate operator step
-- (spending, then rewards, then checkout, per 0110's proton_checkout_requires_spending).
-- Re-granting is only useful together with a Shell build that still has the legacy order
-- routes and webhook fallback (atum-platform before chore/retire-desktop-checkout).
-- No data changes.
begin;
alter table atum_private.proton_commercial_settings
  drop constraint if exists legacy_desktop_checkout_retired;
grant execute on function
  atum.desktop_create_proton_order(uuid, text, uuid),
  atum.desktop_proton_order(uuid, uuid),
  atum.claim_proton_order_creation(uuid),
  atum.record_proton_creation_rejection(uuid, text),
  atum.record_proton_payment_details(uuid, bigint, bigint, text, text, text, text, text),
  atum.record_proton_payment(bigint, text, bigint, text, text),
  atum.proton_order_for_provider(bigint)
to service_role;
commit;
