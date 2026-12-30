begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('j.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid
    and principal=current_setting('f.agent')::uuid),true);
select set_config('j.lease',(select r->>'leaseToken' from fl),true);
update atum_private.agent_routine_seed_settings set enabled=false where agent is null;
delete from atum_private.agent_routines where agent=current_setting('f.agent')::uuid;
delete from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid;
select atum.cloud_controller_agent_routine_inventory(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
  '{"profile":"atum.controller-routine-inventory/1","generation":80,"schedules":[]}'::jsonb);

create function pg_temp.reconcile(p_lease uuid) returns jsonb language sql as $fn$
  select atum.cloud_controller_agent_job_reconcile(
    '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
    jsonb_build_object('profile','atum.controller-job-reconcile/1','operation','reconcile','leaseToken',p_lease))
$fn$;
create function pg_temp.fire(p_input jsonb) returns jsonb language sql as $fn$
  select atum.cloud_controller_agent_job_fire(
    '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),p_input)
$fn$;
create function pg_temp.claim_occurrence(p_lease uuid,p_job text,p_at bigint,p_digest text,p_window integer)
returns jsonb language sql as $fn$
  select atum.cloud_controller_occurrence(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,
      'leaseToken',p_lease,'scheduleId',p_job,'occurrenceAt',p_at,
      'definitionDigest',p_digest,'catchupWindowMs',p_window,'roomId','!jobs:test'))
$fn$;
create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_msg text;
begin execute p_sql; return 'no error';
exception when others then get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text;
  return v_state||':'||v_msg;
end $fn$;

select has_table('atum_private','agent_job_arms','managed job one-shot arms are durable platform state');
select has_function('atum','cloud_controller_agent_job_reconcile',array['uuid','uuid','text','jsonb'],
  'the external provider reconcile authority exists');
select has_function('atum','cloud_controller_agent_job_fire',array['uuid','uuid','text','jsonb'],
  'the external provider fire claim authority exists');
select ok(has_function_privilege('service_role','atum.cloud_controller_agent_job_reconcile(uuid,uuid,text,jsonb)','EXECUTE')
    and has_function_privilege('service_role','atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb)','EXECUTE')
    and not has_table_privilege('service_role','atum_private.agent_job_arms','SELECT'),
  'only the service composition can reconcile or claim private arms');

