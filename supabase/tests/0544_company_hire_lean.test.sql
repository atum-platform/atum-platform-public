begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0542_company_agent.seed.sql
select set_config('t.company_offer',(select offer_id from atum_private.company_agent_listings order by offer_id limit 1),false);
select is((select count(*) from atum_private.company_agent_listings),1::bigint,'one company Researcher seed');
select is(atum.company_store_runtime(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid)->'kinds','[]'::jsonb,'publication stays dark');
update atum_private.company_agent_listings set live=true;
select is(atum.company_store_runtime(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid)->'kinds','["agent"]'::jsonb,'company live listing and public room enable agent kind');
select ok(not (atum.company_host_binding('specialist-runtime') ? 'reservationId'),'specialist binding drops reservation');
update atum_private.company_agent_hires set state='preparing',purchase=null,entitlement=null,paid_through_at=null;
select throws_ok($$select atum.company_host_binding('specialist-runtime')$$,'P0001','matrix_denied','unpaid preparation cannot turn');
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),false,'no readiness before host callback');
select is(atum.agent_runtime_matrix_session('specialist-runtime')->>'companyRole','company-agent','preparing specialist may pull Matrix session');
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid),null::boolean,'ordinary CoS is not a hire');
select ledger._topup(current_setting('d0.company')::uuid,1000000000,'ready-hold-fixture','ready-topup',atum_private.company_ledger_accounts(current_setting('d0.company')::uuid));
create temp table ready_hold as select ledger.hold(current_setting('d0.company')::uuid,1000000,'purchase','ready-hold') result;
select is((select count(*) from ledger.operations where principal=current_setting('d0.company')::uuid and kind='settle_purchase'),0::bigint,'hold is not a charge before readiness');
create function pg_temp.report_ready() returns void language sql as $$
 select atum.company_hire_host_ready(computer,incarnation,encode(sha256(convert_to('specialist-host','UTF8')),'hex'),owner,agent,generation)
 from atum_private.agent_runtime where agent=current_setting('s1.agent')::uuid
