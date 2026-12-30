begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
insert into auth.users(id) values
 ('13000000-0000-4000-8000-000000000001'),('13000000-0000-4000-8000-000000000002');
insert into atum.account_memberships(user_id,status,email_verified) values
 ('13000000-0000-4000-8000-000000000001','active',true),('13000000-0000-4000-8000-000000000002','active',true);
insert into atum_private.proton_wallets(user_id,balance_protons,funded) values
 ('13000000-0000-4000-8000-000000000001',5000,true),('13000000-0000-4000-8000-000000000002',5000,true);
insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits) values
 ('13000000-0000-4000-8000-000000000001',10000,1),('13000000-0000-4000-8000-000000000002',10000,1);
update atum_private.proton_commercial_settings set spending_enabled=true where singleton;
insert into atum.assistants(id,owner_user_id,identity_id,display_name) values
 ('13000000-0000-4000-8000-00000000000a','13000000-0000-4000-8000-000000000001','13000000-0000-4000-8000-00000000001a','Alice'),
 ('13000000-0000-4000-8000-00000000000b','13000000-0000-4000-8000-000000000001','13000000-0000-4000-8000-00000000001b','Bob'),
 ('13000000-0000-4000-8000-00000000000c','13000000-0000-4000-8000-000000000002','13000000-0000-4000-8000-00000000001c','Carol');
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,state,updated_reason) values
 ('agent','test/employee','{"en":"Employee","vi":"Nhân viên"}','{"vi":"Nhân viên"}',
 '{"description":{"vi":"Nhân viên"},"try_prompt":{"vi":"Viết"},"needs":[]}',
 'A','var(--atum-test)','{"type":"cloud_agent"}',100,'listed','hiring_fixture');
insert into atum_private.catalog_offers(id,kind,item_id,price_protons,version,active,updated_reason)
 values('13000000-0000-4000-8000-0000000000ff','agent','test/employee',1000,1,true,'hiring_fixture');
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
 values('13000000-0000-4000-8000-0000000000ff',1,1000);
select atum.publish_protected_catalog_revision('agent','test/employee','Synthetic employee instructions','{"preferred":[],"requiredCapabilities":[]}');
create function pg_temp.hire(agent uuid, operation uuid, version integer default 1, consent boolean default true) returns jsonb
 language sql as $$ select atum.desktop_hire_agent('13000000-0000-4000-8000-000000000001',agent,
 '13000000-0000-4000-8000-0000000000ff',version,operation,consent); $$;
create function pg_temp.current_hire() returns atum_private.agent_hires language sql as $$
 select h from atum_private.agent_hires h where assistant_id='13000000-0000-4000-8000-00000000000a'; $$;
create function pg_temp.balance() returns numeric language sql as $$
 select balance_protons from atum_private.proton_wallets where user_id='13000000-0000-4000-8000-000000000001'; $$;
select throws_ok($q$select pg_temp.hire('13000000-0000-4000-8000-00000000000a','13000000-0000-4000-8000-000000000101',1,false)$q$,'22023','invalid_request','automatic renewal requires explicit consent');
select throws_ok($q$select pg_temp.hire('13000000-0000-4000-8000-00000000000c','13000000-0000-4000-8000-000000000101')$q$,'42501','denied','cannot hire for a foreign employee');
select throws_ok($q$select atum.desktop_purchase_catalog_item('13000000-0000-4000-8000-000000000001','13000000-0000-4000-8000-0000000000ff',1,'13000000-0000-4000-8000-000000000101')$q$,'22023','feature_unavailable','one-time checkout cannot grant perpetual employee access');
create temporary table hired as select pg_temp.hire('13000000-0000-4000-8000-00000000000a','13000000-0000-4000-8000-000000000101') result;
select is((select result->>'outcome' from hired),'completed','first hire completes');
select is(pg_temp.balance(),4000::numeric,'one fee deducted and no allowance minted');
select is(pg_temp.hire('13000000-0000-4000-8000-00000000000a','13000000-0000-4000-8000-000000000101')->'purchase',
 (select result->'purchase' from hired),'lost-response replay returns original receipt');
