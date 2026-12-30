begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(40);
\ir ../../scripts/cloud-file-test-fixture.sql

-- Presence/cursor behavior uses 0179's legacy local/cloud switch as setup.
-- Keep 0361's automatic policy writer outside this compatibility transaction;
-- rollback restores the four triggers after the suite.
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

create function pg_temp.acquire(p_token text default null,p_revision text default '64d4840438') returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_strip_nulls(jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',p_token,
    'readiness',jsonb_build_object('runtimeRevision',p_revision,
      'capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))))
$$;
create function pg_temp.release(p_token text,p_reason text default null) returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_strip_nulls(jsonb_build_object(
    'operation','release','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',p_token,'reason',p_reason)))
$$;
create function pg_temp.cursors(p_input jsonb,p_digest text default repeat('c',64),p_executor uuid default null) returns jsonb language sql as $$
  select atum.cloud_controller_room_cursors('16100000-0000-4000-8000-000000000001',p_digest,
    coalesce(p_executor,current_setting('f.executor')::uuid),p_input)
$$;

select ok((select relrowsecurity and not relforcerowsecurity from pg_class where oid='atum_private.cloud_presence'::regclass)
    and (select relrowsecurity and not relforcerowsecurity from pg_class where oid='atum_private.cloud_room_cursors'::regclass),
  'presence and cursors use the private-table RLS pattern without owner-forcing empty policies');
select ok(has_function_privilege('service_role','atum.agent_service_status(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.agent_service_status(uuid,uuid)','EXECUTE')
    and not has_function_privilege('anon','atum.cloud_controller_room_cursors(uuid,text,uuid,jsonb)','EXECUTE'),
  'only the service composition executes either new public function');
select is((select md5(prosrc) from pg_proc where oid='atum_private.cloud_controller_lease_inner(uuid,jsonb)'::regprocedure),
  case when to_regprocedure('atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)') is null then 'a0a7ced681929f6ba7126f91ea8c7225' else '0bb3b486f92ab132726d8377ab7a64f1' end,
  'the lease wrapper preserves 0214 byte for byte behind its inner function (0235 changes only its executor-state test)');
select is((select outcome from atum_private.cloud_presence where agent=current_setting('f.agent')::uuid),'granted',
  'the fixture acquire records a granted cloud presence');
select is((select owner from atum_private.cloud_presence where agent=current_setting('f.agent')::uuid),current_setting('f.owner')::uuid,
  'presence is bound to the agent owner');

create temporary table working on commit drop as
  select atum.agent_service_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) r;
select is((select r->>'state' from working),'working','a recent counted acquire reports working');
select ok((select r->>'profile'='atum.agent-service-status/1' and r->>'agentPrincipal'=current_setting('f.agent')
    and jsonb_typeof(r->'asOf')='number' and jsonb_typeof(r->'presentSince')='number'
    and not (r ? 'serverDownSince') and not (r ? 'reason') from working),
  'the working status has the closed owner response shape');

update atum_private.cloud_presence set seen_at=clock_timestamp()-interval '151 seconds'
  where agent=current_setting('f.agent')::uuid;
create temporary table down on commit drop as
  select atum.agent_service_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) r;
select is((select r->>'state' from down),'server_down','silence beyond the 150-second grace reports server down');
select ok((select jsonb_typeof(r->'serverDownSince')='number' and (r->>'serverDownSince')::bigint<=(r->>'asOf')::bigint
    and not (r ? 'reason') from down),'server down names the deadline that elapsed');

create temporary table renewed on commit drop as select pg_temp.acquire((select r->>'leaseToken' from fl)) r;
select is((select outcome from atum_private.cloud_presence where agent=current_setting('f.agent')::uuid),'granted',
  'the next counted renewal starts a fresh presence episode');
select ok((select seen_at=present_since from atum_private.cloud_presence where agent=current_setting('f.agent')::uuid),
  'a call after a gap longer than the grace resets present_since');
select is(pg_temp.acquire((select r->>'leaseToken' from renewed),'74d4840438')->>'reason','upgrade_required',
  'a valid but inactive runtime is explicitly refused');
