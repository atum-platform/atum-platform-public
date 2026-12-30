begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0542_company_agent.seed.sql
select set_config('t.company_offer',(select offer_id from atum_private.company_agent_listings order by offer_id limit 1),false);
update atum_private.company_agent_listings set live=true;
update atum_private.company_agent_hires set state='ended';
create temp table first_attempt as select atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),gen_random_uuid()) result;
update atum_private.company_agent_hires set created_at=clock_timestamp()-interval '31 minutes' where state='preparing';
select isnt(atum.company_hire_begin(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,current_setting('t.company_offer'),gen_random_uuid())->>'username',(select result->>'username' from first_attempt),'expired unbound MAS failure gets a new hire');
select is((select count(*) from atum_private.company_agent_hires where state='ended'),2::bigint,'abandoned unbound hire ended');
select * from finish();
rollback;
