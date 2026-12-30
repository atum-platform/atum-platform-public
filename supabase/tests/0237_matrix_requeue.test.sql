begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- 0237: a dispatched Mac invocation can be queued again, once per fence, at most twice, by the
-- executor that holds the spent fence, with no lease, and never touching money or other routes.
select set_config('test.owner',(atum.matrix_resolve_principal('https://requeue.example','owner')->>'principal'),true);
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://requeue.example','agent-owner','@agent:requeue.example')::text,true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,expires_at,kind) values
  ('23700000-0000-4000-8000-00000000000a',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
   'REQ-A',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour','local'),
  ('23700000-0000-4000-8000-00000000000b',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
   'REQ-B',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour','local'),
  ('23700000-0000-4000-8000-00000000000c',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
   'REQ-CLOUD',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour','cloud');

-- This suite owns the legacy Mac requeue path and directly toggles the old
-- answering-mode fence. Keep 0361's automatic policy writer outside its
-- synthetic compatibility transaction.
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
      using current_setting('test.owner')::uuid,current_setting('test.agent')::uuid;
  end if;
end $$;

-- One call to the public route, as the Shell makes it.
create function pg_temp.inv(op text,ev text,ex text,fence text default null,extra jsonb default '{}') returns jsonb
language sql as $$
  select atum.matrix_invocation(current_setting('test.owner')::uuid,
    jsonb_strip_nulls(jsonb_build_object('operation',op,'roomId','!requeue:example','eventId',ev,'requestHash',repeat('c',64),
      'senderDevice','OWNER-PHONE','executorId',ex,'invocationId',fence)||extra));
$$;
create function pg_temp.row(ev text) returns atum.matrix_invocations language sql as $$
  select i from atum.matrix_invocations i where room='!requeue:example' and event=ev and agent=current_setting('test.agent')::uuid;
$$;

-- ── The ordinary flow is unchanged and carries no resume ─────────────────────────────────────
create temporary table c1 on commit drop as select pg_temp.inv('claim','$one','23700000-0000-4000-8000-00000000000a') r;
select set_config('test.f1',(select r->>'invocationId' from c1),true);
select ok(not (select r ? 'resume' from c1),'a first claim has no resume');
select is(pg_temp.inv('dispatch','$one','23700000-0000-4000-8000-00000000000a',current_setting('test.f1'))->>'state','dispatched',
  'dispatch is unchanged');
select ok(not (atum.matrix_agent_invocation_result(current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
  '!requeue:example','$one',repeat('c',64)) ? 'resume'),'recover of a never-requeued row has no resume');
select is((select requeues from atum.matrix_invocations where event='$one'),0::smallint,'no requeue is counted yet');

-- ── Refusals before anything moves ───────────────────────────────────────────────────────────
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,gen_random_uuid()::text),'P0001','matrix_denied','a wrong fence cannot requeue');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000b',%L,
  '{"effect":"none","tools":[]}')$$,current_setting('test.f1')),'P0001','matrix_denied',
  'another executor of the same agent cannot requeue a fence it does not hold');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,'{"tools":[]}')$$,
  current_setting('test.f1')),'P0001','matrix_invalid','effect is required');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,'{"effect":"none"}')$$,
  current_setting('test.f1')),'P0001','matrix_invalid','tools are required');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"some","tools":[]}')$$,current_setting('test.f1')),'P0001','matrix_invalid','effect is a closed set');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":"terminal"}')$$,current_setting('test.f1')),'P0001','matrix_invalid','tools is an array');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  jsonb_build_object('effect','none','tools',(select jsonb_agg('t'||g) from generate_series(1,13) g)))$$,current_setting('test.f1')),
  'P0001','matrix_invalid','at most 12 tools');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":["rm -rf /"]}')$$,current_setting('test.f1')),'P0001','matrix_invalid','a tool name is a name, not text');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[1]}')$$,current_setting('test.f1')),'P0001','matrix_invalid','a tool name is a string');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  jsonb_build_object('effect','none','tools',jsonb_build_array(repeat('x',65))))$$,current_setting('test.f1')),
  'P0001','matrix_invalid','a tool name is at most 64 characters');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[],"text":"hi"}')$$,current_setting('test.f1')),'P0001','matrix_invalid','no other key is accepted');
