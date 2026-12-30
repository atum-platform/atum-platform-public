-- 0246: cloud at sign-up. The DEFAULT agent gets the 0233 lifecycle row so the controller creates its room.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.err_detail(p_sql text) returns text language plpgsql as $$
declare d text;
begin execute p_sql; return 'no error';
exception when others then get stacked diagnostics d = pg_exception_detail; return sqlerrm||'/'||coalesce(d,''); end $$;

-- ── Fixture: offer, the one cloud disclosure (v1), controller, owner A with default + created agent, owner B ──
insert into atum.cloud_trial_offers(
  version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(246,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity)
values('24600000-0000-4000-8000-000000000001',true,6);
insert into atum_private.cloud_controller_credentials(controller,digest)
values('24600000-0000-4000-8000-000000000001',repeat('d',64));
select set_config('s.a',atum.matrix_resolve_principal('https://signup.test/','SIGNUP-OWNER-A')->>'principal',true);
select set_config('s.b',atum.matrix_resolve_principal('https://signup.test/','SIGNUP-OWNER-B')->>'principal',true);
select set_config('s.a_agent',atum.matrix_assign_agent(current_setting('s.a')::uuid,
  'https://signup.test/','signup-a','@signup-a:signup.test')::text,true);
select set_config('s.b_agent',atum.matrix_assign_agent(current_setting('s.b')::uuid,
  'https://signup.test/','signup-b','@signup-b:signup.test')::text,true);
select set_config('s.req','24600000-0000-4000-8000-0000000000a1',true);
select set_config('s.req2','24600000-0000-4000-8000-0000000000a2',true);
select set_config('s.reqb','24600000-0000-4000-8000-0000000000b1',true);

select ok((select is_default and status='active' from atum.assistants
    where owner_principal=current_setting('s.a')::uuid and principal=current_setting('s.a_agent')::uuid),
  'fixture: the first agent is the active default assistant');

-- A created (non-default) agent for owner A, enrolled under its own request.
create temporary table s_second_begin on commit drop as
  select atum.matrix_agent_create_begin(current_setting('s.a')::uuid,current_setting('s.req2')::uuid,'Second') r;
create temporary table s_second on commit drop as
  select atum.matrix_agent_create_finish(current_setting('s.a')::uuid,current_setting('s.req2')::uuid,
    'https://signup.test/','SIGNUP-SECOND','@'||(select r->>'username' from s_second_begin)||':signup.test') r;
select set_config('s.second',(select r->'agent'->>'principal' from s_second),true);
select ok((select not is_default from atum.assistants where principal=current_setting('s.second')::uuid),
  'fixture: the created agent is not the default');

select ok(has_function_privilege('service_role','atum.cloud_signup_eligible(uuid,uuid)','execute')
 and not has_function_privilege('anon','atum.cloud_signup_eligible(uuid,uuid)','execute')
 and not has_function_privilege('authenticated','atum.cloud_signup_eligible(uuid,uuid)','execute'),
 'eligibility remains service-role only');
update atum.matrix_agents set answering_mode='local' where principal=current_setting('s.a_agent')::uuid;
select is(atum.cloud_signup_eligible(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid)->>'eligible','true','fresh local is eligible');
update atum.matrix_agents set answering_mode='cloud' where principal=current_setting('s.a_agent')::uuid;
select is(atum.cloud_signup_eligible(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid)->>'eligible','true','fresh cloud is eligible');
-- 0494 (S2 for everyone): a fresh non-default hire is eligible like the default agent.
select is(atum.cloud_signup_eligible(current_setting('s.a')::uuid,current_setting('s.second')::uuid)->>'eligible','true','fresh non-default hire eligible (0494)');
insert into atum.matrix_executors(id,owner,agent,kind,device,operation_id,state)
 values('48400000-0000-4000-8000-0000000000e1',current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid,
 'local','ATUM_LOCAL_484',gen_random_uuid(),'revoked');
select is(atum.cloud_signup_eligible(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid)->>'reason','has_history','even revoked executor history refused');
delete from atum.matrix_executors where id='48400000-0000-4000-8000-0000000000e1';
select atum.cloud_trial_decide(current_setting('s.a')::uuid,gen_random_uuid(),'accept',246,1);
create temporary table signup484 on commit drop as select atum.cloud_enrollment_create(
 current_setting('s.a')::uuid,jsonb_build_object('requestId',current_setting('s.req'),'kind','cloud',
 'agentPrincipal',current_setting('s.a_agent'),'ownerDevice','atum-signup','disclosureVersion',1)) r;
select is(atum.cloud_signup_eligible(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid)->>'reason','has_history','live enrollment refused');
-- Prove the independent enrollment fence without deleting an executor referenced by the enrollment.
update atum.matrix_executors set agent=current_setting('s.second')::uuid
 where id=(select (r->'enrollment'->>'executorId')::uuid from signup484);
select is(atum.cloud_signup_eligible(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid)->>'reason','has_history','live enrollment alone blocks duplicate signup');
update atum.matrix_executors set agent=current_setting('s.a_agent')::uuid
 where id=(select (r->'enrollment'->>'executorId')::uuid from signup484);
select lives_ok(format($q$select atum.cloud_signup_begin(%L,%L,1,%L)$q$,current_setting('s.a'),current_setting('s.req'),current_setting('s.a_agent')),'born-cloud default bootstraps through real begin');
select is(atum.cloud_signup_begin(current_setting('s.a')::uuid,current_setting('s.req')::uuid,1),
 atum.cloud_signup_begin(current_setting('s.a')::uuid,current_setting('s.req')::uuid,1),'born-cloud bootstrap replay idempotent');
select is(atum.mobile_agent_lifecycle_snapshot(current_setting('s.a')::uuid,current_setting('s.req')::uuid)->'assistant'->>'answering',
 'cloud','bootstrap snapshot preserves cloud: carry-forward needs no legacy mode switch');
update atum.principals set state='suspended' where id=current_setting('s.b_agent')::uuid;
select is(atum.cloud_signup_eligible(current_setting('s.b')::uuid,current_setting('s.b_agent')::uuid)->>'eligible','false','inactive agent refused');
update atum.principals set state='suspended' where id=current_setting('s.b')::uuid;
select throws_ok(format($q$select atum.cloud_signup_eligible(%L,%L)$q$,current_setting('s.b'),current_setting('s.b_agent')),'matrix_denied','inactive owner refused');
select * from finish();
rollback;