select is((select outcome||':'||reason from atum_private.cloud_presence where agent=current_setting('f.agent')::uuid),
  'refused:upgrade_required','upgrade refusal is counted with its closed reason');
select is(atum.agent_service_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'state','refused',
  'the owner status reports a recent explicit refusal');
select is(atum.agent_service_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'reason','upgrade_required',
  'the owner status preserves the explicit refusal reason');

create temporary table before_plain on commit drop as
  select seen_at,outcome,reason from atum_private.cloud_presence where agent=current_setting('f.agent')::uuid;
select is(pg_temp.release((select r->>'leaseToken' from renewed)),'{"held":false}'::jsonb,
  'an undeclared release keeps the lease response unchanged');
select ok((select (p.seen_at,p.outcome,p.reason) is not distinct from (b.seen_at,b.outcome,b.reason)
    from atum_private.cloud_presence p cross join before_plain b where p.agent=current_setting('f.agent')::uuid),
  'an undeclared release counts as silence and does not move presence');
create temporary table fresh on commit drop as select pg_temp.acquire() r;
create temporary table before_stale_release on commit drop as
  select seen_at,outcome,reason from atum_private.cloud_presence where agent=current_setting('f.agent')::uuid;
select is(pg_temp.release(gen_random_uuid()::text,'deploy'),'{"held":false}'::jsonb,
  'a stale declared release keeps the frozen lease response');
select ok((select (p.seen_at,p.outcome,p.reason) is not distinct from (b.seen_at,b.outcome,b.reason)
    from atum_private.cloud_presence p cross join before_stale_release b where p.agent=current_setting('f.agent')::uuid)
    and exists(select 1 from atum_private.matrix_executor_leases l where l.agent=current_setting('f.agent')::uuid
      and l.token=(select (r->>'leaseToken')::uuid from fresh)),
  'a stale declared release neither extends presence nor withdraws the current term');
select is(pg_temp.release((select r->>'leaseToken' from fresh),'deploy'),'{"held":false}'::jsonb,
  'a declared release keeps the frozen lease response');
select is((select outcome||':'||reason from atum_private.cloud_presence where agent=current_setting('f.agent')::uuid),
  'released:deploy','a declared deploy release records the ten-minute class');
select throws_ok(format('select pg_temp.release(%L,%L)',(select r->>'leaseToken' from fresh),'other'),
  'P0001','matrix_invalid','only deploy and migration are declared release reasons');
select throws_ok(format('select atum.cloud_controller_lease(%L,%L)',
    '16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','release','executorId',current_setting('f.executor'),
      'protocol',3,'leaseToken',(select r->>'leaseToken' from fresh),'reason',null)),
  'P0001','matrix_invalid','a present release reason must be a closed string, never JSON null');
update atum_private.cloud_presence set seen_at=clock_timestamp()-interval '9 minutes 59 seconds'
  where agent=current_setting('f.agent')::uuid;
select is(atum.agent_service_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'state','working',
  'a declared graceful release remains within its ten-minute service grace');
update atum_private.cloud_presence set seen_at=clock_timestamp()-interval '10 minutes 1 second'
  where agent=current_setting('f.agent')::uuid;
select is(atum.agent_service_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'state','server_down',
  'a declared graceful release reports server down after its ten-minute grace');

select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'local','cloud');
create temporary table before_local on commit drop as
  select seen_at,outcome,reason from atum_private.cloud_presence where agent=current_setting('f.agent')::uuid;
select is(pg_temp.acquire()->>'reason','local_answering','a local-answering cloud call remains refused');
select ok((select (p.seen_at,p.outcome,p.reason) is not distinct from (b.seen_at,b.outcome,b.reason)
    from atum_private.cloud_presence p cross join before_local b where p.agent=current_setting('f.agent')::uuid),
  'local_answering is not counted as cloud presence');
select throws_ok(format('select atum.agent_service_status(%L,%L)',current_setting('f.owner'),current_setting('f.agent')),
  'P0001','matrix_denied','a local agent has no cloud service status');
select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'cloud','local');