select is(pg_temp.hire('13000000-0000-4000-8000-00000000000a','13000000-0000-4000-8000-000000000102')->>'outcome','already_active','second hire click cannot charge an active period');
select is(pg_temp.balance(),4000::numeric,'replay and double click spend nothing');
select throws_ok($q$select pg_temp.hire('13000000-0000-4000-8000-00000000000b','13000000-0000-4000-8000-000000000101')$q$,'22023','idempotency_conflict','purchase identity binds employee');
select is(atum_private.hire_month_boundary('2027-01-31 10:15+00',1),'2027-02-28 10:15+00'::timestamptz,'short month uses last day');
select is(atum_private.hire_month_boundary('2027-01-31 10:15+00',2),'2027-03-31 10:15+00'::timestamptz,'following month returns to original day');
select is(atum_private.hire_month_boundary('2028-01-31 10:15+00',1),'2028-02-29 10:15+00'::timestamptz,'leap month is calendar-aware');
select is(atum.desktop_cancel_agent_hire('13000000-0000-4000-8000-000000000001',(pg_temp.current_hire()).id)->>'state','active','cancellation retains paid access');
select ok(not (pg_temp.current_hire()).renewal_enabled,'cancellation stops automatic collection');
select is(pg_temp.hire('13000000-0000-4000-8000-00000000000a','13000000-0000-4000-8000-000000000101')->'subscription'->>'renewal_enabled','false','old checkout replay cannot undo cancellation');
select is(atum_private.renew_agent_hire((pg_temp.current_hire()).id),'not_due','cancelled hire cannot auto-renew');
select is(pg_temp.hire('13000000-0000-4000-8000-00000000000a','13000000-0000-4000-8000-000000000103')->>'outcome','already_active','explicit resume before paid end needs no fee');
-- Operator-only clock fixtures. The immutable period receipts stay untouched.
update atum_private.agent_hires set billing_anchor=now()-interval '1 month 1 hour',
 period_start=now()-interval '1 month 1 hour',period_end=now()-interval '1 hour',next_attempt_at=now()-interval '1 hour'
 where id=(pg_temp.current_hire()).id;
select ok(not atum_private.agent_hire_active(pg_temp.current_hire()),'expiry pauses use even if the scheduler has stopped');
select is(atum_private.renew_agent_hire((pg_temp.current_hire()).id),'renewed','due renewal collects the next period');
select is(pg_temp.balance(),3000::numeric,'renewal debits exactly one monthly fee');
select is(atum_private.renew_agent_hire((pg_temp.current_hire()).id),'not_due','repeated scheduler call cannot duplicate a period');
select is((select count(*) from atum_private.agent_hire_periods where hire_id=(pg_temp.current_hire()).id),2::bigint,'each paid period has one immutable receipt');
select ok(atum_private.agent_hire_active(pg_temp.current_hire()),'successful renewal restores paid access');
-- A price version change cannot mutate the consented fee or collect a new one.
update atum_private.catalog_offer_versions set deactivated_at=now() where offer_id='13000000-0000-4000-8000-0000000000ff' and version=1;
update atum_private.catalog_offers set version=2,price_protons=1200 where id='13000000-0000-4000-8000-0000000000ff';
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons) values('13000000-0000-4000-8000-0000000000ff',2,1200);
update atum_private.agent_hires set period_start=now()-interval '1 month 1 hour',period_end=now()-interval '1 hour',next_attempt_at=now()-interval '1 hour' where id=(pg_temp.current_hire()).id;
select is(atum_private.renew_agent_hire((pg_temp.current_hire()).id),'offer_changed','new price requires new customer consent');
select is(pg_temp.balance(),3000::numeric,'price change collects nothing');
select ok(not (pg_temp.current_hire()).renewal_enabled,'changed offer cannot retry debit later without consent');
select is(pg_temp.hire('13000000-0000-4000-8000-00000000000a','13000000-0000-4000-8000-000000000104')->>'outcome','offer_changed','stale checkout sees changed offer');
select throws_ok($q$select pg_temp.hire('13000000-0000-4000-8000-00000000000a','13000000-0000-4000-8000-000000000104',2)$q$,'22023','idempotency_conflict','changed-offer retry binds original intent');
-- Avoid a test-only same-transaction start collision with the first period.
update atum_private.agent_hires set period_start=now()-interval '2 months',period_end=now()-interval '1 month' where id=(pg_temp.current_hire()).id;
-- Actual API transactions have a new now(); make this test rehire use another employee.
select is(pg_temp.hire('13000000-0000-4000-8000-00000000000b','13000000-0000-4000-8000-000000000105',2)->>'outcome','completed','new hire explicitly accepts revised price');
select is(pg_temp.balance(),1800::numeric,'only consented revised price is charged');
update atum_private.agent_hires set renewal_enabled=true,next_attempt_at=now()-interval '1 hour',period_end=now()-interval '4 days',period_start=now()-interval '1 month 4 days' where id=(pg_temp.current_hire()).id;
select is(atum_private.renew_agent_hire((pg_temp.current_hire()).id),'renewal_expired','missed billing periods require an explicit rehire');
select is(pg_temp.balance(),1800::numeric,'missed months are never back-billed');
select ok(not has_table_privilege('authenticated','atum_private.agent_hires','SELECT'),'private billing state is not directly exposed');
select ok(not has_function_privilege('authenticated','atum.desktop_hire_agent(uuid,uuid,uuid,integer,uuid,boolean)','EXECUTE'),'client cannot select a different payer through RPC');
select ok(not has_function_privilege('authenticated','atum.renew_due_agent_hires(integer)','EXECUTE'),'only the database scheduler owner may trigger collection');
select ok(not has_function_privilege('service_role','atum.renew_due_agent_hires(integer)','EXECUTE'),'collection is not exposed as a service RPC');
select is((select prokind::text from pg_proc where oid='atum.renew_due_agent_hires(integer)'::regprocedure),'p','scheduler uses a procedure capable of per-employee commits');
select is(atum.desktop_agent_hires('13000000-0000-4000-8000-000000000002'),'[]'::jsonb,'foreign account list does not expose hires');
select * from finish();
rollback;
