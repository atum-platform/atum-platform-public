begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(65);
\ir ../../scripts/cloud-file-test-fixture.sql

-- ── The blast radius (spec/cloud-answering/v1 `unchanged_functions`) ─────────────────
-- The shared local/cloud bodies remain exactly 0168's. Migration 0209
-- deliberately extends only the cloud lease entry point with the additive readiness key, and 0214
-- adds its one answering-mode guard (one writer per mode); pin that reviewed body too. md5 of
-- prosrc (the text between the dollar quotes) is version-independent. 0222 adds
-- named-task routing to the cloud entry point; ordinary invocation behavior is
-- still exercised below and its selected-executor body remains byte-pinned.
-- 0235 changes exactly one comparison in the shared lease body (a rotating executor with its session serves);
-- the pin follows it, and the 0235 rollback/reapply proofs run this file on both bodies.
select is((select md5(prosrc) from pg_proc where oid='atum_private.matrix_executor_lease_selected(uuid,jsonb,boolean,jsonb)'::regprocedure),
  case when to_regprocedure('atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)') is null then 'e9e1278714f4a936523693b32db95145' else 'eca2a021e55d5af9eae47ee6dec33fc4' end,
  'the shared lease function is 0168''s body, with 0235''s rotation predicate when 0235 is applied');
select is((select md5(prosrc) from pg_proc where oid=coalesce(
    to_regprocedure('atum_private.matrix_invocation_selected_pre_0224(uuid,jsonb,boolean)'),
    to_regprocedure('atum_private.matrix_invocation_selected(uuid,jsonb,boolean)'))),
  '82327d848b9664c20574146b6f886453','the shared invocation function is byte-identical to 0168');
select is((select md5(prosrc) from pg_proc where oid='atum_private.cloud_controller_lease_inner(uuid,jsonb)'::regprocedure),
  case when to_regprocedure('atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)') is null then 'a0a7ced681929f6ba7126f91ea8c7225' else '0bb3b486f92ab132726d8377ab7a64f1' end,
  'the cloud lease inner function matches the reviewed 0214 answering-mode guard, with 0235''s rotation predicate when 0235 is applied');
select is((select md5(prosrc) from pg_proc where oid=coalesce(
    to_regprocedure('atum.cloud_controller_invocation_pre_0224(uuid,jsonb)'),
    to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)'))),
  case when to_regprocedure('atum_private.matrix_agent_task_invocation(uuid,jsonb,boolean)') is null
    then '82542f137b5030ff85654e0630a2f6bf'
    -- 0239 admits a put-back message under a reservation key of its own attempt (one more line over 0238's body) and lets the `complete`
    -- of a put-back message's or occurrence's run through only with the agent's current lease (one more guard).
    when to_regclass('atum_private.cloud_requeues') is not null
    then 'bde041b2c260695521671d5c927b162c'
    -- 0238 passes the turn's outcome to the settlement and answers with the outcome that was recorded: those two edits.
    when to_regprocedure('atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)') is not null
    then '1943420434d37931ef12e5dcd995f5a3'
    else 'd3f8b91a14756c07cf68d81507a259fe' end,
  'the cloud invocation entry point matches the reviewed task extension (with 0238''s outcome-aware settle and 0239''s attempt key when applied) or its 0168 predecessor');
select is((select md5(prosrc) from pg_proc where oid='atum_private.matrix_local_executor_begin_inner(uuid,uuid,text,uuid,text)'::regprocedure),
  'd3339e472d8d32b574678c3c8bc97100','the local begin keeps 0168''s body as its inner function');
select ok((select bool_and(prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}') from pg_proc where oid in (
  'atum_private.matrix_executor_lease_selected(uuid,jsonb,boolean,jsonb)'::regprocedure,'atum_private.matrix_invocation_selected(uuid,jsonb,boolean)'::regprocedure)),
  'the shared functions keep their definer and search path');
select ok(has_function_privilege('service_role','atum.matrix_agent_set_answering_mode(uuid,uuid,text,text)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_agent_set_answering_mode(uuid,uuid,text,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_agent_set_answering_mode(uuid,uuid,text,text)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.matrix_local_executor_begin_inner(uuid,uuid,text,uuid,text)','EXECUTE')
  and not has_table_privilege('service_role','atum_private.matrix_answering_changes','SELECT'),
  'only the service composition can switch, and the inner begin and audit stay private');

-- 0361 makes saved policies the normal authority. This suite deliberately
-- verifies 0179's legacy two-mode wrappers, including mode updates that would
-- otherwise recreate a policy, so keep automatic defaulting outside this
-- transaction's synthetic compatibility island.
-- Finish the usable identity fixture before altering unrelated legacy triggers.
set constraints all immediate;
set constraints all deferred;
do $$ begin
  if exists(select 1 from pg_trigger where tgname='matrix_execution_policy_default_assistant') then
    alter table atum.assistants disable trigger matrix_execution_policy_default_assistant;
    alter table atum.matrix_agents disable trigger matrix_execution_policy_default_agent;
    alter table atum_private.device_services disable trigger matrix_execution_policy_default_device;
    alter table atum.matrix_executors disable trigger matrix_execution_policy_default_executor;
    execute 'delete from atum_private.matrix_execution_policies where owner=$1 and agent=$2'
      using current_setting('f.owner')::uuid,current_setting('f.agent')::uuid;
  end if;
end $$;

-- ── Fixture: two Macs enrolled for the agent the cloud fixture already serves ───────────
-- The shared fixture's agent answers in the cloud (0214). This file starts it local again: the
-- switch releases the cloud holder's lease, and the cloud cannot take it back while local.
create temporary table fixture_local on commit drop as
  select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'local','cloud') r;
