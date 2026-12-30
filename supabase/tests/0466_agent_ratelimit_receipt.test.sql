\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select has_column('atum_private','agent_runtime','ratelimit_override_receipt','durable private preparation receipt');
select ok(not has_table_privilege('service_role','atum_private.agent_runtime','UPDATE'),'service cannot forge receipt');
select ok(not has_function_privilege('service_role','atum.agent_ratelimit_record(uuid,uuid,bigint,text)','EXECUTE'),'receipt import operator-only');
select ok(not has_function_privilege('authenticated','atum.agent_ratelimit_plan(uuid)','EXECUTE'),'plan operator-only');
select ok(not has_function_privilege('authenticated','atum.agent_runtime_host_snapshot(uuid,uuid,text)','EXECUTE'),'client cannot read host field');
select ok(not has_function_privilege('service_role','atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text)','EXECUTE'),'raw predecessor private');
select set_config('r.owner',atum.matrix_resolve_principal('https://auth.atumplatform.com/','RATEOWNER')->>'principal',true);
select set_config('r.agent',atum.matrix_assign_agent(current_setting('r.owner')::uuid,'https://auth.atumplatform.com/','RATEAGENT','@agent-0123456789abcdef0123:atumplatform.com')::text,true);
insert into atum_private.cloud_controllers(id,capacity) values('46500000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
 values('46500000-0000-4000-8000-000000000011',current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,'RATE',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
 values(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,'cloud','46500000-0000-4000-8000-000000000011','46500000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
select atum.agent_runtime_configure(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,
 '46500000-0000-4000-8000-000000000001','46500000-0000-4000-8000-000000000002','hermes:test','/agents/rate','opaque');
select atum.agent_runtime_host_register('46500000-0000-4000-8000-000000000001','46500000-0000-4000-8000-000000000002',repeat('a',64));
create function pg_temp.snapshot() returns jsonb language sql as $$
 select atum.agent_runtime_host_snapshot('46500000-0000-4000-8000-000000000001','46500000-0000-4000-8000-000000000002',repeat('a',64))
$$;
create function pg_temp.record_rate(g bigint default 0,m text default '@agent-0123456789abcdef0123:atumplatform.com') returns void language sql as $$
 select atum.agent_ratelimit_record(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,g,m)
$$;
select is(jsonb_array_length(atum.agent_ratelimit_plan()),1,'configured adopted agent awaits preparation');
select is((atum.agent_ratelimit_plan()->0->>'matrix_user'),'@agent-0123456789abcdef0123:atumplatform.com','plan resolves canonical Matrix user');
select throws_ok($$select atum.agent_runtime_begin(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,0,'hermes','46500000-0000-4000-8000-000000000001')$$,
 'P0001','runtime_ratelimit_pending','unprepared cutover refused');
create function pg_temp.finish_move() returns jsonb language sql as $$
 select atum.agent_runtime_finish(owner,agent,generation,handover,
  '{"version":1,"roomFrontiers":[],"acceptedUnanswered":[],"deliveryObligations":[],"schedules":[],"syncToken":null,"homeGeneration":1,"senderId":"rate-fixture","matrixDeviceId":null}',
  '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}')
 from atum_private.agent_runtime where agent=current_setting('r.agent')::uuid
$$;
-- Simulate moves begun before 0466 (or a receipt no longer matching). Exercise
-- real RPCs with the gate enabled; no trigger disabling or bypass in production.
savepoint before_legacy_move;
select pg_temp.record_rate();
select atum.agent_runtime_begin(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,0,'hermes','46500000-0000-4000-8000-000000000001');
update atum_private.agent_runtime set ratelimit_override_receipt=null;
savepoint legacy_move;
select throws_ok($$select pg_temp.finish_move()$$,'P0001','runtime_ratelimit_pending','unprepared live finish refused');
select lives_ok($$select atum.agent_runtime_abort(owner,agent,generation,handover) from atum_private.agent_runtime$$,'unprepared Hermes-target move can abort');
select ok((select state='active' and target_runtime is null from atum_private.agent_runtime),'abort removes the pending authority');
rollback to legacy_move;
update atum_private.agent_runtime set moving_deadline=clock_timestamp()-interval '1 second';
select lives_ok($$select atum.agent_runtime_expire_moves()$$,'unprepared Hermes-target move can expire');
select ok((select state='active' and desired='stopped' and target_runtime is null from atum_private.agent_runtime),'expiry removes the pending authority');
rollback to legacy_move;
update atum_private.agent_runtime set moving_deadline=clock_timestamp()-interval '1 second';
select lives_ok($$select pg_temp.snapshot()$$,'host snapshot expires an unprepared move without failing');
select ok((select state='active' and target_runtime is null from atum_private.agent_runtime),'snapshot performed global expiry');
rollback to before_legacy_move;
release savepoint before_legacy_move;
select throws_ok($$select pg_temp.record_rate(1)$$,'P0001','runtime_ratelimit_stale','stale generation cannot import');
select throws_ok($$select pg_temp.record_rate(0,'@agent-aaaaaaaaaaaaaaaaaaaa:atumplatform.com')$$,'P0001','runtime_ratelimit_stale','different agent mxid cannot import');
select throws_ok($$select atum.agent_ratelimit_record(gen_random_uuid(),current_setting('r.agent')::uuid,0,'@agent-0123456789abcdef0123:atumplatform.com')$$,
 'P0001','runtime_ratelimit_stale','foreign owner cannot import');
select lives_ok($$select pg_temp.record_rate()$$,'verified platform receipt imported');
select set_config('r.receipt',(select ratelimit_override_receipt::text from atum_private.agent_runtime where agent=current_setting('r.agent')::uuid),true);
select lives_ok($$select pg_temp.record_rate()$$,'receipt replay accepted');
select is((select ratelimit_override_receipt::text from atum_private.agent_runtime where agent=current_setting('r.agent')::uuid),current_setting('r.receipt'),'replay preserves durable receipt exactly');
select is(atum.agent_ratelimit_plan(),'[]'::jsonb,'ordinary pending backfill excludes prepared agents');
select is(jsonb_array_length(atum.agent_ratelimit_plan(current_setting('r.agent')::uuid)),1,'explicit re-verification remains possible');
select ok(not (atum.agent_runtime_read(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid) ?| array['ratelimit_override_receipt','ratelimit_override_applied']),'non-host read omits preparation');
select lives_ok($$select atum.agent_runtime_begin(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,0,'hermes','46500000-0000-4000-8000-000000000001')$$,'prepared cutover may begin');
select lives_ok($$select pg_temp.finish_move()$$,'prepared cutover may finish live');
-- Hermes-to-Hermes moves also lose authority on abort/expiry; they must not be
-- mistaken for the finish that makes Hermes live merely because runtime stays.
savepoint before_relocation;
select atum.agent_runtime_begin(current_setting('r.owner')::uuid,current_setting('r.agent')::uuid,1,'hermes','46500000-0000-4000-8000-000000000001');
update atum_private.agent_runtime set ratelimit_override_receipt=null;
savepoint relocation;
select lives_ok($$select atum.agent_runtime_abort(owner,agent,generation,handover) from atum_private.agent_runtime$$,'unprepared Hermes relocation can abort');
select ok((select runtime='hermes' and desired='stopped' and target_runtime is null from atum_private.agent_runtime),'relocation abort cannot restart Hermes');
rollback to relocation;
update atum_private.agent_runtime set moving_deadline=clock_timestamp()-interval '1 second';
select lives_ok($$select pg_temp.snapshot()$$,'snapshot expires an unprepared Hermes relocation');
select ok((select runtime='hermes' and desired='stopped' and target_runtime is null from atum_private.agent_runtime),'relocation expiry cannot restart Hermes');
rollback to before_relocation;
release savepoint before_relocation;
select is(pg_temp.snapshot()->0->'ratelimit_override_applied','true'::jsonb,'correct host gets boolean true');
select ok(not (pg_temp.snapshot()->0 ? 'ratelimit_override_receipt'),'host never gets raw operator receipt');
select ok(not (atum.agent_runtime_snapshot(current_setting('r.owner')::uuid,'46500000-0000-4000-8000-000000000001')->0 ?| array['ratelimit_override_receipt','ratelimit_override_applied']),'owner snapshot omits private field');
select ok(not (atum.matrix_agents_projection(current_setting('r.owner')::uuid)->0 ?| array['ratelimit_override_receipt','ratelimit_override_applied']),'client roster omits private field');
select throws_ok($$select atum.agent_runtime_host_snapshot('46500000-0000-4000-8000-000000000001','46500000-0000-4000-8000-000000000002',repeat('b',64))$$,
 'P0001','runtime_host_denied','wrong host token cannot observe receipt');
select throws_ok($$select atum.agent_runtime_host_snapshot('46500000-0000-4000-8000-000000000001',gen_random_uuid(),repeat('a',64))$$,
 'P0001','runtime_host_denied','stale incarnation cannot observe receipt');
select atum.agent_runtime_host_register('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('b',64));
select is(atum.agent_runtime_host_snapshot('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('b',64)),
 '[]'::jsonb,'another valid host cannot read this agent flag');
select set_config('r.start',atum.agent_runtime_start('46500000-0000-4000-8000-000000000001','46500000-0000-4000-8000-000000000002',repeat('a',64),current_setting('r.agent')::uuid,'owner',1)::text,true);
select ok(not (current_setting('r.start')::jsonb->'binding' ?| array['ratelimit_override_receipt','ratelimit_override_applied']),'start credential binding does not expose operator receipt');
select ok(not (atum.agent_runtime_credential_check(current_setting('r.start')::jsonb->>'credential') ?| array['ratelimit_override_receipt','ratelimit_override_applied']),'agent credential cannot read host flag');
update atum_private.agent_runtime set ratelimit_override_receipt=null;
select is(pg_temp.snapshot()->0->'ratelimit_override_applied','false'::jsonb,'absent receipt is boolean false, never inferred');
update atum_private.agent_runtime set ratelimit_override_receipt=current_setting('r.receipt')::jsonb||'{"matrix_user":"@owner:atumplatform.com"}'::jsonb;
select is(pg_temp.snapshot()->0->'ratelimit_override_applied','false'::jsonb,'receipt for another identity cannot authorize agent');
select * from finish();
rollback;
