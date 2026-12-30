begin;
create extension if not exists pgtap with schema extensions;
select plan(11);

-- The three legacy switches are off after the migration.
select is((select checkout_enabled from atum_private.proton_commercial_settings where singleton), false,
  'legacy desktop checkout is off');
select is((select spending_enabled from atum_private.proton_commercial_settings where singleton), false,
  'legacy wallet spending is off');
select is((select awards_enabled from atum_private.proton_reward_settings where singleton), false,
  'legacy wallet connection rewards are off');

-- Checkout cannot be turned back on, even with every 0106 precondition met.
select ok(exists(select 1 from pg_constraint
   where conrelid='atum_private.proton_commercial_settings'::regclass
     and conname='legacy_desktop_checkout_retired'),
  'the named retirement check exists');
select throws_ok(
  $$update atum_private.proton_commercial_settings
      set spending_enabled=true, spending_ready=true, terms_version='terms-v1',
          checkout_origin='https://checkout.atum.test', checkout_enabled=true
    where singleton$$,
  '23514', null, 'checkout cannot be turned on while the retirement check stands'
);

-- No API role can execute a legacy order or payment function.
create temporary table retired_functions(signature text) on commit drop;
insert into retired_functions values
  ('atum.desktop_create_proton_order(uuid,text,uuid)'),
  ('atum.desktop_proton_order(uuid,uuid)'),
  ('atum.claim_proton_order_creation(uuid)'),
  ('atum.record_proton_creation_rejection(uuid,text)'),
  ('atum.record_proton_payment_details(uuid,bigint,bigint,text,text,text,text,text)'),
  ('atum.record_proton_payment(bigint,text,bigint,text,text)'),
  ('atum.proton_order_for_provider(bigint)');
select is((select count(*) from retired_functions f
   where has_function_privilege('service_role', f.signature, 'EXECUTE')), 0::bigint,
  'service_role cannot execute any retired legacy checkout function');
select is((select count(*) from retired_functions f
   where has_function_privilege('authenticated', f.signature, 'EXECUTE')
      or has_function_privilege('anon', f.signature, 'EXECUTE')), 0::bigint,
  'authenticated and anon cannot execute any retired legacy checkout function');
select is((select count(*) from retired_functions f
   where to_regprocedure(f.signature) is not null), 7::bigint,
  'the retired functions are revoked, not dropped');

-- The service key really is refused at call time. pgTAP keeps its results in temporary
-- tables owned by the test session, so the role switch stays inside one DO block.
do $$
begin
  set local role service_role;
  begin perform atum.proton_order_for_provider(9000000000);
    raise exception 'service_role looked up a legacy order'; exception when insufficient_privilege then null; end;
  begin perform atum.record_proton_payment(9000000000,'payos-retired',95000,'paid','https://pay.payos.vn/web/payos-retired');
    raise exception 'service_role credited a legacy order'; exception when insufficient_privilege then null; end;
  begin perform atum.desktop_create_proton_order('10400000-0000-4000-8000-000000000001','protons-100k','10400000-0000-4000-8000-000000000190');
    raise exception 'service_role created a legacy order'; exception when insufficient_privilege then null; end;
  reset role;
end $$;
reset role;
select pass('service_role is refused at call time: legacy lookup, credit and create');

-- What stays: the read-only legacy wallet view and the whole Matrix top-up path.
select ok(has_function_privilege('service_role', 'atum.desktop_proton_wallet(uuid)', 'EXECUTE'),
  'the read-only legacy wallet view still answers the old app');
select ok(
  has_function_privilege('service_role', 'atum.matrix_proton_topup_catalog(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_proton_topup_order(uuid,uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_proton_topup_for_provider(bigint)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_proton_topup_create(uuid,text,uuid,text)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_proton_topup_claim_creation(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_proton_topup_record_creation_rejection(uuid,text)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_proton_topup_record_payment_details(uuid,bigint,bigint,text,text,text,text,text)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_proton_topup_record_payment(bigint,text,bigint,text,text)', 'EXECUTE'),
  'Matrix top-ups keep all eight service functions 0164 granted'
);

select * from finish();
rollback;
