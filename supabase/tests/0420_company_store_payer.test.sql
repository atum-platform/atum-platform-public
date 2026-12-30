begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(70);
select set_config('g392.iss','https://member-fund.test/'||gen_random_uuid(),true);
create temp table g392_people(name text primary key, id uuid) on commit drop;
insert into g392_people select n,(atum.matrix_resolve_principal(current_setting('g392.iss'),'g392-'||n)->>'principal')::uuid
  from unnest(array['owner','admin','member','outsider','solo','retiree','poor']) n;
create function pg_temp.p(text) returns uuid language sql as $$ select id from g392_people where name=$1 $$;
create function pg_temp.mp(bigint) returns bigint language sql as $$ select $1*1000000 $$;
create function pg_temp.fund(text,uuid,uuid,bigint) returns jsonb language sql as $$
  select atum.company_wallet_fund_from_member(pg_temp.p($1),$2,
    jsonb_build_object('schemaVersion',2,'requestId',$3,'protons',$4)) $$;
create function pg_temp.bal(uuid) returns jsonb language sql as $$ select ledger._balances($1) $$;
create function pg_temp.co(uuid) returns jsonb language sql as $$ select atum_private.company_wallet_balances_v2($1) $$;

select set_config('g392.co',atum.company_workspace_command_v11(pg_temp.p('owner'),'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Member Fund Co'))#>>'{company,id}',
  true);
insert into atum_private.company_memberships(company,member,role,state,invited_by) values
  (current_setting('g392.co')::uuid,pg_temp.p('admin'),'admin','active',pg_temp.p('owner')),
  (current_setting('g392.co')::uuid,pg_temp.p('member'),'member','active',pg_temp.p('owner'));

create function pg_temp.co() returns uuid language sql as $$ select current_setting('g392.co')::uuid $$;
select is(atum.company_store_authorize(pg_temp.p('owner'),pg_temp.co(),true)->>'canAct','true','owner allowed');
select is(atum.company_store_authorize(pg_temp.p('admin'),pg_temp.co(),true)->>'canAct','true','admin allowed');
select is(atum.company_store_authorize(pg_temp.p('member'),pg_temp.co(),false)->>'canAct','false',
  'member browse only');
select throws_ok($$select atum.company_store_authorize(pg_temp.p('member'),pg_temp.co(),true)$$,
  'P0001','matrix_denied','member cannot purchase');
select throws_ok($$select atum.company_store_authorize(pg_temp.p('outsider'),pg_temp.co(),false)$$,
  'P0001','matrix_denied','outsider cannot browse');
select throws_ok($$select atum.company_store_authorize(pg_temp.p('owner'),gen_random_uuid(),true)$$,
  'P0001','matrix_denied','other company denied');
select ok(not has_function_privilege('authenticated','atum.company_store_begin(uuid,uuid,uuid,jsonb)',
  'execute'),'client cannot call begin');
select ok(not has_function_privilege('ledger_service','atum.company_store_begin(uuid,uuid,uuid,jsonb)',
  'execute'),'ledger cannot impersonate actor');
select ok(not has_table_privilege('service_role','atum_private.company_store_actions','select,insert,update,delete'),
  'private receipts');
select is(atum.company_store_runtime(pg_temp.p('owner'),pg_temp.co())->'kinds','[]'::jsonb,'delivery stays dark');
select is(atum.company_store_begin(pg_temp.p('owner'),pg_temp.co(),gen_random_uuid(),
 '{"offerId":"00000000-0000-4000-8000-000000000001","offerVersion":1,"target":{"hire":{}},"consentRenewal":true}')->>'code',
  'offer_unavailable','undeliverable refused before hold');
select throws_ok($$select ledger.hold(pg_temp.co(),1,'purchase','g420-poor')$$,'P0001','ledger_insufficient_protons',
  'insufficient balance');
