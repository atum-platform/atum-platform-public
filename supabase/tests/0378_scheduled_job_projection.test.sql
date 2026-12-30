begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('j.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid
    and principal=current_setting('f.agent')::uuid),true);
update atum_private.agent_routine_seed_settings set enabled=false where agent is null;
delete from atum_private.agent_routines where agent=current_setting('f.agent')::uuid;
delete from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid;

create function pg_temp.jobs() returns jsonb language sql as $fn$
  select atum.cloud_controller_agent_jobs(
    '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64))
$fn$;
create function pg_temp.resolve_job(p_job text,p_revision bigint,p_digest text) returns jsonb language sql as $fn$
  select atum.cloud_controller_agent_job_definition(
    '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
    jsonb_build_object('profile','atum.controller-job-resolve/1','jobId',p_job,
      'definitionRevision',p_revision,'definitionDigest',p_digest))
$fn$;
create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_msg text;
begin execute p_sql; return 'no error';
exception when others then get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text;
  return v_state||':'||v_msg;
end $fn$;

select has_table('atum_private','agent_jobs','the current managed-job projection is private platform state');
select has_table('atum_private','agent_job_definitions','immutable native definition revisions are private platform state');
select has_function('atum','cloud_controller_agent_jobs',array['uuid','uuid','text'],
  'the authenticated controller job feed exists');
select has_function('atum','cloud_controller_agent_job_definition',array['uuid','uuid','text','jsonb'],
  'the authenticated exact revision resolver exists');
select ok(has_function_privilege('service_role','atum.cloud_controller_agent_jobs(uuid,uuid,text)','EXECUTE')
    and has_function_privilege('service_role','atum.cloud_controller_agent_job_definition(uuid,uuid,text,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_controller_agent_jobs(uuid,uuid,text)','EXECUTE')
    and not has_table_privilege('service_role','atum_private.agent_jobs','SELECT'),
  'only the service composition reaches job definitions');

select is(atum_private.agent_job_native_schedule('{"kind":"daily","hour":9,"minute":30}')::text,
  '{"expr": "30 9 * * *", "kind": "cron", "display": "daily at 09:30"}'::jsonb::text,
  'daily routines project to the native cron schedule');
select is(atum_private.agent_job_native_schedule(
    '{"kind":"weekly","hour":8,"minute":5,"weekdays":[1,5,7]}')->>'expr','5 8 * * 1,5,0',
  'ISO Sunday maps to Hermes cron Sunday without losing weekday order');
select is(atum_private.agent_job_native_schedule(
    '{"kind":"monthly","day":28,"hour":7,"minute":0}')->>'expr','0 7 28 * *',
  'monthly routines project to the native cron schedule');
select is(atum_private.agent_job_native_schedule(
    '{"kind":"once","runAt":"2026-11-01T09:30:00+07:00"}')->>'run_at','2026-11-01T02:30:00.000Z',
  'one-shot instants are canonical UTC while the extension retains owner bytes');
select is(atum_private.agent_routine_next_at('{"kind":"daily","hour":9,"minute":30}',
    'America/New_York','2026-03-07 14:30:00+00'),
  '2026-03-08 13:30:00+00'::timestamptz,
  'the projected cron plus its extension timezone preserves spring DST wall time');
select is(atum_private.agent_routine_next_at('{"kind":"daily","hour":9,"minute":30}',
    'America/New_York','2026-10-31 13:30:00+00'),
  '2026-11-01 14:30:00+00'::timestamptz,
  'the projected cron plus its extension timezone preserves autumn DST wall time');

select atum.cloud_controller_agent_routine_inventory(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
  '{"profile":"atum.controller-routine-inventory/1","generation":78,"schedules":[]}'::jsonb);
create temporary table daily as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('j.assistant')::uuid,jsonb_build_object(
    'operation','create','requestId','37800000-0000-4000-8000-000000000001',
    'title','DST brief','instruction','Summarize priorities with the available tools.',
    'schedule',jsonb_build_object('kind','daily','hour',9,'minute',30),
    'timezone','America/New_York','enabled',true,'notifications',true)) r;
select set_config('j.routine',(select r->'routine'->>'id' from daily),true);
select set_config('j.job','ar_'||replace(current_setting('j.routine'),'-',''),true);

select is((pg_temp.jobs()->'jobs'->0->>'jobId'),current_setting('j.job'),
  'routine UUID maps deterministically to the existing ar_ job identity');
select is((pg_temp.jobs()->'jobs'->0->>'clockState'),'projection_only',
  'N3 exposes no second clock');
select is((pg_temp.jobs()->'jobs'->0->>'executionGeneration'),'0',
  'N3 has no armed execution generation');
