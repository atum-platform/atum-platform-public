\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
-- Reuse the funded controller enrollment, identity, lease and assistant fixture.
create function pg_temp.controller_call(name text) returns jsonb language plpgsql as $$
declare c uuid:='16100000-0000-4000-8000-000000000001';
 e uuid:=current_setting('f.executor')::uuid; d text:=repeat('c',64);
 term text:=(select r->>'leaseToken' from fl); activity jsonb;
begin
 activity:=jsonb_build_object('lastOwnerEvent',null,'lastDialogueAt',null,
   'busy',true,'pendingWork',true,'pendingApproval',false,'typing',false);
 case name
 when 'mas_binding' then return atum.cloud_controller_mas_binding(c,e,d);
 when 'agent' then return atum.cloud_controller_agent(c,d,e,jsonb_build_object(
   'executorId',e,'operation','take','leaseToken',term));
 when 'occurrence' then return atum.cloud_controller_occurrence(c,d,e,jsonb_build_object(
   'operation','claim','executorId',e,'protocol',3,'leaseToken',term,
   'scheduleId','round2','occurrenceAt',floor(extract(epoch from transaction_timestamp())*1000)::bigint,
   'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!round2:test'));
 when 'agent_sweep' then return atum.cloud_controller_agent_sweep(c,d,e,jsonb_build_object(
   'profile','atum.agent-sweep/1.1','operation','claim','requestId',gen_random_uuid(),
   'leaseToken',term,'activity',activity));
 when 'agent_sweep_v2' then return atum.cloud_controller_agent_sweep_v2(c,d,e,jsonb_build_object(
   'profile','atum.agent-sweep/2','operation','claim','requestId',gen_random_uuid(),
   'leaseToken',term,'activity',activity),jsonb_build_object('profile','atum.agent-sources/1',
   'snapshotRevision',42,'snapshotDigest',repeat('a',64),'sources','[]'::jsonb),
   (atum.agent_source_gates_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'revision')::bigint);
 when 'agent_job_fire' then return atum.cloud_controller_agent_job_fire(c,e,d,jsonb_build_object(
   'profile','atum.controller-job-fire/1','operation','claim','leaseToken',term));
 when 'agent_jobs' then return atum.cloud_controller_agent_jobs(c,e,d);
 when 'agent_routines' then return atum.cloud_controller_agent_routines(c,e,d);
 when 'agent_routine_inventory' then return atum.cloud_controller_agent_routine_inventory(c,e,d,
   '{"profile":"atum.controller-routine-inventory/1","generation":80,"schedules":[]}');
 when 'agent_lifecycle_room' then return atum.cloud_controller_agent_lifecycle_room(c,e,d,'!round2:test');
 else raise exception 'unknown test call';
 end case;
end $$;
create temp table controller_calls(name text primary key);
insert into controller_calls values ('agent'),('occurrence'),('agent_sweep'),
 ('agent_sweep_v2'),('agent_job_fire'),('agent_jobs'),('agent_routines'),
 ('agent_routine_inventory'),('agent_lifecycle_room');
-- Each call is isolated so claims cannot change subsequent tests or the move manifest.
create function pg_temp.call_shape(name text) returns text language plpgsql as $$
declare shape text;
begin
 begin
   shape:=jsonb_typeof(pg_temp.controller_call(name));
   raise exception using errcode='Z0494',message=coalesce(shape,'sql-null');
 exception when sqlstate 'Z0494' then return sqlerrm;
 end;
end $$;
select is(pg_temp.call_shape(name),'object','legacy normal JSON shape: '||name) from controller_calls order by name;
select is(jsonb_array_length(atum.cloud_controller_assignments('16100000-0000-4000-8000-000000000001',repeat('c',64),null)->'assignments'),1,'legacy enrollment discoverable');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation)
 values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,'hermes',1,
 '49400000-0000-4000-8000-000000000010','49400000-0000-4000-8000-000000000011');
create function pg_temp.guard_detail(name text) returns text language plpgsql as $fn$
declare detail text;
begin
 perform pg_temp.controller_call(name);
 return 'unguarded';
 exception when sqlstate '55000' then
 get stacked diagnostics detail=pg_exception_detail;
 return detail;
