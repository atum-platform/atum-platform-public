-- 0222 authenticated named-agent task execution.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.invoke(input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_operation(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
    current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'),'protocol',3) || input
  )
$$;

-- Free the fixture's only concurrent slot before dispatching the named-agent task.
select is(pg_temp.invoke(jsonb_build_object(
  'operation','complete','roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
  'senderDevice','OWNER','admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'invocationId',current_setting('f.invocation'),'outcome','answered',
  'usage',jsonb_build_object('computeSeconds',0)))->>'outcome','answered',
  'the fixture turn settles before the agent task');

-- The task binding names real canonical identities: owner, origin, target, and current Main.
select atum.matrix_human_user_record(current_setting('f.owner')::uuid,
  'https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Y','@owner:authority.test');
create temporary table task_origin_begin as select atum.matrix_agent_create_begin(
  current_setting('f.owner')::uuid,'12000000-0000-4000-8000-000000000001','Task Origin') r;
create temporary table task_origin as select atum.matrix_agent_create_finish(
  current_setting('f.owner')::uuid,'12000000-0000-4000-8000-000000000001',
  'https://authority.test/','task-origin','@'||(r->>'username')||':authority.test') r
  from task_origin_begin;
select set_config('t.origin',(select r->'agent'->>'principal' from task_origin),true);
select set_config('t.origin_user',(select r->'agent'->>'matrixUser' from task_origin),true);

create temporary table task_binding as
with clock as (
  select floor(extract(epoch from clock_timestamp())*1000)::bigint created_at
)
select jsonb_build_object(
  'v',1,
  'task_id','12000000-0000-4000-8000-000000000002',
  'owner','@owner:authority.test',
  'origin_principal',current_setting('t.origin'),
  'origin_user',current_setting('t.origin_user'),
  'target_principal',current_setting('f.agent'),
  'target_user','@file-agent:authority.test',
  'main_principal',current_setting('f.agent'),
  'main_user','@file-agent:authority.test',
  'created_at',created_at,
  'expires_at',created_at+120000
) binding from clock;

-- A caller cannot forge a historical Main participant, and a failed first claim leaves no ledger row.
select throws_ok($$select pg_temp.invoke(jsonb_build_object(
  'operation','claim','roomId','!forged-task:test','eventId','$forged-task',
  'requestHash',repeat('b',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'task',(select binding || jsonb_build_object(
    'task_id','12000000-0000-4000-8000-000000000003',
    'main_principal','12000000-0000-4000-8000-000000000099','main_user','@forged:authority.test') from task_binding)
))$$,'P0001','matrix_denied','the first claim requires Main to be a real active owned agent');
select is((select count(*)::int from atum.matrix_invocations where room='!forged-task:test'),0,
  'a forged Main claim writes no invocation');
select throws_ok($$select pg_temp.invoke(jsonb_build_object(
  'operation','claim','roomId','!forged-sender:test','eventId','$forged-sender',
  'requestHash',repeat('b',64),'senderDevice','OWNER',
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'task',(select binding || jsonb_build_object('task_id','12000000-0000-4000-8000-000000000004') from task_binding)
))$$,'P0001','matrix_denied','the task sender is bound to its authenticated origin agent');

-- Reassigning Main invalidates the stale coordinator binding. The owner-signed Matrix
-- coordinator state must move the room to the new canonical Main before first claim.
update atum.assistants set is_default=false,display_name='Former Main'
  where principal=current_setting('f.agent')::uuid;
update atum.assistants set is_default=true where principal=current_setting('t.origin')::uuid;

select throws_ok($$select pg_temp.invoke(jsonb_build_object(
  'operation','claim','roomId','!stale-main-task:test','eventId','$stale-main-task',
  'requestHash',repeat('b',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'task',(select binding || jsonb_build_object('task_id','12000000-0000-4000-8000-000000000005') from task_binding)
))$$,'P0001','matrix_denied','a first claim cannot retain the demoted Main');

update task_binding set binding=binding||jsonb_build_object(
  'main_principal',current_setting('t.origin'),'main_user',current_setting('t.origin_user'));

create temporary table task_claim as select pg_temp.invoke(jsonb_build_object(
  'operation','claim','roomId','!agent-task:test','eventId','$agent-task-start',
  'requestHash',repeat('b',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'task',(select binding from task_binding)
)) r;
select set_config('t.invocation',(select r->>'invocationId' from task_claim),true);
select is((select r->>'state' from task_claim),'claimed','the target claims after the owner moves coordination to current Main');
select is((select r->>'capability' from task_claim),'agent-task','the task path is explicit at the authority boundary');
select is((select r->'task' from task_claim),(select binding from task_binding),
  'the effective task binding round-trips exactly');
select is((select task_origin::text from atum.matrix_invocations where fence=current_setting('t.invocation')::uuid),
  current_setting('t.origin'),'the invocation ledger records the authenticated origin agent');
select is((select task_binding from atum.matrix_invocations where fence=current_setting('t.invocation')::uuid),
  (select binding from task_binding),'the invocation ledger records the exact room binding');

-- A later Main reassignment changes coordination authority, not the task's durable identity.
-- Recovery must prove the new current Main while preserving the original binding for audit.
update atum.assistants set is_default=false where principal=current_setting('t.origin')::uuid;
update atum.assistants set is_default=true where principal=current_setting('f.agent')::uuid;
update task_binding set binding=binding||jsonb_build_object(
  'main_principal',current_setting('f.agent'),'main_user','@file-agent:authority.test');

create temporary table task_reclaim as select pg_temp.invoke(jsonb_build_object(
  'operation','claim','roomId','!agent-task:test','eventId','$agent-task-start',
  'requestHash',repeat('b',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'task',(select binding from task_binding)
)) r;
select is((select r->>'state' from task_reclaim),'claimed',
  'an existing task is recoverable after Main reassignment');
select is((select r->'task' from task_reclaim),(select binding from task_binding),
  'recovery returns the live coordinator binding to the target');
select is((select task_binding->>'main_principal' from atum.matrix_invocations
  where fence=current_setting('t.invocation')::uuid),current_setting('t.origin'),
  'the ledger preserves the Main binding that authorized the original claim');

-- One task id is one durable invocation; it cannot be replayed into another room.
select throws_ok($$select pg_temp.invoke(jsonb_build_object(
  'operation','claim','roomId','!agent-task-replay:test','eventId','$agent-task-replay',
  'requestHash',repeat('c',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'task',(select binding from task_binding)
))$$,'P0001','matrix_denied','a task id cannot be rebound to another Matrix event');

create temporary table task_dispatch as select pg_temp.invoke(jsonb_build_object(
  'operation','dispatch','roomId','!agent-task:test','eventId','$agent-task-start',
  'requestHash',repeat('b',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'invocationId',current_setting('t.invocation'),'task',(select binding from task_binding)
)) r;
select is((select r->>'state' from task_dispatch),'dispatched','the task dispatches through the normal target ledger');
select is((select r->>'capability' from task_dispatch),'agent-task','dispatch does not masquerade as an owner turn');
select is((select (r->>'expiresAt')::bigint from task_dispatch),
  (select (binding->>'expires_at')::bigint from task_binding),'the task deadline caps the invocation');
select is((select floor(extract(epoch from expires_at)*1000)::bigint from atum_private.cloud_model_grants
  where invocation=current_setting('t.invocation')::uuid),
  (select (binding->>'expires_at')::bigint from task_binding),'the target-owned model grant has the same task deadline');
select is((select subject from atum.cloud_admission_reservations where id=
  (select (r->'budget'->>'reservationId')::uuid from task_dispatch)),
  '{"kind":"agent-task","taskId":"12000000-0000-4000-8000-000000000002"}'::jsonb,
  'billing reserves one explicit agent-task subject');
select is((select count(*)::int from atum_private.cloud_model_grants
  where invocation=current_setting('t.invocation')::uuid),1,'one task dispatch creates one target-owned grant');

-- Expire the dispatched binding and ledger at one controlled millisecond. A task may
-- still settle and publish its already-authorized result, but this timestamp must
-- reject any fresh claim or dispatch below.
with expired as (
  select floor(extract(epoch from clock_timestamp()-interval '1 second')*1000)::bigint expires_ms
)
update atum.matrix_invocations i set
  task_expires_at=to_timestamp(expired.expires_ms/1000.0),
  expires_at=to_timestamp(expired.expires_ms/1000.0),
  task_binding=jsonb_set(
    jsonb_set(i.task_binding,'{created_at}',to_jsonb(expired.expires_ms-120000)),
    '{expires_at}',to_jsonb(expired.expires_ms)
  )
from expired where i.fence=current_setting('t.invocation')::uuid;

-- Agent Home does not repeat the Matrix task envelope on commit. The platform recovers it
-- only from this exact owner/agent/room/event/invocation fence and still reports agent-task.
create temporary table task_complete as select pg_temp.invoke(jsonb_build_object(
  'operation','complete','roomId','!agent-task:test','eventId','$agent-task-start',
  'requestHash',repeat('b',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'invocationId',current_setting('t.invocation'),'outcome','answered',
  'usage',jsonb_build_object('computeSeconds',1)
)) r;
select is((select r->>'outcome' from task_complete),'answered','expired dispatched task completion succeeds without duplicating its envelope');
select is((select r->>'capability' from task_complete),'agent-task','inferred completion retains task semantics');
select is((select state from atum.cloud_admission_reservations where id=
  (select (r->'budget'->>'reservationId')::uuid from task_dispatch)),'settled',
  'task completion settles its finite reservation');
select is((select state from atum.matrix_invocations where fence=current_setting('t.invocation')::uuid),
  'completed','the ordinary invocation ledger reaches terminal completion');

create temporary table task_published as select pg_temp.invoke(jsonb_build_object(
  'operation','published','roomId','!agent-task:test','eventId','$agent-task-start',
  'requestHash',repeat('b',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'invocationId',current_setting('t.invocation'),'publishedEvent','$agent-task-reply'
)) r;
select is((select r->>'publishedEvent' from task_published),'$agent-task-reply',
  'expired dispatched task publication recovers the durable task binding');

create temporary table expired_task_binding as
with clock as (
  select floor(extract(epoch from clock_timestamp())*1000)::bigint now_ms
)
select binding||jsonb_build_object(
  'task_id','12000000-0000-4000-8000-000000000006',
  'created_at',now_ms-120000,
  'expires_at',now_ms-60000
) binding from task_binding cross join clock;

select throws_ok($$select pg_temp.invoke(jsonb_build_object(
  'operation','claim','roomId','!expired-task:test','eventId','$expired-task-start',
  'requestHash',repeat('d',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'task',(select binding from expired_task_binding)
))$$,'P0001','matrix_denied','a fresh claim rejects an expired task binding');
select throws_ok($$select pg_temp.invoke(jsonb_build_object(
  'operation','dispatch','roomId','!expired-task:test','eventId','$expired-task-start',
  'requestHash',repeat('d',64),'senderDevice','agent:'||current_setting('t.origin'),
  'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'invocationId','12000000-0000-4000-8000-000000000007',
  'task',(select binding from expired_task_binding)
))$$,'P0001','matrix_denied','a fresh dispatch rejects an expired task binding');
select is((select count(*)::int from atum.matrix_invocations where room='!expired-task:test'),0,
  'expired fresh task attempts create no invocation');

select ok(not has_function_privilege('service_role',
  'atum_private.matrix_agent_task_invocation(uuid,jsonb,boolean)','EXECUTE'),
  'the task helper remains private');

select * from finish();
rollback;