select throws_ok(format($$select pg_temp.inv('complete','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,current_setting('test.f1')),'P0001','matrix_invalid','effect and tools belong to requeue alone');
select is((pg_temp.row('$one')).state,'dispatched','none of the refusals moved the row');

-- ── A good requeue: dispatched -> claimed, new fence, resume ─────────────────────────────────
create temporary table q1 on commit drop as select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',
  current_setting('test.f1'),'{"effect":"side_effect_possible","tools":["terminal","write_file"]}') r;
select set_config('test.f2',(select r->>'invocationId' from q1),true);
select is((select r->>'state' from q1),'claimed','the row is claimed again');
select isnt(current_setting('test.f2'),current_setting('test.f1'),'under a new fence');
select is((select r->'resume' from q1),'{"attempt":1,"effect":"side_effect_possible","tools":["terminal","write_file"]}'::jsonb,
  'the response carries the resume facts');
select ok((select (r->>'expiresAt')::bigint<=floor(extract(epoch from clock_timestamp())*1000) from q1),'the claim is already lapsed');
select ok((pg_temp.row('$one')).requeues=1 and (pg_temp.row('$one')).admission is null and (pg_temp.row('$one')).lease_token is null,
  'one requeue counted, admission and lease token cleared');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,current_setting('test.f1')),'P0001','matrix_denied','the spent fence cannot requeue again');
select throws_ok(format($$select pg_temp.inv('dispatch','$one','23700000-0000-4000-8000-00000000000a',%L)$$,current_setting('test.f1')),
  'P0001','matrix_denied','the spent fence cannot dispatch');
select throws_ok(format($$select pg_temp.inv('complete','$one','23700000-0000-4000-8000-00000000000a',%L)$$,current_setting('test.f1')),
  'P0001','matrix_denied','the spent fence cannot complete');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,current_setting('test.f2')),'P0001','matrix_denied','a claimed (not dispatched) row cannot be requeued');
select is(((atum.matrix_agent_invocation_result(current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
  '!requeue:example','$one',repeat('c',64)))->'resume'->>'attempt'),'1','recover returns resume while it waits');

-- ── Another executor takes it; resume rides the claim and recover ───────────────────────────
create temporary table c2 on commit drop as select pg_temp.inv('claim','$one','23700000-0000-4000-8000-00000000000b') r;
select set_config('test.f3',(select r->>'invocationId' from c2),true);
select is((select r->>'state' from c2),'claimed','another executor claims the lapsed claim');
select is((select r->'resume'->>'effect' from c2),'side_effect_possible','the claim returns the resume effect');
select is((select r->'resume'->'tools' from c2),'["terminal","write_file"]'::jsonb,'and the tools');
select is((pg_temp.row('$one')).executor::text,'23700000-0000-4000-8000-00000000000b','the row now belongs to the new executor');
select is(pg_temp.inv('dispatch','$one','23700000-0000-4000-8000-00000000000b',current_setting('test.f3'))->'resume'->>'attempt','1',
  'dispatch keeps reporting it');
select is(((atum.matrix_agent_invocation_result(current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
  '!requeue:example','$one',repeat('c',64)))->'resume'->>'attempt'),'1','recover returns resume once dispatched again');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,current_setting('test.f3')),'P0001','matrix_denied','the former executor cannot requeue the new run');

-- ── The cap: two requeues, never a third ───────────────────────────────────────────────────
create temporary table q2 on commit drop as select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000b',
  current_setting('test.f3'),'{"effect":"read_only","tools":["read_file"]}') r;
select is((select r->'resume'->>'attempt' from q2),'2','the second requeue is attempt 2');
select is((select r->'resume'->'tools' from q2),'["read_file"]'::jsonb,'the facts are the latest run''s');
create temporary table c3 on commit drop as select pg_temp.inv('claim','$one','23700000-0000-4000-8000-00000000000a') r;
select is((select r->>'state' from c3),'claimed','claimed again by the first executor');
select is(pg_temp.inv('dispatch','$one','23700000-0000-4000-8000-00000000000a',(select r->>'invocationId' from c3))->>'state','dispatched',
  'dispatched a third time');
