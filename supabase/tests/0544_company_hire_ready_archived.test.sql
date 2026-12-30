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
-- Repeat with real authority mutations after the authenticated host receipt.
create function pg_temp.assert_timeout_release() returns setof text language plpgsql as $$
begin
 return next is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),false,'authority change denies settlement after ready');
 update atum_private.company_agent_hires set created_at=clock_timestamp()-interval '31 minutes';
 return next is(atum.company_hire_ready(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),false,'receipt cannot bypass changed authority after timeout');
 perform ledger.release((result->>'hold')::uuid,'authority-release') from held;
 perform atum.company_hire_released(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid,current_setting('n.purchase')::uuid);
 return next is((select state from atum_private.company_agent_hires),'ended','released preparation ends');
 return next is((select desired from atum_private.agent_runtime where agent=current_setting('s1.agent')::uuid),'stopped','release stops runtime');
 return next is((select generation from atum_private.agent_runtime where agent=current_setting('s1.agent')::uuid),2::bigint,'release fences runtime generation');
 return next is((select count(*) from atum_private.agent_runtime_credentials where agent=current_setting('s1.agent')::uuid),0::bigint,'release deletes credentials');
 return next is((select count(*) from ledger.operations where kind='settle_purchase'),0::bigint,'authority failure releases without charge');
 -- Duplicate release must not advance the generation again.
 perform atum.company_hire_released(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid,current_setting('n.purchase')::uuid);
 return next is((select generation from atum_private.agent_runtime where agent=current_setting('s1.agent')::uuid),2::bigint,'release is idempotent');
end $$;
update atum_private.company_channels set state='archived',archived_at=clock_timestamp() where id=current_setting('d0.channel')::uuid;
select * from pg_temp.assert_timeout_release();
select * from finish();
rollback;
