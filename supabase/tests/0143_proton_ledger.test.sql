begin;

create extension if not exists pgtap with schema extensions;
select plan(20);

insert into atum.principals (id, kind, state) values
  ('30000000-0000-4000-8000-000000000001', 'human', 'active'),
  ('30000000-0000-4000-8000-000000000002', 'human', 'active'),
  ('30000000-0000-4000-8000-000000000003', 'agent', 'active');

select is(
  (ledger.topup('30000000-0000-4000-8000-000000000001', 100000000, 'payos-t1', 'topup:t1') -> 'balances' ->> 'paid')::bigint,
  100000000::bigint, 'a top-up credits the paid bucket in micro-Protons');
select is(
  (ledger.topup('30000000-0000-4000-8000-000000000001', 100000000, 'payos-t1', 'topup:t1') -> 'balances' ->> 'paid')::bigint,
  100000000::bigint, 'a replay returns the original result and moves nothing');
select throws_ok(
  $$select ledger.topup('30000000-0000-4000-8000-000000000001', 1, 'payos-t1', 'another-key')$$,
  'P0001', 'ledger_duplicate_reference', 'one credit per payment reference');
select throws_ok(
  $$select ledger.topup('30000000-0000-4000-8000-000000000003', 1, 'payos-t2', 'topup:t2')$$,
  'P0001', 'ledger_unknown_principal', 'agents have no Proton accounts');

select set_config('test.purchase_hold',
  ledger.hold('30000000-0000-4000-8000-000000000001', 50000000, 'purchase', 'cart-t1') ->> 'hold', true);
select is(
  (ledger.settle_purchase(current_setting('test.purchase_hold')::uuid,
    '30000000-0000-4000-8000-000000000002', 'order-t1', 'capture:order-t1') ->> 'seller_share')::bigint,
  35000000::bigint, 'the creator receives 70 percent');
select is(
  (ledger.balances('30000000-0000-4000-8000-000000000002') ->> 'earned')::bigint,
  35000000::bigint, 'paid Protons reach the creator as earned Protons');
select throws_ok(
  $$select ledger.hold('30000000-0000-4000-8000-000000000001', 1000000000, 'usage', 'too-much')$$,
  'P0001', 'ledger_insufficient_protons', 'a hold never overspends');

select set_config('test.usage_hold',
  ledger.hold('30000000-0000-4000-8000-000000000001', 10000000, 'usage', 'call-t1') ->> 'hold', true);
select is(
  (ledger.settle_usage(current_setting('test.usage_hold')::uuid, 2500000, 'call-t1:settle') ->> 'released')::bigint,
  7500000::bigint, 'unused reserved Protons return');

select ok((select bool_and(ok) from ledger.check_invariants()), 'all ledger invariants hold');

select ok(not has_schema_privilege('anon', 'ledger', 'usage'), 'anon cannot reach the ledger');
select ok(not has_schema_privilege('authenticated', 'ledger', 'usage'), 'signed-in users cannot reach the ledger');
select ok(has_function_privilege('ledger_service', 'ledger.hold(uuid,bigint,text,text)', 'execute'),
  'services may hold Protons');
select ok(not has_function_privilege('ledger_service', 'ledger.reverse(uuid,text,text,text)', 'execute'),
  'only the platform may reverse');
select ok(not has_function_privilege('ledger_service', 'ledger.topup(uuid,bigint,text,text)', 'execute'),
  'services cannot mint Protons');
select ok(not has_table_privilege('service_role', 'ledger.holds', 'select'), 'ledger tables are not read directly');
select ok(not has_function_privilege('ledger_service', 'ledger.release_stale_holds(interval,integer)', 'execute'),
  'services cannot release stale holds, which could refund a standing order');
select ok(has_function_privilege('ledger_service', 'ledger.settle_stale_usage_hold(interval)', 'execute'),
  'the gateway may charge abandoned usage');
select ok(has_function_privilege('ledger_monitor', 'ledger.check_invariants()', 'execute')
  and not has_function_privilege('ledger_monitor', 'ledger.hold(uuid,bigint,text,text)', 'execute')
  and not has_function_privilege('ledger_monitor', 'ledger.balances(uuid)', 'execute'),
  'the monitor role can only check invariants');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'ledger' and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c
    where c like 'search_path=%pg_temp')), 0::bigint,
  'every ledger function searches pg_temp last (never first, which an empty path does)');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'ledger' and has_function_privilege('public', p.oid, 'execute')), 0::bigint,
  'no ledger function is executable by PUBLIC');

select * from finish();
rollback;