select set_config('f.mac_a','17900000-0000-4000-8000-00000000000a',true);
select set_config('f.mac_b','17900000-0000-4000-8000-00000000000b',true);
create temporary table enrolled on commit drop as
  select x, atum.matrix_local_executor_begin(current_setting('f.owner')::uuid,current_setting('f.mac_'||x)::uuid,'enroll',current_setting('f.agent')::uuid,'MAC-'||upper(x)) r
  from (values ('a'),('b')) v(x);
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('f.mac_'||x)::uuid,(r->>'operationId')::uuid,
  'Session179'||x,clock_timestamp()+interval '30 minutes') from enrolled;

-- Run a statement and always roll it back, keeping its result or its error.
create function pg_temp.probe(p_sql text) returns jsonb language plpgsql as $$
declare r jsonb; v_state text; v_msg text; v_detail text;
begin
  begin
    execute p_sql into r;
    raise exception using errcode='P0999',message='probe',detail=coalesce(r::text,'null');
  exception when others then
    get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
    if v_state='P0999' then return jsonb_build_object('result',v_detail::jsonb); end if;
    return jsonb_strip_nulls(jsonb_build_object('error',v_state,'message',v_msg,'detail',nullif(v_detail,'')));
  end;
end $$;
-- Volatile values (time, random tokens and device IDs) differ between two runs.
create function pg_temp.norm(p jsonb) returns jsonb language sql as $$
  select case when jsonb_typeof(p->'result')='object' then jsonb_build_object('result',(select coalesce(jsonb_object_agg(k,
    case when k in ('acquiredAt','expiresAt','until','leaseToken','boundary','operationId','deviceId','invocationId') then '"*"'::jsonb else v end),'{}'::jsonb)
    from jsonb_each(p->'result') e(k,v))) else p end
$$;
create function pg_temp.same(p_wrapper text,p_inner text) returns boolean language sql as $$
  select pg_temp.norm(pg_temp.probe(p_wrapper))=pg_temp.norm(pg_temp.probe(p_inner))
$$;
create temporary table lease_inputs on commit drop as select v from (values
  (jsonb_build_object('operation','acquire','executorId',current_setting('f.mac_a'),'protocol',2)),
  (jsonb_build_object('operation','acquire','executorId',current_setting('f.mac_a'))),
  (jsonb_build_object('operation','release','executorId',current_setting('f.mac_b'),'protocol',2,'leaseToken',gen_random_uuid())),
  (jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),'protocol',2)),
  (jsonb_build_object('operation','acquire','executorId','not-a-uuid')),
  (jsonb_build_object('operation','steal','executorId',current_setting('f.mac_a'))),
  ('[1,2]'::jsonb),('"text"'::jsonb),(null::jsonb)) i(v);
