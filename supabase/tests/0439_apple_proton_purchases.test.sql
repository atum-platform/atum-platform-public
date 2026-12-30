begin;
select plan(16);
insert into atum.principals(id,kind) values('43500000-0000-4000-8000-000000000001','human');
select ok(not has_table_privilege('authenticated','atum_private.apple_account_tokens','select'),'binding is private');
select ok(not has_function_privilege('authenticated','atum.apple_record_transaction(text,uuid,jsonb,jsonb)','execute'),'client cannot write server facts');
select ok(not has_function_privilege('service_role','ledger.topup_apple(uuid,bigint,text,text)','execute'),'Apple ledger source is internal');
select ok(has_function_privilege('service_role','atum.apple_record_transaction(text,uuid,jsonb,jsonb)','execute'),'service atomic write available');
select is((atum.apple_products('production')->>'checkoutOpen')::boolean,true,'production open (0624)');
select is(jsonb_array_length(atum.apple_products('production')->'products'),2,'two production products (0624)');
select is(jsonb_array_length(atum.apple_products('sandbox')->'products'),2,'two sandbox products');
select atum_private.operator_apple_sandbox_allowlist('43500000-0000-4000-8000-000000000001','native-test','synthetic');
create temp table apple_test as select (atum.apple_account_token('43500000-0000-4000-8000-000000000001','sandbox')->>'appAccountToken')::uuid token;
select is(atum.apple_account_token('43500000-0000-4000-8000-000000000001','sandbox')->>'appAccountToken',(select token::text from apple_test),'token is stable');
create temp table apple_facts as select jsonb_build_object('transactionId','43500001','originalTransactionId','43500001',
'environment','Sandbox','type','Consumable','quantity',1,'productId','com.atum.mobile.protons.100k','appAccountToken',token,
'purchaseDate',floor(extract(epoch from clock_timestamp())*1000),'storefront','VNM') facts from apple_test;
create temp table apple_credit as select atum.apple_record_transaction('sandbox','43500000-0000-4000-8000-000000000001',facts) result from apple_facts;
select is((select result->>'state' from apple_credit),'credited','first delivery credits');
select is((select result->'credited'->>'paidMicroProtons' from apple_credit),'0','Sandbox paid is zero');
select is((select result->'credited'->>'bonusMicroProtons' from apple_credit),'100000000000','100k Sandbox promo');
select is((select atum.apple_record_transaction('sandbox','43500000-0000-4000-8000-000000000001',facts)->>'state' from apple_facts),'already_credited','app replay moves nothing');
select is((select count(*) from ledger.operations where reference='apple-sandbox:43500001'),1::bigint,'one tagged Sandbox promo operation');
select ok(not exists(select 1 from ledger.check_invariants() where not ok),'ledger invariants hold');
select ok(exists(select 1 from ledger.pgledger_transfers where from_account_id=ledger._system('topup_apple_sandbox') and amount=100000000000),'Sandbox credits use Sandbox source');
select throws_ok($q$select atum.apple_record_transaction('sandbox','43500000-0000-4000-8000-000000000001',facts||'{"transactionId":"43500002","appAccountToken":null}') from apple_facts$q$,
 'P0001','apple_environment_mismatch','missing Sandbox token owner is denied');
select * from finish();
rollback;
