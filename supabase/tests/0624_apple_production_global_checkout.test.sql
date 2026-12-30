-- 0624 REQ-ASC-2519-REJECT-01 P-3: Production Apple checkout is open with the
-- Sandbox packs, credits any well-formed App Store storefront, and keeps every
-- other purchase invariant and the service-only grants.
begin;
select plan(32);
insert into atum.principals(id,kind) values
  ('62400000-0000-4000-8000-000000000001','human'),  -- ordinary production buyer
  ('62400000-0000-4000-8000-000000000002','human'),  -- second production buyer
  ('62400000-0000-4000-8000-000000000003','human');  -- allowlisted App Review tester
select atum_private.operator_apple_sandbox_allowlist('62400000-0000-4000-8000-000000000003','native-test','app review');

-- Gate and catalogue parity.
select ok(not exists(select 1 from pg_constraint where conrelid='atum_private.apple_checkout_settings'::regclass
  and contype='c' and pg_get_expr(conbin,conrelid)='((environment = ''sandbox''::text) OR (NOT apple_checkout_enabled))'),
  'pre-launch production checkout CHECK is dropped');
select is((select count(*)::integer from atum_private.apple_checkout_settings where apple_checkout_enabled),2,
  'sandbox and production checkout are both open');
select is((atum.apple_products('production')->>'checkoutOpen')::boolean,true,'production catalogue is open');
select is(atum.apple_products('production')->'products',atum.apple_products('sandbox')->'products',
  'production sells exactly the Sandbox packs');
select is((select jsonb_agg(p->>'productId' order by p->>'productId') from jsonb_array_elements(atum.apple_products('production')->'products') p),
  '["com.atum.mobile.protons.100k","com.atum.mobile.protons.500k"]'::jsonb,'production lists 100k and 500k');
select is((select jsonb_agg(jsonb_build_array(p->'paidMicroProtons',p->'bonusMicroProtons') order by p->>'productId')
  from jsonb_array_elements(atum.apple_products('production')->'products') p),
  '[[95000000000,5000000000],[395000000000,105000000000]]'::jsonb,'production pack amounts are unchanged');
select throws_ok($q$update atum_private.apple_products set paid_micro_protons=1
  where environment='production' and product_id='com.atum.mobile.protons.100k'$q$,
  'P0001','apple_catalog_immutable','product amounts stay immutable');

-- Account-based selection: App Review tester -> Sandbox; everyone else -> Production. Both open.
select is(atum.apple_purchase_context('62400000-0000-4000-8000-000000000001','production'),
  '{"environment":"production","sandboxAllowed":false}'::jsonb,'ordinary account selects production');
select is(atum.apple_purchase_context('62400000-0000-4000-8000-000000000003','production'),
  '{"environment":"sandbox","sandboxAllowed":true}'::jsonb,'allowlisted account selects sandbox');
select ok((atum.apple_products(atum.apple_purchase_context('62400000-0000-4000-8000-000000000001','production')->>'environment')->>'checkoutOpen')::boolean
  and (atum.apple_products(atum.apple_purchase_context('62400000-0000-4000-8000-000000000003','production')->>'environment')->>'checkoutOpen')::boolean,
  'both selected catalogues are open');

-- Client-trust invariant: nothing is widened to clients; internals stay private.
select ok(not has_function_privilege('authenticated','atum.apple_products(text)','execute')
  and not has_function_privilege('anon','atum.apple_products(text)','execute')
  and not has_function_privilege('authenticated','atum.apple_account_token(uuid,text)','execute')
  and not has_function_privilege('authenticated','atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb)','execute')
  and not has_function_privilege('anon','atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb)','execute'),
  'clients cannot call Apple endpoints');
select ok(not has_function_privilege('service_role','atum_private.apple_record_transaction_d1(text,uuid,jsonb,jsonb)','execute')
  and not has_function_privilege('authenticated','atum_private.apple_record_transaction_d1(text,uuid,jsonb,jsonb)','execute')
  and not has_function_privilege('public','atum_private.apple_record_transaction_d1(text,uuid,jsonb,jsonb)','execute'),
  'replaced d1 stays private');
select ok(not has_table_privilege('authenticated','atum_private.apple_checkout_settings','update')
  and not has_table_privilege('service_role','atum_private.apple_checkout_settings','update')
  and not has_table_privilege('authenticated','atum_private.apple_products','select')
  and not has_table_privilege('service_role','atum_private.apple_products','update'),
  'checkout switch and catalogue stay private');
