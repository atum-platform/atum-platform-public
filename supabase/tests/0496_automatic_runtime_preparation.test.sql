begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select ok(has_function_privilege('atum_ratelimit_preparer','atum.agent_ratelimit_plan(uuid)','execute'),'trusted chat job can plan');
select ok(has_function_privilege('atum_ratelimit_preparer','atum.agent_ratelimit_record(uuid,uuid,bigint,text)','execute'),'trusted chat job can import');
select ok(not has_function_privilege('service_role','atum.agent_ratelimit_record(uuid,uuid,bigint,text)','execute'),'Shell cannot forge receipt');
select ok(not has_function_privilege('authenticated','atum.agent_ratelimit_record(uuid,uuid,bigint,text)','execute'),'client cannot forge receipt');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum' and has_function_privilege('atum_ratelimit_preparer',p.oid,'execute')
 and p.oid not in ('atum.agent_ratelimit_plan(uuid)'::regprocedure,
 'atum.agent_ratelimit_record(uuid,uuid,bigint,text)'::regprocedure)
 and p.oid is distinct from to_regprocedure('atum.invite_guard_agent_owners()')
 and p.oid is distinct from to_regprocedure('atum.invite_guard_agent_policies()')
 and p.oid is distinct from to_regprocedure('atum.directory_public_agents()')
 and p.oid is distinct from to_regprocedure('atum.invite_guard_company_bots()')
 and p.oid is distinct from to_regprocedure('atum.invite_guard_stranger_rooms()')),0::bigint,
 'schema usage exposes only the rate-limit and invite-guard operator seams');
-- Existing canonical identity and configure path, with the actual granted role.
select set_config('r.owner',atum.matrix_resolve_principal('https://auth.atumplatform.com/','RATEOWNER')->>'principal',true);
select set_config('r.agent',atum.matrix_assign_agent(current_setting('r.owner')::uuid,'https://auth.atumplatform.com/','RATEAGENT','@agent-0123456789abcdef0123:atumplatform.com')::text,true);
select atum.agent_runtime_configure(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,
 '49600000-0000-4000-8000-000000000001','49600000-0000-4000-8000-000000000002','hermes:test','/agents/rate','opaque');
-- The test runner administers this role (it created it) but is not a member; join it
-- for this rolled-back transaction only, as 0190 does for ledger_operator.
grant atum_ratelimit_preparer to current_user;
-- The minimal preparer role cannot see pgTAP (extensions schema). Call only its two RPCs under
-- the role, capture each outcome, then assert as the test runner.
set local role atum_ratelimit_preparer;
select set_config('t.plan_before',jsonb_array_length(atum.agent_ratelimit_plan(null))::text,true);
do $$ begin
 perform atum.agent_ratelimit_record(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,1,'@agent-0123456789abcdef0123:atumplatform.com');
 perform set_config('t.stale','no error',true);
exception when others then perform set_config('t.stale',sqlstate||':'||sqlerrm,true);
end $$;
do $$ begin
 perform atum.agent_ratelimit_record(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,0,'@agent-0123456789abcdef0123:atumplatform.com');
 perform set_config('t.import','ok',true);
exception when others then perform set_config('t.import',sqlstate||':'||sqlerrm,true);
end $$;
select set_config('t.plan_after',atum.agent_ratelimit_plan(null)::text,true);
do $$ begin
 perform atum.agent_ratelimit_record(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,0,'@agent-0123456789abcdef0123:atumplatform.com');
 perform set_config('t.replay','ok',true);
exception when others then perform set_config('t.replay',sqlstate||':'||sqlerrm,true);
end $$;
reset role;
select is(current_setting('t.plan_before'),'1','preparer discovers missing receipt');
select is(current_setting('t.stale'),'P0001:runtime_ratelimit_stale','preparer cannot import stale generation');
select is(current_setting('t.import'),'ok','preparer imports generation-bound receipt');
select is(current_setting('t.plan_after')::jsonb,'[]'::jsonb,'successful preparation leaves retry queue');
select is(current_setting('t.replay'),'ok','preparer replay is idempotent');
select ok(atum_private.agent_ratelimit_verified(current_setting('r.agent')::uuid),'receipt satisfies existing cutover authority');
-- New generations lead, then agent creation time independently of UUID ordering.
do $$ declare i integer; owner_id uuid; agent_id uuid; begin
 for i in 1..3 loop
  owner_id:=(atum.matrix_resolve_principal('https://auth.atumplatform.com/','R4OWNER'||i)->>'principal')::uuid;
  agent_id:=atum.matrix_assign_agent(owner_id,'https://auth.atumplatform.com/','R4AGENT'||i,
    '@agent-'||repeat(i::text,20)||':atumplatform.com');
  update atum.principals set created_at='2026-11-01'::timestamptz+i*interval '1 day' where id=agent_id;
  insert into atum_private.agent_runtime(agent,owner,generation) values(agent_id,owner_id,case when i=1 then 2 else 1 end);
  perform set_config('r.agent'||i,agent_id::text,true);
 end loop;
end $$;
set local role atum_ratelimit_preparer;
select set_config('t.order',atum.agent_ratelimit_plan(null)::text,true);
reset role;
select is(current_setting('t.order')::jsonb->0->>'agent',current_setting('r.agent1'),'newest generation leads preparation');
select is(current_setting('t.order')::jsonb->1->>'agent',current_setting('r.agent3'),'most recently created agent leads within generation');
select is(current_setting('t.order')::jsonb->2->>'agent',current_setting('r.agent2'),'older generation peer follows fresh signup');
select * from finish();
rollback;