$$;
select lives_ok($$select pg_temp.report_ready()$$,'authenticated host ready callback');
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),true,'host ready permits settlement');
select lives_ok($$select ledger.settle_purchase((result->>'hold')::uuid,current_setting('d0.owner')::uuid,'lean-ready-order','lean-ready-settle') from ready_hold$$,'native ledger settles only after ready');
-- Receipt recorded at minute 29 survives a delayed pass and runtime restart.
update atum_private.company_agent_hires set created_at=clock_timestamp()-interval '31 minutes';
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),true,'in-window receipt remains ready after window');
update atum_private.agent_runtime set generation=generation+1 where agent=current_setting('s1.agent')::uuid;
select lives_ok($$select atum.company_hire_sync(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid,gen_random_uuid(),gen_random_uuid(),clock_timestamp()+interval '1 day',false)$$,'settled entitlement activates hire');
update atum_private.agent_runtime set generation=generation-1 where agent=current_setting('s1.agent')::uuid;
select lives_ok($$select atum.company_host_binding('specialist-runtime')$$,'paid ready hire can answer');
create temp table paid as select * from atum_private.company_agent_hires;
select atum.company_hire_sync(company,agent,purchase,entitlement,paid_through_at-interval '1 hour',false) from paid;
select is((select paid_through_at from atum_private.company_agent_hires),(select paid_through_at from paid),'stale sync cannot shorten paid through');
select atum.company_hire_sync(company,agent,gen_random_uuid(),entitlement,paid_through_at+interval '1 day',false) from paid;
select is((select paid_through_at from atum_private.company_agent_hires),(select paid_through_at+interval '1 day' from paid),'renewal advances fence');
select is(atum.agent_runtime_matrix_session('specialist-runtime')->>'companyRole','company-agent','Matrix pull uses specialist identity');
select ok(not (atum.agent_runtime_matrix_session('specialist-runtime') ?| array['subject','sealedSession']),'no owner signup/session identity');
update atum_private.company_agent_hires set paid_through_at=clock_timestamp()-interval '1 second';
select throws_ok($$select atum.company_host_binding('specialist-runtime')$$,'P0001','matrix_denied','expired paid through fences turns without recovery');
update atum_private.company_agent_hires set state='preparing',host_ready=null,paid_through_at=null,created_at=clock_timestamp()-interval '30 minutes';
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),false,'30 minute preparation timeout cannot settle');
select throws_ok($$select pg_temp.report_ready()$$,'P0001',null,'late host callback denied');
select throws_ok($$select atum.company_hire_sync(company,agent,purchase,entitlement,clock_timestamp()+interval '1 day',false) from paid$$,'P0001','matrix_denied','late entitlement cannot activate timed out hire');
update atum_private.company_agent_hires set state='ready',paid_through_at=clock_timestamp()+interval '1 day',created_at=clock_timestamp();
select atum.company_hire_sync(company,agent,purchase,entitlement,paid_through_at,true) from paid;
select atum.company_hire_sync(company,agent,purchase,entitlement,paid_through_at+interval '2 days',false) from paid;
select is((select state from atum_private.company_agent_hires),'ended','ended is terminal');
select is((select desired from atum_private.agent_runtime where agent=current_setting('s1.agent')::uuid),'stopped','end stops runtime');
-- Exercise the real inline identity path, not a mocked binding.
select set_config('l1.request',gen_random_uuid()::text,false);
select throws_ok($$select atum.company_hire_begin(current_setting('d0.member')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),current_setting('l1.request')::uuid)$$,'P0001','matrix_denied','member cannot hire');
create temp table begun as select atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),current_setting('l1.request')::uuid) result;
select is((select result->>'state' from begun),'create','owner starts one identity inline');
select is(atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),gen_random_uuid())->>'username',(select result->>'username' from begun),'second key shares username');
select is((select count(*) from atum_private.company_agent_hires where state<>'ended'),1::bigint,'one active offer');
select lives_ok($$select atum.company_hire_bound(current_setting('d0.company')::uuid,current_setting('l1.request')::uuid,current_setting('d0.issuer'),'LEANMAS','@lean:company-host.invalid')$$,'MAS identity binds enrollment and home');
select is(atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),gen_random_uuid())->>'state','bound','lost reply recovers same bound identity');
select is((select count(*) from atum_private.cloud_enrollments where kind='company_agent'),2::bigint,'exactly one new specialist enrollment');
-- Marketplace uses these existing ledger seams; release leaves no charge.
select ledger._topup(current_setting('d0.company')::uuid,1000000000,'lean-hold-fixture','lean-topup',atum_private.company_ledger_accounts(current_setting('d0.company')::uuid));
select set_config('l1.purchase',gen_random_uuid()::text,false);
create temp table held as select ledger.hold(current_setting('d0.company')::uuid,1000000,'purchase','store:'||current_setting('l1.purchase')||':hold') result;
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,(select agent from atum_private.company_agent_hires where state='preparing')),false,'held purchase cannot settle before ready');
update atum_private.company_agent_hires set created_at=clock_timestamp()-interval '30 minutes' where state='preparing';
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,(select agent from atum_private.company_agent_hires where state='preparing')),false,'at 30 minutes not eligible');
select is(atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),gen_random_uuid())->>'state','bound','missing Store receipt cannot tombstone an expired hire');
insert into atum_private.company_store_actions(company,request,actor,role,intent,action,agent,purchase,result)
select company,gen_random_uuid(),current_setting('d0.owner')::uuid,'owner',jsonb_build_object('offerId',offer_id),'hire',agent,current_setting('l1.purchase')::uuid,'{}'::jsonb
from atum_private.company_agent_hires where state='preparing';
select is(atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),gen_random_uuid())->>'state','bound','open hold cannot tombstone an expired hire');
select throws_ok($$select atum.company_hire_released(current_setting('d0.company')::uuid,(select agent from atum_private.company_agent_hires where state='preparing'),current_setting('l1.purchase')::uuid)$$,'P0001','matrix_denied','open hold cannot end hire through release callback');
select lives_ok($$select ledger.release((result->>'hold')::uuid,'lean-release') from held$$,'native ledger releases timed out hold');
-- Lost POST response leaves a null-result action; ledger callback can still end it.
update atum_private.company_store_actions set result=null,purchase=null where agent in (select agent from atum_private.company_agent_hires where state='preparing');
select lives_ok($$select atum.company_hire_released(current_setting('d0.company')::uuid,(select agent from atum_private.company_agent_hires where state='preparing'),current_setting('l1.purchase')::uuid)$$,'released uncharged callback ends hire despite lost POST receipt');
select is(atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),gen_random_uuid())->>'state','create','released uncharged hold permits a fresh hire');
select is((select count(*) from atum_private.company_agent_hires where state='ended'),2::bigint,'only ended and released hires were tombstoned');
select is((select count(*) from ledger.operations where principal=current_setting('d0.company')::uuid and kind='settle_purchase'),1::bigint,'timeout added no charge beyond the ready hire');
update atum_private.company_agent_hires set created_at=clock_timestamp()-interval '31 minutes' where state='preparing';
select is(atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),gen_random_uuid())->>'state','create','expired unbound MAS attempt permits fresh hire');
select is((select count(*) from atum_private.company_agent_hires where state='ended'),3::bigint,'unbound abandoned hire ended');
select set_config('l1.other_company',atum.company_workspace_command_v11(current_setting('d0.owner')::uuid,'create',null,
 jsonb_build_object('requestId',gen_random_uuid(),'displayName','Second company'))#>>'{company,id}',false);
insert into atum_private.company_hire_policy(company,enabled) values(current_setting('l1.other_company')::uuid,true);
select is((select count(*) from atum_private.company_hire_policy where enabled),2::bigint,'two companies can independently enable hiring');
update atum_private.company_hire_policy set enabled=false where company=current_setting('d0.company')::uuid;
select is((select enabled from atum_private.company_hire_policy where company=current_setting('l1.other_company')::uuid),true,'disabling first company leaves second enabled');
update atum_private.company_hire_policy set enabled=false;
select is(atum.company_store_runtime(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid)->'kinds','[]'::jsonb,'rollback flag removes kinds');
select ok(not has_function_privilege('service_role','atum.company_hire_sync(uuid,uuid,uuid,uuid,timestamptz,boolean)','execute'),'only ledger syncs entitlement');
select ok(has_function_privilege('ledger_service','atum.company_hire_ready(uuid,uuid)','execute'),'ledger can query readiness');
select * from finish();
rollback;
