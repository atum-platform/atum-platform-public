begin;
create extension if not exists pgtap with schema extensions;
select plan(9);

select has_table('atum_private', 'proton_wallets', 'wallet balances are private');
select has_table('atum_private', 'proton_orders', 'order snapshots are private');
select has_table('atum_private', 'proton_ledger', 'settlement evidence is private');
select ok(
  not has_table_privilege('service_role', 'atum_private.proton_wallets', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.proton_orders', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.proton_ledger', 'SELECT'),
  'service callers cannot read private wallet tables directly'
);
select ok(
  has_function_privilege('service_role', 'atum.desktop_proton_wallet(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_proton_wallet(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.desktop_proton_wallet(uuid)', 'EXECUTE'),
  'the legacy wallet read is service-only'
);
select is((select checkout_enabled from atum_private.proton_commercial_settings), false,
  'checkout is disabled');
select is((select terms_version from atum_private.proton_commercial_settings), null::text,
  'checkout starts without terms');
select is((select checkout_origin from atum_private.proton_commercial_settings), null::text,
  'checkout starts without an origin');
select throws_ok(
  $$update atum_private.proton_commercial_settings
      set checkout_enabled=true, spending_ready=true$$,
  '23514', NULL, 'checkout cannot be enabled without terms and an origin'
);

-- The legacy order, payment and settlement assertions moved to
-- supabase/archive-tests/legacy-desktop-checkout/0106_proton_wallet.test.sql when 0191
-- retired the legacy desktop checkout; 0191_retire_desktop_checkout.test.sql covers the
-- retirement itself.

select * from finish();
rollback;
