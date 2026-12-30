begin;
select plan(58);
insert into atum.principals(id,kind) values('43600000-0000-4000-8000-000000000001','human'),
 ('43600000-0000-4000-8000-000000000002','human'),('43600000-0000-4000-8000-000000000003','human');
select is((select count(*) from atum_private.apple_sandbox_allowlist),0::bigint,'allowlist empty by default');
select ok(not has_table_privilege('authenticated','atum_private.apple_sandbox_allowlist','insert'),'client cannot add allowlist entries');
select ok(not has_function_privilege('service_role','atum_private.operator_apple_sandbox_allowlist(uuid,text,text,boolean,bigint)','execute'),'service API cannot manage allowlist/cap');
select is(atum.apple_purchase_context('43600000-0000-4000-8000-000000000002','production')->>'environment','production','non-allowlisted production context unchanged');
select throws_ok($q$select atum.apple_account_token('43600000-0000-4000-8000-000000000002','sandbox')$q$,'P0001','apple_environment_mismatch','non-allowlisted token issuance refused');
select atum_private.operator_apple_sandbox_allowlist('43600000-0000-4000-8000-000000000001','operator-test','synthetic');
select is(atum.apple_purchase_context('43600000-0000-4000-8000-000000000001','production')->>'environment','sandbox','allowlisted production context selects sandbox');
select is((atum.apple_products(atum.apple_purchase_context('43600000-0000-4000-8000-000000000001','production')->>'environment')->>'checkoutOpen')::boolean,true,'checkout follows sandbox switch');
create temp table sandbox_token as select (atum.apple_account_token('43600000-0000-4000-8000-000000000001','sandbox')->>'appAccountToken')::uuid token;
select is((atum.apple_account_token('43600000-0000-4000-8000-000000000001','sandbox')->>'appAccountToken')::uuid,(select token from sandbox_token),'token stable');
create function pg_temp.apple_fact(tx text,t uuid,product text default 'com.atum.mobile.protons.100k') returns jsonb language sql as $$
select jsonb_build_object('transactionId',tx,'originalTransactionId',tx,'environment','Sandbox','type','Consumable','quantity',1,
 'appAccountToken',t,'productId',product,'purchaseDate',floor(extract(epoch from clock_timestamp())*1000),'storefront','VNM')
$$;
select ledger.topup('43600000-0000-4000-8000-000000000001',10,'v11-existing-paid','v11-existing-paid');
create temp table sandbox_credit as select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000001',pg_temp.apple_fact('436001',token)||'{"storefront":"USA"}') result from sandbox_token;
select is((select result->>'state' from sandbox_credit),'credited','production accepts allowlisted US Sandbox account');
select is(ledger.balances('43600000-0000-4000-8000-000000000001')->>'paid','10','sandbox does not change existing paid');
select is(ledger.balances('43600000-0000-4000-8000-000000000001')->>'promo','100000000000','full headline enters promo');
select ok((select environment='sandbox' and paid_operation is null and bonus_operation is null and sandbox_operation is not null
 from atum_private.apple_transactions where transaction_id='436001'),'environment and dedicated operation recorded');
select ok(exists(select 1 from ledger.operations where idempotency_key='apple:sandbox:436001:promo' and kind='grant_promo'
 and result->>'source'='topup_apple_sandbox' and result->>'environment'='sandbox'),'operation source/environment tagged');