create temporary table claim_inputs on commit drop as select v from (values
  (jsonb_build_object('operation','claim','executorId',current_setting('f.mac_a'),'roomId','!local:test','eventId','$local179','requestHash',repeat('d',64),
    'senderDevice','MAC-A','protocol',2,'admission','interactive')),
  (jsonb_build_object('operation','claim','executorId',current_setting('f.mac_a'),'roomId','!local:test','eventId','$legacy179','requestHash',repeat('d',64),'senderDevice','MAC-A')),
  (jsonb_build_object('operation','claim','executorId',current_setting('f.mac_a'),'roomId','!local:test','eventId','$auto179','requestHash',repeat('d',64),
    'senderDevice','MAC-A','protocol',2,'admission','automatic','leaseToken',gen_random_uuid())),
  (jsonb_build_object('operation','complete','executorId',current_setting('f.mac_b'),'roomId','!local:test','eventId','$none','requestHash',repeat('d',64),
    'senderDevice','MAC-B','invocationId',gen_random_uuid())),
  (jsonb_build_object('operation','claim','executorId',gen_random_uuid(),'roomId','!local:test','eventId','$x','requestHash',repeat('d',64),'senderDevice','X')),
  (jsonb_build_object('operation','claim','executorId','not-a-uuid')),('{}'::jsonb)) i(v);

-- ── Local mode: every entry point returns exactly what its inner call returns ──────────
select is((select atum.matrix_agents_projection(current_setting('f.owner')::uuid)->0->>'answering'),'local','the fixture''s agent answers locally again');
select is((select atum.matrix_agents_projection(current_setting('f.owner')::uuid)->0->>'agentPrincipal'),current_setting('f.agent'),
  'the roster names the agent principal the switch route takes');
select is((select (atum.matrix_agents_projection(current_setting('f.owner')::uuid)->0->>'answeringChangedAt')::bigint),
  (select (r->>'changedAt')::bigint from fixture_local),'the roster shows when the agent last switched');
-- 0284: a held protocol-2 Mac lease also carries the agent's lease generation as `selection`; all else is the inner result.
select ok((select bool_and(pg_temp.same(format('select atum.matrix_executor_lease(%L,%L)-''selection''',current_setting('f.owner'),v),
  format('select atum_private.matrix_executor_lease_selected(%L,%L,false,null)',current_setting('f.owner'),v))) from lease_inputs),
  'local mode: every lease input gives the inner result, valid or not');
select ok((select bool_and(pg_temp.same(format('select atum.matrix_invocation(%L,%L)',current_setting('f.owner'),v),
  format('select atum_private.matrix_invocation_selected(%L,%L,false)',current_setting('f.owner'),v))) from claim_inputs),
  'local mode: every invocation input gives the inner result, valid or not');
select ok(pg_temp.same(format('select atum.matrix_executor_begin(%L,%L,%L)',current_setting('f.owner'),'17900000-0000-4000-8000-0000000000c1','enroll'),
  format('select atum.matrix_participant_executor_begin(%L,%L,%L,null,null)',current_setting('f.owner'),'17900000-0000-4000-8000-0000000000c1','enroll')),
  'local mode: a default-agent enrollment is the participant begin');
select ok(pg_temp.same(format('select atum.matrix_executor_begin(%L,%L,%L)',current_setting('f.owner'),current_setting('f.mac_a'),'revoke'),
  format('select atum.matrix_participant_executor_begin(%L,%L,%L,null,null)',current_setting('f.owner'),current_setting('f.mac_a'),'revoke')),
  'local mode: a revocation is the participant begin');
select ok(pg_temp.same(format('select atum.matrix_agent_executor_begin(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.agent'),current_setting('f.mac_b'),'enroll'),
  format('select atum_private.matrix_executor_begin(%L,%L,%L,null,null,%L)',current_setting('f.owner'),current_setting('f.mac_b'),'enroll',current_setting('f.agent'))),
  'local mode: a named-agent rotation is the private begin');
select ok(pg_temp.same(format('select atum.matrix_agent_executor_begin(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.agent'),current_setting('f.mac_b'),'bogus'),
  format('select atum_private.matrix_executor_begin(%L,%L,%L,null,null,%L)',current_setting('f.owner'),current_setting('f.mac_b'),'bogus',current_setting('f.agent'))),
  'local mode: an invalid begin action fails exactly as before');