end $fn$;
select is(pg_temp.guard_detail(name),'0494 legacy execution fence','0494 entry guard: '||name)
 from controller_calls order by name;
-- Same MAS preflight then device/session RPC sequence used by the Shell.
select is(pg_temp.call_shape('mas_binding'),'object','Hermes MAS preflight remains open');
select is(jsonb_typeof(atum.cloud_controller_devices('16100000-0000-4000-8000-000000000001',
 repeat('c',64),current_setting('f.executor')::uuid,
 jsonb_build_object('executorId',current_setting('f.executor'),'operation','list'))->'deviceServices'),
 'array','Hermes device hub remains open after MAS preflight');
create function pg_temp.hub_session_fence() returns text language plpgsql as $fn$
declare detail text;
begin
 perform atum.cloud_controller_session_begin('16100000-0000-4000-8000-000000000001',
 current_setting('f.executor')::uuid,repeat('c',64),'rotate');
 return 'unguarded';
 exception when sqlstate '55000' then
 get stacked diagnostics detail=pg_exception_detail;
 if sqlerrm<>'runtime_fenced' then raise; end if;
 return coalesce(detail,'');
end $fn$;
select is(pg_temp.hub_session_fence(),'','0455 fences Hermes legacy rotation without 0494 DETAIL');
select throws_ok($q$select atum.cloud_controller_agent_jobs('16100000-0000-4000-8000-000000000001',
 current_setting('f.executor')::uuid,repeat('0',64))$q$,'P0001','matrix_denied','credential refusal precedes runtime fence');
create temp table poll_cursor as select max(change_id) value from atum_private.cloud_enrollments;
select throws_ok(format('select pg_temp.controller_call(%L)',name),'55000','runtime_fenced','Hermes fenced: '||name) from controller_calls order by name;
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('f.agent')::uuid;
select throws_ok(format('select pg_temp.controller_call(%L)',name),'55000','runtime_fenced','stopped Hermes fenced: '||name) from controller_calls order by name;
select is(jsonb_array_length(atum.cloud_controller_assignments('16100000-0000-4000-8000-000000000001',repeat('c',64),null)->'assignments'),0,'Hermes omitted before assignment pagination');
-- The source lease/invocation must be drained before the real G12 rollback.
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
update atum.matrix_invocations set state='completed',transaction_id=gen_random_uuid() where agent=current_setting('f.agent')::uuid;
select atum.agent_runtime_begin(owner,agent,generation,'controller',null) from atum_private.agent_runtime where agent=current_setting('f.agent')::uuid;
select throws_ok($$select pg_temp.controller_call('agent_jobs')$$,'55000','runtime_fenced','move intent alone cannot restore controller authority');
select atum.agent_runtime_drained(owner,agent,generation,handover) from atum_private.agent_runtime where agent=current_setting('f.agent')::uuid;
select lives_ok($$select atum.agent_runtime_finish(owner,agent,generation,handover,
 '{"version":1,"roomFrontiers":[],"acceptedUnanswered":[],"deliveryObligations":[],"schedules":[],"syncToken":null,"homeGeneration":1,"senderId":"round2","matrixDeviceId":null}',
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}')
 from atum_private.agent_runtime where agent=current_setting('f.agent')::uuid$$,'real rollback finishes');
select ok((select runtime='controller' and state='active' and desired='running' from atum_private.agent_runtime where agent=current_setting('f.agent')::uuid),'finish establishes controller authority');
-- Refresh the same legacy lease for the controller calls after physical cutover.
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()+interval '10 minutes' where agent=current_setting('f.agent')::uuid;
select is(pg_temp.call_shape(name),'object','rollback restores normal JSON shape: '||name) from controller_calls order by name;
select is(jsonb_array_length(atum.cloud_controller_assignments('16100000-0000-4000-8000-000000000001',repeat('c',64),null)->'assignments'),1,'rollback enrollment discoverable again');
select is(jsonb_array_length(atum.cloud_controller_assignments('16100000-0000-4000-8000-000000000001',
 repeat('c',64),(select value from poll_cursor))->'assignments'),1,'cursor poll rediscovers completed rollback');
select * from finish();
rollback;