select is((select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000001',pg_temp.apple_fact('436001',token))->>'state' from sandbox_token),'already_credited','replay does not credit');
select is((select credited_micro_protons from atum_private.apple_sandbox_usage where principal='43600000-0000-4000-8000-000000000001'),100000000000::bigint,'lifetime quota counts once');
select is((select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000002',(pg_temp.apple_fact('436002',token)-'storefront'))->>'state' from sandbox_token),'credited_to_other_account','allowlist follows token owner, not caller');
insert into atum_private.apple_account_tokens(environment,owner,app_account_token) values('sandbox','43600000-0000-4000-8000-000000000002','43600000-0000-4000-8000-000000000002');
select throws_ok($q$select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000001',pg_temp.apple_fact('436003','43600000-0000-4000-8000-000000000002'))$q$,'P0001','apple_environment_mismatch','allowlisted caller cannot authorize another owner');
select is((select credited_micro_protons from atum_private.apple_sandbox_usage where principal='43600000-0000-4000-8000-000000000001'),200000000000::bigint,'refusal moves no quota');
select atum_private.operator_apple_sandbox_allowlist('43600000-0000-4000-8000-000000000001','operator-test','cap test',true,200000000000);
select throws_ok($q$select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000001',pg_temp.apple_fact('436004',token)) from sandbox_token$q$,'P0001','apple_sandbox_cap_exceeded','hard cap refuses above lifetime limit');
select ok(not exists(select 1 from atum_private.apple_transactions where transaction_id='436004'),'cap refusal leaves no transaction');
select throws_ok($q$select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.apple_fact('436004',token),
 '{"notificationUUID":"43600000-0000-4000-8000-000000000077","notificationType":"ONE_TIME_CHARGE","signedDate":1791200000000}') from sandbox_token$q$,
 'P0001','apple_sandbox_cap_exceeded','V2 above cap is also refused');
select ok(not exists(select 1 from atum_private.apple_notifications where notification_uuid='43600000-0000-4000-8000-000000000077'),'cap failure rolls notification back for retry');
select is((select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000001',pg_temp.apple_fact('436001',token))->>'state' from sandbox_token),'already_credited','replay at cap still finishes');
select atum_private.operator_apple_sandbox_allowlist('43600000-0000-4000-8000-000000000001','operator-test','disable',false,200000000000);
select is((select credited_micro_protons from atum_private.apple_sandbox_usage where principal='43600000-0000-4000-8000-000000000001'),200000000000::bigint,'disable keeps lifetime count');
select throws_ok($q$select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000001',pg_temp.apple_fact('436001',token)) from sandbox_token$q$,'P0001','apple_environment_mismatch','disabled owner refused');
select atum_private.operator_apple_sandbox_allowlist('43600000-0000-4000-8000-000000000001','operator-test','re-enable',true,200000000000);
select is((select credited_micro_protons from atum_private.apple_sandbox_usage where principal='43600000-0000-4000-8000-000000000001'),200000000000::bigint,'re-enable cannot reset lifetime');
select atum_private.operator_apple_sandbox_allowlist('43600000-0000-4000-8000-000000000003','operator-test','default cap');
select is((select lifetime_cap_micro_protons from atum_private.apple_sandbox_allowlist where principal='43600000-0000-4000-8000-000000000003'),1000000000000::bigint,'default cap is one million Protons');
create temp table cap_token as select (atum.apple_account_token('43600000-0000-4000-8000-000000000003','sandbox')->>'appAccountToken')::uuid token;
select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000003',pg_temp.apple_fact('436005',token,'com.atum.mobile.protons.500k')) from cap_token;
select is((select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000003',pg_temp.apple_fact('436006',token,'com.atum.mobile.protons.500k'))->>'state' from cap_token),'credited','exact cap equality allowed');
select throws_ok($q$select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000003',pg_temp.apple_fact('436007',token)) from cap_token$q$,'P0001','apple_sandbox_cap_exceeded','default cap enforced');
-- Production remains the original paid path; 0624 opened its checkout and packs.
update atum_private.apple_products set enabled=true where environment='production' and product_id='com.atum.mobile.protons.100k';
insert into atum_private.apple_account_tokens(environment,owner,app_account_token) values('production','43600000-0000-4000-8000-000000000002','43600000-0000-4000-8000-000000000022');
select atum.apple_record_transaction_v12('production','production','43600000-0000-4000-8000-000000000002',pg_temp.apple_fact('436008','43600000-0000-4000-8000-000000000022')||'{"environment":"Production"}');
select ok((ledger.balances('43600000-0000-4000-8000-000000000002')->>'paid')::bigint=95000000000
 and (ledger.balances('43600000-0000-4000-8000-000000000002')->>'promo')::bigint=5000000000
 and (atum.apple_products('production')->>'checkoutOpen')::boolean=true,'Production paid path unchanged, checkout open (0624)');
select is((select balance::bigint from ledger.pgledger_accounts where id=ledger._system('topup')),(-10)::bigint,'sandbox never draws PayOS source');
select ok(not exists(select 1 from ledger.check_invariants() where not ok),'ledger invariants after both environments');
select atum_private.operator_apple_sandbox_allowlist('43600000-0000-4000-8000-000000000001','operator-test','raise cap',true,300000000000);
create temp table sandbox_note as select jsonb_build_object('notificationUUID','43600000-0000-4000-8000-000000000088','notificationType','ONE_TIME_CHARGE','signedDate',1791200000000) note;
select is((select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.apple_fact('436004',token),note)->>'state' from sandbox_token cross join sandbox_note),'credited_to_other_account','V2 retries credit after cap raised');
select is((select atum.apple_record_transaction_v12('production','sandbox',null,pg_temp.apple_fact('436004',token),note)->>'recorded' from sandbox_token cross join sandbox_note),'true','V2 duplicate durable once');
select is((select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000001',pg_temp.apple_fact('436004',token))->>'state' from sandbox_token),'already_credited','app replays V2 credit');
select is((select credited_micro_protons from atum_private.apple_sandbox_usage where principal='43600000-0000-4000-8000-000000000001'),300000000000::bigint,'notification/app count quota once');
select is((select balance::bigint from ledger.pgledger_accounts where id=ledger._system('topup_apple_sandbox')),(-1300000000000)::bigint,'sandbox source equals all sandbox credits');
select ledger.settle_usage((ledger.hold('43600000-0000-4000-8000-000000000001',100000000000,'usage','v11-spend')->>'hold')::uuid,100000000000,'v11-settle');
select is((select credited_micro_protons from atum_private.apple_sandbox_usage where principal='43600000-0000-4000-8000-000000000001'),300000000000::bigint,'spending cannot reset quota');
select ok((select atum.apple_sandbox_eligible(null,token) from sandbox_token) and not atum.apple_sandbox_eligible('43600000-0000-4000-8000-000000000002',null),'verifier admission follows token owner');
select ok(not has_function_privilege('service_role','atum_private.apple_record_transaction_d1(text,uuid,jsonb,jsonb)','execute')
 and not has_function_privilege('service_role','ledger.grant_apple_sandbox(uuid,bigint,text,text)','execute'),'legacy/internal primitives cannot bypass service authority');
select is(atum.apple_record_transaction_v12('production','sandbox',null,null,
 '{"notificationUUID":"43600000-0000-4000-8000-000000000099","notificationType":"TEST","signedDate":1791200000000}')->>'recorded','true','Sandbox TEST metadata retained on production');
select is((select count(*) from atum_private.apple_transactions where transaction_id='436099'),0::bigint,'TEST never creates a purchase');
-- Storefront is irrelevant only on the allowlisted Sandbox path.
select is((select result->>'finish' from sandbox_credit),'true','US Sandbox credit is finishable');
select is((select state from atum_private.apple_transactions where transaction_id='436002'),'credited','Sandbox without storefront credits');
select is((select atum.apple_record_transaction_v12('production','sandbox','43600000-0000-4000-8000-000000000001',
  pg_temp.apple_fact('436001',token)||'{"storefront":"USA"}')->>'state' from sandbox_token),'already_credited','US Sandbox replay is idempotent');
select is(atum.apple_record_transaction_v12('production','production','43600000-0000-4000-8000-000000000002',
  pg_temp.apple_fact('436009','43600000-0000-4000-8000-000000000022')||'{"environment":"Production","storefront":"usa"}')->>'state',
  'needs_support','Production still refuses a malformed storefront (0624 accepts any ISO alpha-3)');
select lives_ok($q$update atum_private.apple_checkout_settings set apple_checkout_enabled=true where environment='production'$q$,
  'Production checkout pre-launch constraint lifted (0624)');
-- Two Production purchases keep four ledger operations but expose two full totals.
update atum_private.apple_products set enabled=true where environment='production' and product_id='com.atum.mobile.protons.500k';
select atum.apple_record_transaction_v12('production','production','43600000-0000-4000-8000-000000000002',
  pg_temp.apple_fact('436010','43600000-0000-4000-8000-000000000022','com.atum.mobile.protons.500k')||'{"environment":"Production"}');
create temp table production_history as select atum.matrix_wallet_history('43600000-0000-4000-8000-000000000002',101,null,null) rows;
select is((select count(*) from ledger.operations where reference in ('apple-production:436008','apple-production:436010')),4::bigint,'ledger paid/bonus operations stay separate');
select is((select jsonb_array_length(rows) from production_history),2,'history aggregates by Apple reference');
select ok((select bool_and(e->>'kind'='topup' and e->>'status'='completed' and e->'reference'='null'::jsonb)
  from production_history,jsonb_array_elements(rows) e),'Apple history has one topup per purchase without internal references');
select is((select sum((e->>'amount')::bigint)::bigint from production_history,jsonb_array_elements(rows) e),600000000000::bigint,'history retains full 100k+500k totals');
select ok((select bool_and((e->>'amount')::bigint in (100000000000,500000000000))
  from production_history,jsonb_array_elements(rows) e),'history never exposes paid/bonus legs');
create temp table history_page as select atum.matrix_wallet_history('43600000-0000-4000-8000-000000000002',1,null,null)->0 entry;
create temp table history_next as select atum.matrix_wallet_history('43600000-0000-4000-8000-000000000002',1,
  (entry->>'at')::timestamptz,(entry->>'id')::uuid)->0 entry from history_page;
select ok((select entry is not null from history_next),'pagination finds the other aggregated purchase');
select isnt((select entry->>'id' from history_page),(select entry->>'id' from history_next),'cursor never repeats a paid/bonus leg');
select is((select (a.entry->>'amount')::bigint+(b.entry->>'amount')::bigint from history_page a,history_next b),600000000000::bigint,'page boundary preserves full amounts');
select ok(not exists(select 1 from jsonb_array_elements(atum.matrix_wallet_history('43600000-0000-4000-8000-000000000001',101,null,null)) e
  where e->>'reference' like 'apple-%' or e->>'kind'='grant'),'Sandbox history strips its marker and uses topup');
select ok(not has_function_privilege('authenticated','atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)','execute')
  and has_function_privilege('service_role','atum.matrix_wallet_history(uuid,integer,timestamptz,uuid)','execute'),'history remains service-only');
select ok(exists(select 1 from jsonb_array_elements(atum.matrix_wallet_history('43600000-0000-4000-8000-000000000001',101,null,null)) e
  where e->>'reference'='v11-existing-paid' and e->>'kind'='topup' and e->>'amount'='10'),'non-Apple history retains its reference and amount');
select * from finish();
rollback;