select ok(pg_temp.same(format('select atum.matrix_local_executor_begin(%L,%L,%L,%L,%L)',current_setting('f.owner'),'17900000-0000-4000-8000-0000000000c2','enroll',current_setting('f.agent'),'MAC-C'),
  format('select atum_private.matrix_local_executor_begin_inner(%L,%L,%L,%L,%L)',current_setting('f.owner'),'17900000-0000-4000-8000-0000000000c2','enroll',current_setting('f.agent'),'MAC-C')),
  'local mode: a host-bound enrollment is 0168''s body');
select ok(pg_temp.same(format('select atum.matrix_local_executor_begin(%L,%L,%L,%L,%L)',current_setting('f.owner'),'17900000-0000-4000-8000-0000000000c3','enroll',current_setting('f.agent'),'bad device'),
  format('select atum_private.matrix_local_executor_begin_inner(%L,%L,%L,%L,%L)',current_setting('f.owner'),'17900000-0000-4000-8000-0000000000c3','enroll',current_setting('f.agent'),'bad device')),
  'local mode: an invalid host device fails exactly as before');
select is(atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',(select r->>'leaseToken' from fl),
  'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))),
  '{"held":false,"reason":"local_answering"}'::jsonb,'local mode: the cloud executor cannot renew or retake the lease (0214)');
select is(pg_temp.probe(format('select atum.matrix_executor_lease(%L,%L)',current_setting('f.owner'),
  jsonb_build_object('operation','acquire','executorId',current_setting('f.mac_a'),'protocol',2)))->'result'->>'held','true',
  'local mode: a Mac takes the lease the cloud cannot hold');

-- ── The switch refuses what it must ───────────────────────────────────────────────────
select throws_ok(format('select atum.matrix_agent_set_answering_mode(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.agent'),'hybrid','local'),
  'P0001','matrix_invalid','an unknown mode is invalid');
select is(pg_temp.probe(format('select atum.matrix_agent_set_answering_mode(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.agent'),'cloud','cloud')),
  '{"error":"PT409","message":"matrix_conflict","detail":"answering_conflict"}'::jsonb,'a stale expected mode is a conflict');
select throws_ok(format('select atum.matrix_agent_set_answering_mode(%L,%L,%L,%L)',current_setting('f.owner'),gen_random_uuid(),'cloud','local'),
  'P0001','matrix_not_found','an unknown agent is not found');
select set_config('f.other',atum.matrix_resolve_principal('https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Z')->>'principal',true);
select throws_ok(format('select atum.matrix_agent_set_answering_mode(%L,%L,%L,%L)',current_setting('f.other'),current_setting('f.agent'),'cloud','local'),
  'P0001','matrix_not_found','another person cannot name this agent');
create temporary table second_agent on commit drop as select atum.matrix_agent_create_begin(current_setting('f.owner')::uuid,'17900000-0000-4000-8000-0000000000d1','Second') r;
select set_config('f.second',(select atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,'17900000-0000-4000-8000-0000000000d1',
  'https://authority.test/','second-agent','@'||(r->>'username')||':authority.test')->'agent'->>'principal' from second_agent),true);
select is(pg_temp.probe(format('select atum.matrix_agent_set_answering_mode(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.second'),'cloud','local')),
  '{"error":"P0001","message":"matrix_denied","detail":"cloud_enrollment_required"}'::jsonb,'cloud needs an active, trusted cloud enrollment');
select is((select answering_mode from atum.matrix_agents where principal=current_setting('f.second')::uuid),'local','a refused switch changes nothing');
select ok((select e ? 'answeringChangedAt' and e->'answeringChangedAt'='null'::jsonb from jsonb_array_elements(atum.matrix_agents_projection(current_setting('f.owner')::uuid)) e
  where e->>'agentPrincipal'=current_setting('f.second')),'a never-switched agent has no change time');

-- ── Switch to cloud ──────────────────────────────────────────────────────────────────
create temporary table to_cloud on commit drop as
  select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'cloud','local') r;
select is((select r->>'mode' from to_cloud),'cloud','the agent now answers in the cloud');
select ok((select (r->>'changedAt')::bigint between floor(extract(epoch from clock_timestamp())*1000)-60000 and floor(extract(epoch from clock_timestamp())*1000) from to_cloud),
  'the switch reports when it changed');
select is((select r->'_revocations'->'executors' from to_cloud),jsonb_build_array(current_setting('f.mac_a'),current_setting('f.mac_b')),
  'both Macs'' MAS sessions are queued for revocation');