select ok(has_function_privilege('service_role','atum.apple_products(text)','execute')
  and has_function_privilege('service_role','atum.apple_record_transaction_v12(text,text,uuid,jsonb,jsonb)','execute'),
  'service authority unchanged');

-- Production purchase binding and credit from any App Store storefront.
create temp table p624 as select
  (atum.apple_account_token('62400000-0000-4000-8000-000000000001','production')->>'appAccountToken')::uuid t1,
  (atum.apple_account_token('62400000-0000-4000-8000-000000000002','production')->>'appAccountToken')::uuid t2;
select ok((select t1 is not null and t2 is not null and t1<>t2 from p624),'ordinary accounts get production tokens');
create function pg_temp.fact(tx text,t uuid,storefront text,product text default 'com.atum.mobile.protons.100k') returns jsonb language sql as $$
  select jsonb_build_object('transactionId',tx,'originalTransactionId',tx,'environment','Production','type','Consumable',
    'quantity',1,'appAccountToken',t,'productId',product,'purchaseDate',floor(extract(epoch from clock_timestamp())*1000),
    'storefront',storefront)
$$;
create function pg_temp.buy(caller uuid,facts jsonb) returns jsonb language sql as $$
  select atum.apple_record_transaction_v12('production','production',caller,facts)
$$;
create temp table usa as select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624001',t1,'USA')) r from p624;
select is((select r->>'state' from usa),'credited','US storefront credits on production');
select is((select r->'credited' from usa),'{"paidMicroProtons":95000000000,"bonusMicroProtons":5000000000}'::jsonb,
  'US credit uses the 100k pack amounts');
select is((select count(*)::integer from ledger.operations where reference='apple-production:624001'),2,
  'production credit keeps separate paid and bonus legs');
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624001',t1,'USA'))->>'state' from p624),
  'already_credited','replay credits nothing');
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000002',pg_temp.fact('624001',t1,'USA'))->>'state' from p624),
  'credited_to_other_account','another caller cannot claim the credit');
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000002',pg_temp.fact('624002',t2,'JPN','com.atum.mobile.protons.500k'))->'credited' from p624),
  '{"paidMicroProtons":395000000000,"bonusMicroProtons":105000000000}'::jsonb,'JPN storefront credits the 500k pack');
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624003',t1,'VNM'))->>'state' from p624),
  'credited','VNM storefront still credits');

-- Null or malformed storefront remains a durable support outcome with no credit.
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624010',t1,null))->>'state' from p624),
  'needs_support','missing storefront needs support');
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624011',t1,'usa'))->>'state' from p624),
  'needs_support','lowercase storefront needs support');
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624012',t1,'US'))->>'state' from p624),
  'needs_support','alpha-2 storefront needs support');
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624013',t1,E'USA\n'))->>'state' from p624),
  'needs_support','storefront with trailing newline needs support');
select is((select count(*)::integer from ledger.operations where reference in
  ('apple-production:624010','apple-production:624011','apple-production:624012','apple-production:624013')),0,
  'malformed storefronts move no value');

-- Other purchase invariants are unchanged.
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624020',null,'USA'))->>'state'),
  'needs_support','missing appAccountToken needs support');
select is((select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624021',t1,'USA')||'{"type":"Auto-Renewable Subscription"}')->>'state' from p624),
  'needs_support','non-consumable needs support');
select throws_ok($q$select pg_temp.buy('62400000-0000-4000-8000-000000000001',pg_temp.fact('624022',t1,'USA')||'{"environment":"Sandbox"}') from p624$q$,
  'P0001','apple_environment_mismatch','signed environment must match');

-- The App Review tester still uses the capped Sandbox path from any storefront.
create temp table s624 as select (atum.apple_account_token('62400000-0000-4000-8000-000000000003','sandbox')->>'appAccountToken')::uuid t;
select is((select atum.apple_record_transaction_v12('production','sandbox','62400000-0000-4000-8000-000000000003',
  pg_temp.fact('624030',t,'USA')||'{"environment":"Sandbox"}')->'credited' from s624),
  '{"paidMicroProtons":0,"bonusMicroProtons":100000000000}'::jsonb,'Sandbox tester credit stays promo-only');

select ok(not exists(select 1 from ledger.check_invariants() where not ok),'ledger invariants hold');
select * from finish();
rollback;
