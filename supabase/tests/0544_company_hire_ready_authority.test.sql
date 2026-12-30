begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0542_company_agent.seed.sql
select set_config('t.company_offer',(select offer_id from atum_private.company_agent_listings order by offer_id limit 1),false);
update atum_private.company_agent_listings set live=true;
update atum_private.company_agent_hires set state='preparing',purchase=null,entitlement=null,paid_through_at=null,
 offer_id=current_setting('t.company_offer');
select atum.company_hire_host_ready(computer,incarnation,encode(sha256(convert_to('specialist-host','UTF8')),'hex'),owner,agent,generation)
 from atum_private.agent_runtime where agent=current_setting('s1.agent')::uuid;
select ledger._topup(current_setting('d0.company')::uuid,1000000000,'authority-fixture','authority-topup',atum_private.company_ledger_accounts(current_setting('d0.company')::uuid));
select set_config('n.purchase',gen_random_uuid()::text,false);
create temp table held as select ledger.hold(current_setting('d0.company')::uuid,1000000,'purchase','store:'||current_setting('n.purchase')||':hold') result;
-- The receipt bypasses only the preparation clock, never live authority.
update atum_private.company_workspaces set generation=generation+1 where principal=current_setting('d0.company')::uuid;
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),false,'changed authority generation denies settlement');
update atum_private.company_workspaces set generation=generation-1 where principal=current_setting('d0.company')::uuid;
update atum_private.company_channels set visibility='private' where id=current_setting('d0.channel')::uuid;
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),false,'private channel denies settlement');
update atum_private.company_channels set visibility='public' where id=current_setting('d0.channel')::uuid;
select is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),true,'restored authority allows settlement');
-- begin's abandoned cleanup must stop and remove credentials too.
update atum_private.company_agent_hires set created_at=clock_timestamp()-interval '31 minutes';
select ledger.release((result->>'hold')::uuid,'authority-release') from held;
insert into atum_private.company_store_actions(company,request,actor,role,intent,action,agent,purchase,result)
select company,gen_random_uuid(),current_setting('d0.owner')::uuid,'owner',jsonb_build_object('offerId',offer_id),'hire',agent,current_setting('n.purchase')::uuid,'{}'::jsonb from atum_private.company_agent_hires;
select is(atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),gen_random_uuid())->>'state','create','abandoned released hire permits replacement');
select is((select desired from atum_private.agent_runtime where agent=current_setting('s1.agent')::uuid),'stopped','abandonment stops runtime');
select is((select count(*) from atum_private.agent_runtime_credentials where agent=current_setting('s1.agent')::uuid),0::bigint,'abandonment deletes credentials');
select * from finish();
rollback;