select is((select (r->'_revocations'->>'knownPending')::int from to_cloud),2,'the composition knows how many sessions remain');
select is((select count(*) from atum.matrix_executors where id in (current_setting('f.mac_a')::uuid,current_setting('f.mac_b')::uuid)
  and state='revoking' and expires_at is null),2::bigint,'every local executor of the agent stops at once');
select is((select state from atum.matrix_executors where id=current_setting('f.executor')::uuid),'active','the cloud executor is untouched');
select is((select count(*) from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),0::bigint,'the agent''s lease is released');
select is((select from_mode||'>'||to_mode||':'||revoked_executors from atum_private.matrix_answering_changes where agent=current_setting('f.agent')::uuid
  order by id desc limit 1),'local>cloud:2','the switch is audited without content');
select is((select atum.matrix_agents_projection(current_setting('f.owner')::uuid)->0->>'answering'),'cloud','the roster shows cloud answering');
select is((select (atum.matrix_agents_projection(current_setting('f.owner')::uuid)->0->>'answeringChangedAt')::bigint),(select (r->>'changedAt')::bigint from to_cloud),
  'the roster shows the change time');
select is((select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'cloud','local')->>'mode'),'cloud',
  'repeating the switch is an idempotent success');
select is((select count(*) from atum_private.matrix_answering_changes where agent=current_setting('f.agent')::uuid),3::bigint,
  'an idempotent repeat writes no audit row (the fixture''s two switches and this one)');

-- ── The fences, on a Mac that would otherwise be admitted ─────────────────────────────
-- A Mac whose revocation has not reached it yet still holds a live executor row.
update atum.matrix_executors set state='active',expires_at=clock_timestamp()+interval '20 minutes' where id=current_setting('f.mac_a')::uuid;
select is(pg_temp.probe(format('select atum_private.matrix_executor_lease_selected(%L,%L,false,null)',current_setting('f.owner'),
  jsonb_build_object('operation','acquire','executorId',current_setting('f.mac_a'),'protocol',2)))->'result'->>'held','true',
  'without the guard this Mac would take the free lease');
select is(atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object('operation','acquire','executorId',current_setting('f.mac_a'),'protocol',2)),
  '{"held":false,"reason":"not_eligible"}'::jsonb,'cloud mode: a local lease acquire is the existing refusal');
select is(atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object('operation','acquire','executorId',current_setting('f.mac_a'))),
  '{"held":false,"reason":"not_eligible"}'::jsonb,'cloud mode: a protocol-1 renewal is refused the same way');
select is((select count(*) from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),0::bigint,'a refused lease writes nothing');
select is(pg_temp.probe(format('select atum_private.matrix_invocation_selected(%L,%L,false)',current_setting('f.owner'),
  (select v from claim_inputs limit 1)))->'result'->>'state','claimed','without the guard this Mac would claim an interactive turn');
select is(pg_temp.probe(format('select atum.matrix_invocation(%L,%L)',current_setting('f.owner'),(select v from claim_inputs limit 1))),
  '{"error":"P0001","message":"matrix_denied","detail":"cloud_answering"}'::jsonb,'cloud mode: an interactive claim is refused');
select is(pg_temp.probe(format('select atum.matrix_invocation(%L,%L)',current_setting('f.owner'),
  jsonb_build_object('operation','claim','executorId',current_setting('f.mac_a'),'roomId','!local:test','eventId','$auto179','requestHash',repeat('d',64),
    'senderDevice','MAC-A','protocol',2,'admission','automatic','leaseToken',gen_random_uuid()))),
  '{"error":"P0001","message":"matrix_denied","detail":"cloud_answering"}'::jsonb,'cloud mode: an automatic claim is refused');
select is((select count(*) from atum.matrix_invocations where room='!local:test'),0::bigint,'a refused claim writes nothing');
select is(pg_temp.probe(format('select atum.matrix_executor_begin(%L,%L,%L)',current_setting('f.owner'),'17900000-0000-4000-8000-0000000000e1','enroll')),
  '{"error":"P0001","message":"matrix_denied","detail":"cloud_answering"}'::jsonb,'cloud mode: a default-agent enrollment is refused');