select is((pg_temp.jobs()#>>'{jobs,0,nativeDefinition,schedule,expr}'),'30 9 * * *',
  'the controller receives the stored native schedule');
select is((pg_temp.jobs()#>>'{jobs,0,atumExtension,routine,timezone}'),'America/New_York',
  'the controller receives the IANA timezone beside the native schedule');
select is((pg_temp.jobs()#>'{jobs,0,atumExtension,routine,schedule}')::text,
  '{"hour": 9, "kind": "daily", "minute": 30}'::jsonb::text,
  'the original structured routine schedule is preserved losslessly');
select is((pg_temp.jobs()#>>'{jobs,0,atumExtension,creator,kind}'),'user',
  'ordinary owner/agent CRUD projects a user-created job');
select is((pg_temp.jobs()#>>'{jobs,0,nativeDefinition,enabled_toolsets}'),null,
  'an unrestricted routine stays the native null tool policy, never an invented allowlist');
select is((select count(*) from atum_private.agent_job_definitions
    where job_id=current_setting('j.job')),1::bigint,
  'create stores one immutable definition revision');
select set_config('j.v1digest',pg_temp.jobs()#>>'{jobs,0,definitionDigest}',true);

create temporary table paused as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('j.assistant')::uuid,jsonb_build_object(
    'operation','update','requestId','37800000-0000-4000-8000-000000000002',
    'routineId',current_setting('j.routine'),'expectedRevision',1,
    'title','Weekly brief','instruction','Use the revised weekly brief.',
    'schedule',jsonb_build_object('kind','weekly','hour',8,'minute',5,'weekdays',jsonb_build_array(1,5,7)),
    'timezone','Asia/Ho_Chi_Minh','enabled',false,'notifications',false)) r;
select is((pg_temp.jobs()#>>'{jobs,0,definitionRevision}'),'2',
  'owner revision updates advance the canonical job revision');
select is((pg_temp.jobs()#>>'{jobs,0,runtime,state}'),'paused',
  'a disabled routine remains a paused native job');
select is((pg_temp.jobs()#>>'{jobs,0,runtime,scheduledNextRunAt}'),null,
  'a paused job has no active scheduled instant');
select is((select count(*) from atum_private.agent_job_definitions
    where job_id=current_setting('j.job')),2::bigint,
  'the old definition remains resolvable after an edit');
select is((pg_temp.resolve_job(current_setting('j.job'),1,current_setting('j.v1digest'))
    #>>'{nativeDefinition,name}'),'DST brief',
  'N4 can resolve the exact claimed historical definition');

select set_config('j.v2digest',pg_temp.jobs()#>>'{jobs,0,definitionDigest}',true);
select set_config('j.scheduled',(select floor(extract(epoch from next_run_at)*1000)::bigint::text
    from atum_private.agent_routines where id=current_setting('j.routine')::uuid),true);
select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('j.assistant')::uuid,jsonb_build_object(
    'operation','run','requestId','37800000-0000-4000-8000-000000000003',
    'routineId',current_setting('j.routine'),'expectedRevision',2));
select is((pg_temp.jobs()#>>'{jobs,0,definitionRevision}'),'2',
  'manual Run now does not invent a definition revision');
select is((pg_temp.jobs()#>>'{jobs,0,definitionDigest}'),current_setting('j.v2digest'),
  'manual Run now does not change definition bytes');
select is((pg_temp.jobs()#>>'{jobs,0,runtime,nextTrigger}'),'manual',
  'manual Run now is an explicit occurrence trigger');
select ok((pg_temp.jobs()#>>'{jobs,0,runtime,manualRunAt}')::bigint>0,
  'manual Run now retains its exact durable instant');
select is((select floor(extract(epoch from scheduled_next_run_at)*1000)::bigint::text
    from atum_private.agent_jobs where job_id=current_setting('j.job')),current_setting('j.scheduled'),
  'manual Run now does not consume the scheduled instant');

insert into atum_private.agent_routine_seeds(agent,seed_key,routine)
values(current_setting('f.agent')::uuid,'n3_fixture',current_setting('j.routine')::uuid);
update atum_private.agent_routines set notifications=notifications
  where id=current_setting('j.routine')::uuid;
select is((pg_temp.jobs()#>>'{jobs,0,atumExtension,creator,kind}'),'system',
  'seed provenance projects as a system-created job');
select is((pg_temp.jobs()#>>'{jobs,0,atumExtension,creator,templateKey}'),'n3_fixture',
  'the system template key is retained');
select set_config('j.v2digest',pg_temp.jobs()#>>'{jobs,0,definitionDigest}',true);

select is(pg_temp.err(format($sql$select pg_temp.resolve_job(%L,2,%L)$sql$,
    current_setting('j.job'),repeat('f',64))),'P0001:matrix_not_found',
  'a digest mismatch never resolves different bytes');
select matches(pg_temp.err(format($sql$select atum.cloud_controller_agent_job_definition(
    '16100000-0000-4000-8000-000000000001',%L::uuid,repeat('c',64),
    '{"profile":"atum.controller-job-resolve/1","jobId":"../escape","definitionRevision":2,"definitionDigest":"%s"}'::jsonb)$sql$,
    current_setting('f.executor'),repeat('f',64))),'^22023:matrix_invalid',
  'malformed job identity is rejected before lookup');

select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('j.assistant')::uuid,jsonb_build_object(
    'operation','delete','requestId','37800000-0000-4000-8000-000000000004',
    'routineId',current_setting('j.routine'),'expectedRevision',2));
select is(jsonb_array_length(pg_temp.jobs()->'jobs'),0,
  'deleted routines disappear from the current projection');
select is((pg_temp.resolve_job(current_setting('j.job'),2,current_setting('j.v2digest'))
    #>>'{nativeDefinition,name}'),'Weekly brief',
  'delete retains immutable definition history for occurrence reconciliation');
select ok((select deleted_at is not null and execution_generation=0 and clock_state='projection_only'
    from atum_private.agent_jobs where job_id=current_setting('j.job')),
  'delete retires rather than erases the projection and cannot arm it');

select * from finish();
rollback;
