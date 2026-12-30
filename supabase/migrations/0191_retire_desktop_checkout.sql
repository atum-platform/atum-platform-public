-- 0191: retire the legacy desktop wallet checkout (0106/0110/0127).
--
-- The pre-Matrix desktop app sold Protons through POST /api/desktop/v1/protons/orders
-- into atum_private.proton_wallets, a wallet the shipped Matrix app never reads. Nobody
-- has signed in to that app since 2026-09-15 and the shipped app cannot reach it, but the
-- checkout still accepted PayOS money. The owner retired it on 2026-10-05; see
-- docs/archive/legacy-desktop-checkout/README.md.
--
-- This migration:
--   1. turns the three legacy switches off (idempotent; the operator already did so in
--      production by hand, P1 of the paid-catalog launch plan);
--   2. adds the named check legacy_desktop_checkout_retired, so checkout cannot be turned
--      back on without the rollback file;
--   3. revokes EXECUTE on the legacy order and payment functions from every API role, so
--      no Shell route or service key can create, read, claim, or credit a legacy order.
--
-- It drops no table, row, function or sequence. Historical orders, ledger rows and wallet
-- balances stay where they are. Matrix top-ups keep using atum_private.proton_order_codes
-- through their own atum.matrix_proton_topup_* functions (0164), which this does not touch.
-- atum.desktop_proton_wallet stays callable so the old app's read-only wallet view still
-- answers until the old app is retired.
--
-- Production order: deploy the Shell without the legacy webhook fallback FIRST, then apply
-- this migration, so a PayOS webhook never reaches a revoked function.
begin;

update atum_private.proton_commercial_settings
   set checkout_enabled = false
 where singleton and checkout_enabled;

update atum_private.proton_reward_settings
   set awards_enabled = false
 where singleton and awards_enabled;

-- 0110's proton_checkout_requires_spending needs checkout off before spending goes off.
update atum_private.proton_commercial_settings
   set spending_enabled = false
 where singleton and spending_enabled and not checkout_enabled;

do $$
begin
  if not exists (
    select 1 from pg_constraint
     where conrelid = 'atum_private.proton_commercial_settings'::regclass
       and conname = 'legacy_desktop_checkout_retired'
  ) then
    alter table atum_private.proton_commercial_settings
      add constraint legacy_desktop_checkout_retired check (not checkout_enabled);
  end if;
end $$;

revoke execute on function
  atum.desktop_create_proton_order(uuid, text, uuid),
  atum.desktop_proton_order(uuid, uuid),
  atum.claim_proton_order_creation(uuid),
  atum.record_proton_creation_rejection(uuid, text),
  atum.record_proton_payment_details(uuid, bigint, bigint, text, text, text, text, text),
  atum.record_proton_payment(bigint, text, bigint, text, text),
  atum.proton_order_for_provider(bigint)
from public, anon, authenticated, service_role;

comment on constraint legacy_desktop_checkout_retired on atum_private.proton_commercial_settings is
  'Legacy desktop wallet checkout retired 2026-10-05 (0191). Re-enabling needs supabase/rollbacks/0191_retire_desktop_checkout.down.sql.';

commit;