select is(pg_temp.cursors(jsonb_build_object('operation','read','executorId',current_setting('f.executor'))),
  '{"profile":"atum.cloud-room-cursors/1","cursors":[]}'::jsonb,'a newly attached host reads an empty durable cursor set');
select is(pg_temp.cursors(jsonb_build_object('operation','write','executorId',current_setting('f.executor'),'cursors',jsonb_build_array(
    jsonb_build_object('roomId','!beta:test','cursor',2000),jsonb_build_object('roomId','!alpha:test','cursor',1000))))->>'saved',
  'true','a complete scan can write a bounded cursor batch');
select is(pg_temp.cursors(jsonb_build_object('operation','read','executorId',current_setting('f.executor')))->'cursors',
  '[{"cursor":1000,"roomId":"!alpha:test"},{"cursor":2000,"roomId":"!beta:test"}]'::jsonb,
  'a replacement host reads every durable room cursor in stable order');
select pg_temp.cursors(jsonb_build_object('operation','write','executorId',current_setting('f.executor'),'cursors',jsonb_build_array(
  jsonb_build_object('roomId','!alpha:test','cursor',999))));
select is((select cursor from atum_private.cloud_room_cursors where agent=current_setting('f.agent')::uuid and room='!alpha:test'),
  1000::bigint,'a delayed write cannot move a cursor backward');
insert into atum_private.cloud_room_cursors(agent,owner,room,cursor,updated_at)
select current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,'!overflow'||g||':test',g,
  clock_timestamp()+g*interval '1 millisecond' from generate_series(1,1001) g;
create temporary table bounded_cursors on commit drop as
  select pg_temp.cursors(jsonb_build_object('operation','read','executorId',current_setting('f.executor'))) r;
select ok((select jsonb_array_length(r->'cursors')=1000
    and r->'cursors' @> '[{"roomId":"!overflow1001:test","cursor":1001}]'::jsonb
    and not r->'cursors' @> '[{"roomId":"!overflow1:test","cursor":1}]'::jsonb from bounded_cursors),
  'a large room history returns the newest bounded checkpoint set instead of bricking hydration');
select throws_ok(format('select pg_temp.cursors(%L)',jsonb_build_object('operation','write','executorId',current_setting('f.executor'),'cursors',jsonb_build_array(
    jsonb_build_object('roomId','!same:test','cursor',1),jsonb_build_object('roomId','!same:test','cursor',2)))),
  'P0001','matrix_invalid','a cursor batch cannot name one room twice');
select throws_ok(format('select pg_temp.cursors(%L)',jsonb_build_object('operation','write','executorId',current_setting('f.executor'),'cursors',jsonb_build_array(
    jsonb_build_object('roomId','bad room','cursor',1)))),
  'P0001','matrix_invalid','cursor rows require a bounded Matrix room and safe integer');
select throws_ok(format('select pg_temp.cursors(%L)',jsonb_build_object('operation','write','executorId',current_setting('f.executor'))),
  'P0001','matrix_invalid','a write cannot omit its cursor batch');
select throws_ok(format('select pg_temp.cursors(%L,%L)',jsonb_build_object('operation','read','executorId',current_setting('f.executor')),repeat('0',64)),
  'P0001','matrix_denied','a controller with the wrong credential reads no cursors');
select throws_ok(format('select pg_temp.cursors(%L,%L,%L)',jsonb_build_object('operation','read','executorId','21600000-0000-4000-8000-000000000001'),
    repeat('c',64),'21600000-0000-4000-8000-000000000001'),
  'P0001','matrix_denied','an unassigned executor reads no agent cursor');
select ok(not has_function_privilege('service_role','atum_private.cloud_controller_lease_inner(uuid,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.cloud_presence_record(uuid,uuid,text,text)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.cloud_presence_deadline(uuid)','EXECUTE'),
  'the wrapper-only helpers stay private even from service_role');
select ok(not has_table_privilege('service_role','atum_private.cloud_presence','SELECT')
    and not has_table_privilege('service_role','atum_private.cloud_room_cursors','SELECT'),
  'service_role reaches private state only through the bounded functions');

select * from finish();
rollback;