select is(pg_temp.probe(format('select atum.matrix_agent_executor_begin(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.agent'),current_setting('f.mac_a'),'enroll')),
  '{"error":"P0001","message":"matrix_denied","detail":"cloud_answering"}'::jsonb,'cloud mode: a named-agent rotation is refused');
select is(pg_temp.probe(format('select atum.matrix_local_executor_begin(%L,%L,%L,%L,%L)',current_setting('f.owner'),'17900000-0000-4000-8000-0000000000e2','enroll',current_setting('f.agent'),'MAC-E')),
  '{"error":"P0001","message":"matrix_denied","detail":"cloud_answering"}'::jsonb,'cloud mode: a host-bound enrollment is refused');
select is((select count(*) from atum.matrix_executors where id in ('17900000-0000-4000-8000-0000000000e1','17900000-0000-4000-8000-0000000000e2')),0::bigint,
  'a refused enrollment creates no executor');
select is(pg_temp.probe(format('select atum.matrix_agent_executor_begin(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.agent'),current_setting('f.mac_b'),'revoke'))->'result'->>'action',
  'revoke','cloud mode: revoking a Mac''s executor still proceeds');
select ok(pg_temp.same(format('select atum.matrix_executor_begin(%L,%L,%L)',current_setting('f.owner'),current_setting('f.mac_b'),'revoke'),
  format('select atum.matrix_participant_executor_begin(%L,%L,%L,null,null)',current_setting('f.owner'),current_setting('f.mac_b'),'revoke')),
  'cloud mode: a default-agent revocation is exactly the participant begin');
-- Another agent of the same person keeps answering locally.
select ok(pg_temp.probe(format('select atum.matrix_agent_executor_begin(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.second'),
  '17900000-0000-4000-8000-0000000000f1','enroll'))->'result'->>'action'='create','a local agent of the same person is not fenced');

-- ── The cloud path never passes a fence ───────────────────────────────────────────────
create temporary table cloud_term on commit drop as select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,
  'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))) r;
select is((select r->>'held' from cloud_term),'true','the cloud executor still takes the lease in cloud mode');
select is(atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','claim',
  'executorId',current_setting('f.executor'),'protocol',3,'admission','automatic','leaseToken',(select r->>'leaseToken' from cloud_term),
  'roomId','!cloud:test','eventId','$cloud179','requestHash',repeat('e',64),'senderDevice','PHONE'))->>'state','claimed',
  'the cloud executor still claims turns in cloud mode');

-- ── Back to local ────────────────────────────────────────────────────────────────────
select is(pg_temp.probe(format('select atum.matrix_agent_set_answering_mode(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.agent'),'local','local')),
  '{"error":"PT409","message":"matrix_conflict","detail":"answering_conflict"}'::jsonb,'switching back needs the current mode');
create temporary table to_local on commit drop as
  select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'local','cloud') r;
select is((select r->>'mode' from to_local),'local','the agent answers locally again');
select is((select count(*) from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),0::bigint,
  'switching back releases the cloud holder''s lease');
select is((select string_agg(from_mode||'>'||to_mode,',' order by id) from atum_private.matrix_answering_changes where agent=current_setting('f.agent')::uuid),
  'local>cloud,cloud>local,local>cloud,cloud>local','every switch is audited, the fixture''s included');
select is(atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object('operation','acquire','executorId',current_setting('f.mac_a'),'protocol',2))->>'held',
  'true','local mode: the live Mac takes the free lease through the unchanged inner function');
select is(atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,
  'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))),
  '{"held":false,"reason":"local_answering"}'::jsonb,'local mode: a fresh cloud acquire is refused (0214)');
select is((select executor from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),current_setting('f.mac_a')::uuid,
  'the refusal never touches the Mac''s lease');
select ok(not exists(select 1 from pg_proc where proname in ('matrix_executor_lease','matrix_invocation','matrix_executor_begin','matrix_agent_executor_begin','matrix_local_executor_begin')
  and pronamespace='atum'::regnamespace and lower(prosrc) like '%for share%'),'the guards resolve the agent without a row lock');
-- A suspended owner can no longer switch.
update atum.principals set state='suspended' where id=current_setting('f.owner')::uuid;
select throws_ok(format('select atum.matrix_agent_set_answering_mode(%L,%L,%L,%L)',current_setting('f.owner'),current_setting('f.agent'),'cloud','local'),
  'P0001','matrix_denied','a suspended owner cannot switch');
select * from finish();
rollback;