select throws_ok(format($$select pg_temp.inv('requeue','$one','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,(pg_temp.row('$one')).fence::text),'P0001','matrix_denied','a third requeue is refused');
select is((pg_temp.row('$one')).requeues,2::smallint,'the cap holds at two');

-- ── Nothing past dispatch can be requeued ──────────────────────────────────────────────────
create temporary table d on commit drop as select pg_temp.inv('claim','$done','23700000-0000-4000-8000-00000000000a') r;
select pg_temp.inv('dispatch','$done','23700000-0000-4000-8000-00000000000a',(select r->>'invocationId' from d));
select pg_temp.inv('complete','$done','23700000-0000-4000-8000-00000000000a',(select r->>'invocationId' from d));
select throws_ok(format($$select pg_temp.inv('requeue','$done','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,(select r->>'invocationId' from d)),'P0001','matrix_denied','a completed row cannot be requeued');
select pg_temp.inv('published','$done','23700000-0000-4000-8000-00000000000a',(select r->>'invocationId' from d),
  '{"publishedEvent":"$answer"}');
select throws_ok(format($$select pg_temp.inv('requeue','$done','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,(select r->>'invocationId' from d)),'P0001','matrix_denied','a published row cannot be requeued');
select is((pg_temp.row('$done')).state,'completed','and it stays completed');

-- ── Needs no lease; clears the automatic admission ──────────────────────────────────────────
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,admission,lease_token)
  values('!requeue:example','$auto',current_setting('test.agent')::uuid,current_setting('test.owner')::uuid,
    '23700000-0000-4000-8000-00000000000a',repeat('c',64),'OWNER-PHONE','REQ-A',gen_random_uuid(),'dispatched',
    clock_timestamp()+interval '10 minutes','automatic',gen_random_uuid());
select is((select count(*) from atum_private.matrix_executor_leases where agent=current_setting('test.agent')::uuid),0::bigint,
  'no executor lease is held at all');
create temporary table q3 on commit drop as select pg_temp.inv('requeue','$auto','23700000-0000-4000-8000-00000000000a',
  (pg_temp.row('$auto')).fence::text,'{"effect":"none","tools":[],"protocol":2,"admission":"automatic"}') r;
select is((select r->>'state' from q3),'claimed','a requeue needs no lease and no lease token');
select ok((pg_temp.row('$auto')).admission is null and (pg_temp.row('$auto')).lease_token is null,
  'the automatic admission and its lease token are reset');
select is(pg_temp.inv('claim','$auto','23700000-0000-4000-8000-00000000000b',null,
  '{"protocol":2,"admission":"interactive"}')->>'state','claimed','the next claim may use any admission');
select is((pg_temp.row('$auto')).admission,'interactive','and records its own');

-- ── Money and other routes are never touched ───────────────────────────────────────────────
create temporary table money_before on commit drop as
  select (select count(*) from atum_private.cloud_model_grants) grants,
         (select count(*) from atum.cloud_admission_reservations) reservations;
select is((select count(*) from atum_private.cloud_model_grants g where g.invocation in (select fence from atum.matrix_invocations where event in ('$one','$done','$auto'))),0::bigint,
  'a Mac invocation holds no cloud model grant');
select is((select count(*) from atum.cloud_admission_reservations r where r.subject->>'eventId' in ('$one','$done','$auto')),0::bigint,
  'and no cloud reservation');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at)
  values('!requeue:example','$cloud',current_setting('test.agent')::uuid,current_setting('test.owner')::uuid,
    '23700000-0000-4000-8000-00000000000c',repeat('c',64),'OWNER-PHONE','REQ-CLOUD',gen_random_uuid(),'dispatched',clock_timestamp()+interval '10 minutes');
select throws_ok(format($$select pg_temp.inv('requeue','$cloud','23700000-0000-4000-8000-00000000000c',%L,
  '{"effect":"none","tools":[]}')$$,(pg_temp.row('$cloud')).fence::text),'P0001','matrix_denied','a cloud executor''s invocation is refused');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,
  group_mode,group_origin,group_depth)
  values('!requeue:example','$group',current_setting('test.agent')::uuid,current_setting('test.owner')::uuid,
    '23700000-0000-4000-8000-00000000000a',repeat('c',64),'OWNER-PHONE','REQ-A',gen_random_uuid(),'dispatched',clock_timestamp()+interval '10 minutes',
    'shared','$group',0);
select throws_ok(format($$select pg_temp.inv('requeue','$group','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,(pg_temp.row('$group')).fence::text),'P0001','matrix_denied','a group turn is refused');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,
  task_id,task_origin,task_binding,task_expires_at)
  values('!requeue:example','$task',current_setting('test.agent')::uuid,current_setting('test.owner')::uuid,
    '23700000-0000-4000-8000-00000000000a',repeat('c',64),'OWNER-PHONE','REQ-A',gen_random_uuid(),'dispatched',clock_timestamp()+interval '10 minutes',
    gen_random_uuid(),current_setting('test.owner')::uuid,'{}',clock_timestamp()+interval '1 hour');
select throws_ok(format($$select pg_temp.inv('requeue','$task','23700000-0000-4000-8000-00000000000a',%L,
  '{"effect":"none","tools":[]}')$$,(pg_temp.row('$task')).fence::text),'P0001','matrix_denied','a named-agent task is refused');
select throws_ok(format($$select atum.matrix_participant_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','requeue','roomId','!requeue:example','eventId','$one','requestHash',repeat('c',64),
    'senderDevice','OWNER-PHONE','executorId','23700000-0000-4000-8000-00000000000a','invocationId',%L,'effect','none','tools','[]'::jsonb),
  gen_random_uuid(),gen_random_uuid())$$,gen_random_uuid()::text),'P0001','matrix_denied','an app proxy cannot requeue');
select ok((select grants from money_before)=(select count(*) from atum_private.cloud_model_grants)
  and (select reservations from money_before)=(select count(*) from atum.cloud_admission_reservations),
  'no grant or reservation was created or removed by any requeue');

-- ── The cloud fence still denies every operation, requeue included ──────────────────────────
update atum.matrix_agents set answering_mode='cloud' where principal=current_setting('test.agent')::uuid;
select throws_ok(format($$select pg_temp.inv('requeue','$auto','23700000-0000-4000-8000-00000000000b',%L,
  '{"effect":"none","tools":[]}')$$,gen_random_uuid()::text),'P0001','matrix_denied','an agent that answers in the cloud is fenced');
update atum.matrix_agents set answering_mode='local' where principal=current_setting('test.agent')::uuid;

-- ── The Shell calls the participant function as service_role ─────────────────────────────────
-- atum.matrix_invocation is SECURITY DEFINER, but atum.matrix_participant_invocation is SECURITY INVOKER and is
-- granted to service_role: called directly, every table, column and helper it touches must be granted to that
-- role (0235 shipped without one helper's grant, which only CI's integration suite caught). A missing grant passes
-- as the test owner, so run claim, requeue, re-claim and recover under the role, capture the results with \gset and
-- assert them after reset role.
create function pg_temp.part(op text,ev text,ex text,fence text default null,extra jsonb default '{}') returns jsonb
language sql as $$
  select atum.matrix_participant_invocation(current_setting('test.owner')::uuid,
    jsonb_strip_nulls(jsonb_build_object('operation',op,'roomId','!requeue:example','eventId',ev,'requestHash',repeat('c',64),
      'senderDevice','OWNER-PHONE','executorId',ex,'invocationId',fence)||extra),null,null);
$$;
create temporary table svc_c on commit drop as select pg_temp.inv('claim','$svc','23700000-0000-4000-8000-00000000000a') r;
select set_config('test.svc_f1',(select r->>'invocationId' from svc_c),true);
select pg_temp.inv('dispatch','$svc','23700000-0000-4000-8000-00000000000a',current_setting('test.svc_f1'));
set local role service_role;
select pg_temp.part('requeue','$svc','23700000-0000-4000-8000-00000000000a',current_setting('test.svc_f1'),
  '{"effect":"read_only","tools":["read_file"]}') as svc_requeue \gset
select pg_temp.part('claim','$svc','23700000-0000-4000-8000-00000000000b') as svc_claim \gset
select (atum.matrix_agent_invocation_result(current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
  '!requeue:example','$svc',repeat('c',64)))->'resume'->>'attempt' as svc_recover_attempt \gset
reset role;
select is((:'svc_requeue'::jsonb)->>'state','claimed','service_role can requeue (every table and helper it touches is granted)');
select is((:'svc_requeue'::jsonb)->'resume','{"attempt":1,"effect":"read_only","tools":["read_file"]}'::jsonb,
  'and the resume facts come back to service_role');
select isnt((:'svc_requeue'::jsonb)->>'invocationId',current_setting('test.svc_f1'),'under a new fence');
select is((:'svc_claim'::jsonb)->'resume'->>'effect','read_only','service_role can claim the requeued row and sees the resume facts');
select is(:'svc_recover_attempt'::text,'1','service_role can recover it');
select is((pg_temp.row('$svc')).executor::text,'23700000-0000-4000-8000-00000000000b','the row now belongs to the claiming executor');

-- ── Shape and privileges ───────────────────────────────────────────────────────────────────
select throws_ok($$update atum.matrix_invocations set requeues=101 where event='$one'$$,'23514',null,
  'the shared table caps the widened cloud wire attempt at one hundred (the Mac route still caps at two above)');
select throws_ok($$update atum.matrix_invocations set requeues=1,resume_effect=null where event='$auto'$$,'23514',null,
  'a requeued row always names its effect');
select ok(has_function_privilege('service_role','atum.matrix_invocation(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_invocation(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_invocation(uuid,jsonb)','EXECUTE'),'the route stays service-only');
select ok(has_function_privilege('service_role','atum_private.matrix_invocation_result(uuid,text,text,text,uuid,uuid)','EXECUTE')
  and not has_function_privilege('anon','atum_private.matrix_invocation_result(uuid,text,text,text,uuid,uuid)','EXECUTE'),
  'recovery keeps its grants');
select is((select count(*) from pg_proc p where p.oid in ('atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)'::regprocedure,
  'atum_private.matrix_invocation_result(uuid,text,text,text,uuid,uuid)'::regprocedure)
  and not exists(select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=%pg_temp')),0::bigint,
  'both replaced functions still search pg_temp last');
select * from finish();
rollback;