select atum_private.company_funding_grant_promo(pg_temp.co(),100,'test','g420-promo');
-- Promo + paid split, actual pgledger hold and seller settlement (no mocks).
select ledger._topup(pg_temp.co(),100,'g420-paid','g420-paid',atum_private.company_ledger_accounts(pg_temp.co()));
create temp table commission_before as select balance from ledger.pgledger_accounts where id=ledger._system('commission');
create temp table held as select ledger.hold(pg_temp.co(),150,'purchase','g420-hold') r;
select is((select r#>>'{breakdown,promo}' from held),'100','promo first');
select is((select r#>>'{breakdown,paid}' from held),'50','remaining amount holds company paid');
select is(ledger.hold(pg_temp.co(),150,'purchase','g420-hold'),(select r from held),'hold replay is exact');
select lives_ok($$select ledger.settle_purchase((select (r->>'hold')::uuid from held),pg_temp.p('outsider'),
  'g420-order','g420-settle')$$,'real organization settlement');
select lives_ok($$select ledger.settle_purchase((select (r->>'hold')::uuid from held),pg_temp.p('outsider'),
  'g420-order','g420-settle')$$,'settlement replay no double charge');
select is((pg_temp.co(pg_temp.co())->>'available')::bigint,50::bigint,'settlement and replay debit exactly once');
select is((pg_temp.co(pg_temp.co())->>'held')::bigint,0::bigint,'settlement and replay release all holds');
select is((ledger._balances(pg_temp.p('outsider'))->>'available')::bigint,105::bigint,'seller gets 70 percent once');
select is((ledger._balances(pg_temp.p('outsider'))->>'promo')::bigint,70::bigint,'promo-funded seller share stays promo');
select is(((select balance from ledger.pgledger_accounts where id=ledger._system('commission'))-(select balance from commission_before))::bigint,
  45::bigint,'commission gets 30 percent once');
select lives_ok($$select ledger.hold(pg_temp.co(),10,'purchase','g420-renewal')$$,'renewal fresh key same payer');
select throws_ok($$select ledger.hold(pg_temp.co(),1,'usage','g420-usage')$$,'P0001','ledger_unknown_principal',
  'usage wrapper unchanged');
update atum.principals set state='suspended' where id=pg_temp.co();
select throws_ok($$select ledger.hold(pg_temp.co(),1,'purchase','g420-suspended')$$,'P0001','ledger_insufficient_protons',
  'suspended company refused');
select throws_ok($$select atum.company_store_authorize(pg_temp.p('owner'),pg_temp.co(),true)$$,'P0001',
  'matrix_denied','suspended authority refused');
select lives_ok($$select ledger.hold(pg_temp.co(),150,'purchase','g420-hold')$$,'F4 replay after suspension');
update atum.principals set state='active' where id=pg_temp.co();
update atum_private.company_workspaces set retired_at=clock_timestamp() where principal=pg_temp.co();
select throws_ok($$select ledger.hold(pg_temp.co(),1,'purchase','g420-retired')$$,'P0001','ledger_insufficient_protons',
  'retired company refused');
-- S3 delivery fixture is transaction-local: tests real begin/finish/receipt SQL without
-- activating the dark runtime or installing a second provisioning implementation.
update atum_private.company_workspaces set retired_at=null where principal=pg_temp.co();
insert into atum.principals(id,kind) values('42000000-0000-4000-8000-000000000004','agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
 values(pg_temp.co(),'42000000-0000-4000-8000-000000000004','https://company-store.test','hire',
  '@hire:company-store.test');
create or replace function atum_private.company_store_target(p_company uuid,p_intent jsonb) returns uuid
language sql set search_path=pg_catalog,pg_temp as $$
 select principal from atum.matrix_agents where owner=p_company and principal='42000000-0000-4000-8000-000000000004'
$$;
create function pg_temp.intent() returns jsonb language sql as $$ select
 '{"offerId":"42000000-0000-4000-8000-000000000002","offerVersion":1,"target":{"hire":{}},"consentRenewal":true}'::jsonb $$;
create function pg_temp.begin_store(text,uuid) returns jsonb language sql as $$
 select atum.company_store_begin(pg_temp.p($1),pg_temp.co(),$2,pg_temp.intent()) $$;
select is(pg_temp.begin_store('owner','42000000-0000-4000-8000-000000000001')->>'agentId','42000000-0000-4000-8000-000000000004',
  'owner begins hire');
select is(pg_temp.begin_store('admin','42000000-0000-4000-8000-000000000006')->>'agentId','42000000-0000-4000-8000-000000000004',
  'admin begins hire');
select is(pg_temp.begin_store('owner','42000000-0000-4000-8000-000000000001'),pg_temp.begin_store('owner',
  '42000000-0000-4000-8000-000000000001'),'request replay same agent');
select throws_ok($$select atum.company_store_begin(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  pg_temp.intent()||'{"offerVersion":2}')$$,'PT409','matrix_request_conflict','changed replay rejected');
select throws_ok($$select pg_temp.begin_store('member',gen_random_uuid())$$,'P0001','matrix_denied',
  'member cannot begin');
create temp table receipt as select jsonb_build_object('outcome','purchased','purchase',jsonb_build_object(
 'id','42000000-0000-4000-8000-000000000003','idempotencyKey','42000000-0000-4000-8000-000000000001',
 'offerId','42000000-0000-4000-8000-000000000002','offerVersion',1,'assistantId','42000000-0000-4000-8000-000000000004',
 'itemId','researcher','amountMicroProtons',150,'state','completed'),'entitlement',jsonb_build_object('id',
  '42000000-0000-4000-8000-000000000005','assistantId','42000000-0000-4000-8000-000000000004')) r;
select lives_ok($$select atum.company_store_finish(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  (select r from receipt))$$,'finish persists receipt');
select lives_ok($$select atum.company_store_finish(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  (select r from receipt))$$,'finish replay');
select is(jsonb_array_length(atum.company_store_receipts(pg_temp.p('admin'),pg_temp.co())->'receipts'),
  1,'one receipt after finish replay');
select throws_ok($$select atum.company_store_receipts(pg_temp.p('member'),pg_temp.co())$$,'P0001',
  'matrix_denied','member cannot read money receipts');
select is(atum.company_store_recover(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000003')->>'agentId',
  '42000000-0000-4000-8000-000000000004','purchase recovery bound to company');
select lives_ok($$select atum.company_store_cancel_record(pg_temp.p('admin'),pg_temp.co(),'42000000-0000-4000-8000-000000000005',
  '42000000-0000-4000-8000-000000000004','admin')$$,'admin cancellation audit');
select lives_ok($$select atum.company_store_cancel_record(pg_temp.p('admin'),pg_temp.co(),'42000000-0000-4000-8000-000000000005',
  '42000000-0000-4000-8000-000000000004','admin')$$,'cancel replay safe');
select is(atum.company_store_begin(pg_temp.p('admin'),pg_temp.co(),'42000000-0000-4000-8000-000000000007',
 pg_temp.intent()||'{"target":{"agentId":"42000000-0000-4000-8000-000000000004"}}')->>'agentId',
 '42000000-0000-4000-8000-000000000004','renew targets retained agent');
select is((select action from atum_private.company_store_actions where company=pg_temp.co() and request='42000000-0000-4000-8000-000000000007'),
  'renew','renewal attribution');
select is((select count(*)::integer from atum_private.company_store_actions where company=pg_temp.co() and action='cancel'),
  1,'cancel replay records once');
update atum_private.company_memberships set role='member' where company=pg_temp.co() and member=pg_temp.p('admin');
select lives_ok($$select atum.company_store_finish(pg_temp.p('admin'),pg_temp.co(),'42000000-0000-4000-8000-000000000006',
  (select jsonb_set(jsonb_set(r,'{purchase,idempotencyKey}','"42000000-0000-4000-8000-000000000006"'),
  '{purchase,id}','"42000000-0000-4000-8000-000000000008"') from receipt))$$,'F1 demoted actor records charge');
-- Inspect F1 before the recovery actor can repair or overwrite anything.
select is((select purchase::text from atum_private.company_store_actions where request='42000000-0000-4000-8000-000000000006'),
  '42000000-0000-4000-8000-000000000008','F1 stored purchase');
select is((select actor from atum_private.company_store_actions where request='42000000-0000-4000-8000-000000000006'),
  pg_temp.p('admin'),'F1/F2 original actor retained');
select is((select role from atum_private.company_store_actions where request='42000000-0000-4000-8000-000000000006'),
  'admin','F1 original role retained');
select is((select amount from atum_private.company_store_actions where request='42000000-0000-4000-8000-000000000006'),
  150::bigint,'F1 stored amount');
select lives_ok($$select atum.company_store_finish(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000006',
  (select jsonb_set(jsonb_set(r,'{purchase,idempotencyKey}','"42000000-0000-4000-8000-000000000006"'),
  '{purchase,id}','"42000000-0000-4000-8000-000000000008"') from receipt))$$,'F2 other authorized actor records charge');
select lives_ok($$select atum.company_store_finish(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  (select jsonb_set(r,'{purchase,state}','"granted"') from receipt))$$,'F3 out of order state accepted');
select throws_ok($$select atum.company_store_finish(pg_temp.p('owner'),gen_random_uuid(),'42000000-0000-4000-8000-000000000001',
  (select r from receipt))$$,'P0001','matrix_denied','wrong company finish denied');
select lives_ok($$select atum.company_store_cancel_record(pg_temp.p('admin'),pg_temp.co(),gen_random_uuid(),
  '42000000-0000-4000-8000-000000000004','admin')$$,'F5 audit survives role change and missing receipt');
select is((select result#>>'{purchase,state}' from atum_private.company_store_actions where request='42000000-0000-4000-8000-000000000001'),
  'completed','F3/R1 delivery cannot regress');
select is((select count(*) from atum_private.company_store_actions where company=pg_temp.co() and action='cancel'),
  2::bigint,'F5 missing receipt cancel stored exactly once');
select is((select count(*) from atum_private.company_store_actions where company=pg_temp.co() and action='cancel' and actor=pg_temp.p('admin') and role='admin' and agent='42000000-0000-4000-8000-000000000004'),
  2::bigint,'F5 stored canceller role and agent');
-- A completed cancellation must survive older active and entitlement-free snapshots.
update receipt set r=jsonb_set(r,'{entitlement}',r->'entitlement'||'{"subscription":{"state":"cancelled"}}');
select atum.company_store_finish(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  (select r from receipt));
select atum.company_store_finish(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  (select jsonb_set(jsonb_set(r,'{purchase,state}','"granted"'),'{entitlement,subscription,state}',
  '"active"') from receipt));
select is(atum.company_store_begin(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  pg_temp.intent())#>>'{result,entitlement,subscription,state}','cancelled','R1 begin replay never resurrects active subscription');
select atum.company_store_finish(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  (select jsonb_set(jsonb_set(r,'{purchase,state}','"paid"'),'{entitlement}','null') from receipt));
select is((select entitlement::text from atum_private.company_store_actions where request='42000000-0000-4000-8000-000000000001'),
  '42000000-0000-4000-8000-000000000005','R1 missing entitlement preserves stored id');
select is((select result from atum_private.company_store_actions where request='42000000-0000-4000-8000-000000000001'),
  (select r from receipt),'R1 entire newer result retained');
select is((select r->>'itemId' from jsonb_array_elements(atum.company_store_receipts(pg_temp.p('owner'),
  pg_temp.co())->'receipts') r where r->>'purchaseId'='42000000-0000-4000-8000-000000000003'),'researcher',
  'R1 receipt item comes from immutable purchase');
select atum.company_store_finish(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  (select jsonb_set(r,'{entitlement}','null') from receipt));
select is((select result->'entitlement' from atum_private.company_store_actions where request='42000000-0000-4000-8000-000000000001'),
  (select r->'entitlement' from receipt),'R1 equal delivery state without entitlement retains known metadata');
select throws_ok($$select atum.company_store_finish(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000001',
  (select jsonb_set(r,'{entitlement,id}','"42000000-0000-4000-8000-000000000099"') from receipt))$$,
  'PT409','matrix_request_conflict','R1 conflicting entitlement refused');
select is((select entitlement::text from atum_private.company_store_actions where request='42000000-0000-4000-8000-000000000001'),
  '42000000-0000-4000-8000-000000000005','R1 conflict leaves id intact');
-- Required, caller-attested cancellation metadata cannot fall back to the buyer.
select throws_ok($$select atum.company_store_cancel_record(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000005')$$,
  '42883',null,'R3 omitted role and agent rejected');
select throws_ok($$select atum.company_store_cancel_record(pg_temp.p('owner'),pg_temp.co(),'42000000-0000-4000-8000-000000000005',
  null,null)$$,'P0001','matrix_denied','R3 null role and agent rejected even on replay');
-- Real second company and foreign agent, not a random nonexistent company.
select set_config('g420.co2',atum.company_workspace_command_v11(pg_temp.p('solo'),'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Other Store Co'))#>>'{company,id}',
  true);
create function pg_temp.co2() returns uuid language sql as $$ select current_setting('g420.co2')::uuid $$;
insert into atum.principals(id,kind) values('42000000-0000-4000-8000-000000000090','agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user) values(pg_temp.co2(),
  '42000000-0000-4000-8000-000000000090','https://company-store.test','foreign','@foreign:company-store.test');
create or replace function atum_private.company_store_target(p_company uuid,p_intent jsonb) returns uuid language sql as $$ select coalesce((p_intent#>>'{target,agentId}')::uuid,
  '42000000-0000-4000-8000-000000000004'::uuid) $$;
select throws_ok($$select atum.company_store_finish(pg_temp.p('solo'),pg_temp.co2(),'42000000-0000-4000-8000-000000000001',
  (select r from receipt))$$,'P0001','matrix_denied','cross-company finish refused');
select throws_ok($$select atum.company_store_recover(pg_temp.p('solo'),pg_temp.co2(),'42000000-0000-4000-8000-000000000003')$$,
  'P0001','matrix_denied','cross-company recovery refused');
select throws_ok($$select atum.company_store_recover(pg_temp.p('solo'),pg_temp.co(),'42000000-0000-4000-8000-000000000003')$$,
  'P0001',null,'foreign owner cannot recover via original company');
select throws_ok($$select atum.company_store_begin(pg_temp.p('owner'),pg_temp.co(),gen_random_uuid(),
  pg_temp.intent()||'{"target":{"agentId":"42000000-0000-4000-8000-000000000090"}}')$$,'P0001','matrix_denied',
  'begin rejects foreign company agent');
select throws_ok($$select atum.company_store_cancel_record(pg_temp.p('owner'),pg_temp.co(),gen_random_uuid(),
  '42000000-0000-4000-8000-000000000090','owner')$$,'P0001','matrix_denied','cancel rejects foreign company agent');
select throws_ok($$select atum.company_store_cancel_record(pg_temp.p('member'),pg_temp.co(),gen_random_uuid(),
  '42000000-0000-4000-8000-000000000004','member')$$,'P0001','matrix_denied','cancel rejects non-hiring role');
select * from finish();
rollback;