create temporary table daily as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('j.assistant')::uuid,jsonb_build_object(
    'operation','create','requestId','38000000-0000-4000-8000-000000000001',
    'title','Durable brief','instruction','Summarize priorities.',
    'schedule',jsonb_build_object('kind','daily','hour',9,'minute',30),
    'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)) r;
select set_config('j.routine',(select r->'routine'->>'id' from daily),true);
select set_config('j.job','ar_'||replace(current_setting('j.routine'),'-',''),true);
update atum_private.agent_routines set next_run_at=clock_timestamp()+interval '1 hour'
  where id=current_setting('j.routine')::uuid;

select is(pg_temp.reconcile(current_setting('j.lease')::uuid)->>'profile','atum.controller-jobs/2',
  'the canary reconcile advances the managed feed to generation one');
select is((select execution_generation from atum_private.agent_jobs where job_id=current_setting('j.job')),1::bigint,
  'the first external execution generation is nonzero');
select is((select clock_state from atum_private.agent_jobs where job_id=current_setting('j.job')),'external',
  'the activated job has one external clock owner');
select is((select count(*) from atum_private.agent_job_arms where job_id=current_setting('j.job') and state='armed'),1::bigint,
  'reconcile persists exactly one current arm');
select is(jsonb_array_length(atum.cloud_controller_agent_routines(
    '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64))->'routines'),0,
  'the external generation suppresses the legacy ScheduleProducer feed');
select is((pg_temp.reconcile(current_setting('j.lease')::uuid)#>>'{jobs,0,arm,state}'),'armed',
  'reconcile is idempotent and reports the durable arm');

-- Make the recurring arm due without changing its immutable definition revision.
update atum_private.agent_routines set next_run_at=clock_timestamp()-interval '3 minutes'
  where id=current_setting('j.routine')::uuid;
select set_config('j.digest',(select definition_digest from atum_private.agent_jobs
  where job_id=current_setting('j.job')),true);
select set_config('j.at',(select floor(extract(epoch from scheduled_next_run_at)*1000)::bigint::text
  from atum_private.agent_jobs where job_id=current_setting('j.job')),true);
create temporary table first_fire as select pg_temp.fire(jsonb_build_object(
  'profile','atum.controller-job-fire/1','operation','claim','leaseToken',current_setting('j.lease'))) r;
select set_config('j.arm',(select r#>>'{fire,arm,armId}' from first_fire),true);
select is((select r#>>'{fire,arm,state}' from first_fire),'claimed',
  'a due external arm is claimed before acknowledgement');
select is((select r#>>'{fire,definitionDigest}' from first_fire),current_setting('j.digest'),
  'the fire carries the exact immutable definition digest');
select is((pg_temp.fire(jsonb_build_object('profile','atum.controller-job-fire/1','operation','claim',
    'leaseToken',current_setting('j.lease')))#>>'{fire,arm,armId}'),current_setting('j.arm'),
  'a repeated claim in the same term returns the same arm');

create temporary table occurrence as select pg_temp.claim_occurrence(current_setting('j.lease')::uuid,
  current_setting('j.job'),current_setting('j.at')::bigint,current_setting('j.digest'),7200000) r;
select set_config('j.occurrence',(select r->>'occurrenceId' from occurrence),true);
select is((select r->>'state' from occurrence),'claimed',
  'a recurring fire inside its catch-up window claims the existing occurrence ledger');
select is((select count(*) from atum_private.cloud_occurrences where agent=current_setting('f.agent')::uuid
    and schedule_id=current_setting('j.job') and occurrence_at_ms=current_setting('j.at')::bigint),1::bigint,
  'platform occurrence uniqueness remains the one execution identity');
select ok((select reservation is null from atum_private.cloud_occurrences
    where id=current_setting('j.occurrence')::uuid),
  'arm and occurrence claim do not bypass the existing dispatch-time budget hold');
select is((select count(*) from atum_private.agent_job_arms where job_id=current_setting('j.job') and state='armed'),1::bigint,
  'advancing the occurrence atomically re-arms the next one-shot without a sandbox');
select is((pg_temp.fire(jsonb_build_object('profile','atum.controller-job-fire/1','operation','complete',
    'leaseToken',current_setting('j.lease'),'armId',current_setting('j.arm'),
    'occurrenceId',current_setting('j.occurrence'),'outcome','queued'))#>>'{operation}'),'completed',
  'the provider durably binds its fired arm to the occurrence');
select is((select state from atum_private.agent_job_arms where id=current_setting('j.arm')::uuid),'fired',
  'a completed arm is terminal and cannot fire again');

-- Claim the next arm, expire its transport lease and hand the executor term to a new token.
update atum_private.agent_routines set manual_run_at=clock_timestamp()-interval '1 second'
  where id=current_setting('j.routine')::uuid;
create temporary table handoff_first as select pg_temp.fire(jsonb_build_object(
  'profile','atum.controller-job-fire/1','operation','claim','leaseToken',current_setting('j.lease'))) r;
select set_config('j.handoff_arm',(select r#>>'{fire,arm,armId}' from handoff_first),true);
select set_config('j.new_lease',gen_random_uuid()::text,true);
update atum_private.agent_job_arms set claim_expires_at=clock_timestamp()-interval '1 second'
  where id=current_setting('j.handoff_arm')::uuid;
update atum_private.matrix_executor_leases set token=current_setting('j.new_lease')::uuid,
  expires_at=clock_timestamp()+interval '30 minutes' where agent=current_setting('f.agent')::uuid;
select is((pg_temp.fire(jsonb_build_object('profile','atum.controller-job-fire/1','operation','claim',
    'leaseToken',current_setting('j.new_lease')))#>>'{fire,arm,armId}'),current_setting('j.handoff_arm'),
  'a new lease term reclaims the same expired fire after restart');
select is((select lease_token::text from atum_private.agent_job_arms
    where id=current_setting('j.handoff_arm')::uuid),current_setting('j.new_lease'),
  'lease handoff fences the old provider owner');
select matches(pg_temp.err(format($sql$select pg_temp.fire(%L::jsonb)$sql$,
    jsonb_build_object('profile','atum.controller-job-fire/1','operation','complete',
      'leaseToken',current_setting('j.lease'),'armId',current_setting('j.handoff_arm'),
      'occurrenceId',null,'outcome','daily_cap')::text)),'^P0001:matrix_denied',
  'the stale lease cannot complete a reclaimed arm');

-- A newly created job inherits the agent's external generation and arms immediately.
create temporary table once_job as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('j.assistant')::uuid,jsonb_build_object(
    'operation','create','requestId','38000000-0000-4000-8000-000000000002',
    'title','One shot','instruction','Run once.',
    'schedule',jsonb_build_object('kind','once','runAt',to_char(clock_timestamp()+interval '1 hour',
      'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')),'timezone','UTC','enabled',true,'notifications',true)) r;
select set_config('j.once',(select r->'routine'->>'id' from once_job),true);
select set_config('j.once_job','ar_'||replace(current_setting('j.once'),'-',''),true);
select is((select execution_generation from atum_private.agent_jobs where job_id=current_setting('j.once_job')),1::bigint,
  'jobs created after cutover inherit the active external generation');
update atum_private.agent_routines set next_run_at=clock_timestamp()-interval '3 minutes'
  where id=current_setting('j.once')::uuid;
create temporary table once_fire as select pg_temp.fire(jsonb_build_object(
  'profile','atum.controller-job-fire/1','operation','claim','leaseToken',current_setting('j.new_lease'))) r;
select set_config('j.once_arm',(select r#>>'{fire,arm,armId}' from once_fire),true);
select set_config('j.once_digest',(select r#>>'{fire,definitionDigest}' from once_fire),true);
select set_config('j.once_at',(select r#>>'{fire,arm,occurrenceAt}' from once_fire),true);
create temporary table missed as select pg_temp.claim_occurrence(current_setting('j.new_lease')::uuid,
  current_setting('j.once_job'),current_setting('j.once_at')::bigint,current_setting('j.once_digest'),120000) r;
select is((select r->>'state' from missed),'skipped','a stale one-shot is not resurrected after Hermes 120-second grace');
select is((select r->>'skipReason' from missed),'missed','the one-shot catch-up result is explicitly missed');

select * from finish();
rollback;
