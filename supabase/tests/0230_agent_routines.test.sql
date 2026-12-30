-- 0230 phone-managed routines on the existing cloud occurrence authority.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('r.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid
    and principal=current_setting('f.agent')::uuid),true);
select set_config('r.request','22800000-0000-4000-8000-000000000010',true);
-- 0253 seeds a Main agent's morning brief by default; these checks are about 0230's own authority, so they start from an
-- agent with no seeded row (the seed has its own test).
do $$ begin
  if to_regclass('atum_private.agent_routine_seed_settings') is not null then
    update atum_private.agent_routine_seed_settings set enabled=false where agent is null;
    delete from atum_private.agent_routines;
    delete from atum_private.agent_routine_seeds;
  end if;
end $$;

select has_table('atum_private','agent_routines','routine definitions are private platform state');
select has_table('atum_private','agent_routine_requests','write replay state is durable and private');
select has_table('atum_private','agent_routine_inventory','legacy schedule readiness is private controller state');
select has_function('atum','matrix_agent_routines',array['uuid','uuid'],'the owner list RPC exists');
select has_function('atum','matrix_agent_routine_mutate',array['uuid','uuid','jsonb'],'the owner mutation RPC exists');
select has_function('atum','matrix_agent_routine_runs',array['uuid','uuid','uuid'],'the owner run-history RPC exists');
select has_function('atum','cloud_controller_agent_routines',array['uuid','uuid','text'],'the controller feed exists');
select has_function('atum','cloud_controller_agent_routine_inventory',array['uuid','uuid','text','jsonb'],
  'the authenticated controller inventory write exists');
select ok(has_function_privilege('service_role','atum.matrix_agent_routines(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.cloud_controller_agent_routines(uuid,uuid,text)','EXECUTE')
    and has_function_privilege('service_role','atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_agent_routines(uuid,uuid)','EXECUTE'),
  'only service composition reaches the routine authorities');
select ok(not has_table_privilege('service_role','atum_private.agent_routines','SELECT')
    and not has_table_privilege('service_role','atum_private.agent_routine_inventory','SELECT')
    and not has_function_privilege('service_role','atum_private.agent_routine_after_claim(jsonb,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.agent_routine_before_occurrence(uuid,text,uuid,jsonb)','EXECUTE'),
  'neither service nor owner clients bypass the RPC and occurrence wrappers');

select is(atum_private.agent_routine_next_at('{"kind":"daily","hour":8,"minute":0}',
  'Asia/Ho_Chi_Minh','2026-01-01 00:00:00+00'),'2026-01-01 01:00:00+00'::timestamptz,
  'daily local time is converted through the saved IANA timezone');
select is(atum_private.agent_routine_next_at('{"kind":"daily","hour":9,"minute":0}',
  'America/New_York','2026-03-07 14:00:00+00'),'2026-03-08 13:00:00+00'::timestamptz,
  'the next daily run follows the spring DST offset');
select is(atum_private.agent_routine_next_at('{"kind":"daily","hour":9,"minute":0}',
  'America/New_York','2026-10-31 13:00:00+00'),'2026-11-01 14:00:00+00'::timestamptz,
  'the next daily run follows the autumn DST offset');
select is(atum_private.agent_routine_next_at('{"kind":"weekly","hour":8,"minute":30,"weekdays":[1,5]}',
  'Asia/Ho_Chi_Minh','2026-10-15 00:00:00+00'),'2026-10-16 01:30:00+00'::timestamptz,
  'weekly schedules use ISO weekdays and the saved local time');
select is(atum_private.agent_routine_next_at('{"kind":"monthly","day":28,"hour":8,"minute":0}',
  'Asia/Ho_Chi_Minh','2026-02-28 02:00:00+00'),'2026-03-28 01:00:00+00'::timestamptz,
  'monthly schedules remain defined across short months');

select ok((select value->'routines'='[]'::jsonb and value->>'legacyState'='unknown' from
  (select atum.matrix_agent_routines(current_setting('f.owner')::uuid,
    current_setting('r.assistant')::uuid) value) snapshot),
  'a new assistant has no invented routines and no guessed legacy readiness');

create temporary table empty_inventory as select atum.cloud_controller_agent_routine_inventory(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
  '{"profile":"atum.controller-routine-inventory/1","generation":7,"schedules":[]}'::jsonb) r;
select ok((select r->>'state'='clear' and r->>'legacyCount'='0' and r->>'generation'='7'
  from empty_inventory),'only the controller can prove the current home has no legacy schedules');
select is(atum.matrix_agent_routines(current_setting('f.owner')::uuid,
  current_setting('r.assistant')::uuid)->>'legacyState','clear','the owner snapshot exposes the readiness gate');

create temporary table routine_input as select jsonb_build_object(
  'operation','create','requestId',current_setting('r.request'),'title','Morning brief',
  'instruction','Summarize my priorities.',
  'schedule',jsonb_build_object('kind','once','runAt',
    to_char((clock_timestamp()+interval '10 seconds') at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')),
  'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true) body;
create temporary table routine_created as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,(select body from routine_input)) r;
select set_config('r.id',(select r->'routine'->>'id' from routine_created),true);
select ok((select r->>'profile'='atum.agent-routines/1'
    and r->'routine'->>'title'='Morning brief'
    and r->'routine'->>'timezone'='Asia/Ho_Chi_Minh'
    and r->'routine'->>'enabled'='true'
    and r->'routine'->>'notifications'='true'
    and (r->'routine'->>'revision')::bigint=1
    and (r->'routine'->>'nextRunAt')::bigint>0 from routine_created),
  'create returns a revisioned structured routine and its next run');
select is(atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,
  current_setting('r.assistant')::uuid,(select body from routine_input)),(select r from routine_created),
  'an exact lost create response replays one result');
select is((select count(*) from atum_private.agent_routines where id=current_setting('r.id')::uuid),1::bigint,
  'create replay never duplicates the routine');
select throws_ok(format($q$select atum.matrix_agent_routine_mutate(%L::uuid,%L::uuid,
  (select body||'{"title":"Changed"}'::jsonb from routine_input))$q$,
  current_setting('f.owner'),current_setting('r.assistant')),
  'PT409','matrix_conflict','reusing a request ID for different bytes fails closed');

create temporary table controller_feed as select atum.cloud_controller_agent_routines(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64)) r;
select ok((select r->>'profile'='atum.controller-routines/1'
    and r->>'agentPrincipal'=current_setting('f.agent')
    and jsonb_array_length(r->'routines')=1
    and r->'routines'->0->>'scheduleId'='ar_'||replace(current_setting('r.id'),'-','')
    and r->'routines'->0->>'prompt'='Summarize my priorities.'
    and r->'routines'->0->>'notifications'='true' from controller_feed),
  'the controller receives one exact prompt and opaque routine schedule ID');

create temporary table routine_claim as select atum.cloud_controller_occurrence(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),
    'scheduleId',(select r->'routines'->0->>'scheduleId' from controller_feed),
    'occurrenceAt',(select (r->'routines'->0->>'nextOccurrenceAt')::bigint from controller_feed),
    'definitionDigest',(select r->'routines'->0->>'definitionDigest' from controller_feed),
    'catchupWindowMs',(select (r->'routines'->0->>'catchupWindowMs')::integer from controller_feed),
    'roomId','!routine:test')) r;
select set_config('r.occurrence',(select r->>'occurrenceId' from routine_claim),true);
select is((select r->>'state' from routine_claim),'claimed','the existing occurrence authority claims the routine');
select ok((select not enabled and next_run_at is null and last_claimed_at is not null
  from atum_private.agent_routines where id=current_setting('r.id')::uuid),
  'a one-shot advances atomically when its occurrence is claimed');
select is((atum.cloud_controller_occurrence(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),
    'scheduleId',(select r->'routines'->0->>'scheduleId' from controller_feed),
    'occurrenceAt',(select (r->'routines'->0->>'nextOccurrenceAt')::bigint from controller_feed),
    'definitionDigest',(select r->'routines'->0->>'definitionDigest' from controller_feed),
    'catchupWindowMs',(select (r->'routines'->0->>'catchupWindowMs')::integer from controller_feed),
    'roomId','!routine:test'))->>'state'),'claimed',
  'repeating the exact claim after automatic advance does not revoke it');

create temporary table routine_updated as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,jsonb_build_object(
    'operation','update','requestId','22800000-0000-4000-8000-000000000011',
    'routineId',current_setting('r.id'),'expectedRevision',1,'title','Changed brief',
    'instruction','Use the revised brief.','schedule',(select body->'schedule' from routine_input),
    'timezone','Asia/Ho_Chi_Minh','enabled',false,'notifications',false)) r;
select is((select (r->'routine'->>'revision')::bigint from routine_updated),2::bigint,
  'a full replacement edit advances the revision');
select is((atum.cloud_controller_occurrence(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),'occurrenceId',current_setting('r.occurrence')))->>'skipReason'),
  'revoked','an edit after claim revokes stale instructions before dispatch and funding');
select ok((select reservation is null and state='skipped' from atum_private.cloud_occurrences
  where id=current_setting('r.occurrence')::uuid),'the stale run reserves nothing');

create temporary table run_now as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,jsonb_build_object(
    'operation','run','requestId','22800000-0000-4000-8000-000000000012',
    'routineId',current_setting('r.id'),'expectedRevision',2)) r;
select ok((select (r->'routine'->>'revision')::bigint=2 and (r->'routine'->>'nextRunAt')::bigint>0
  from run_now),'Run now is idempotent work intent, not a definition revision');
select ok((select manual_run_at>last_claimed_at from atum_private.agent_routines
  where id=current_setting('r.id')::uuid),
  'Run now cannot reuse the claimed occurrence millisecond');
select is(jsonb_array_length(atum.matrix_agent_routine_runs(current_setting('f.owner')::uuid,
  current_setting('r.assistant')::uuid,current_setting('r.id')::uuid)->'runs'),1,
  'recent outcome history contains the revoked claimed occurrence');

create temporary table deleted as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,jsonb_build_object(
    'operation','delete','requestId','22800000-0000-4000-8000-000000000013',
    'routineId',current_setting('r.id'),'expectedRevision',2)) r;
select is((select r->>'outcome' from deleted),'deleted','delete returns a closed outcome');
select is(atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,
  current_setting('r.assistant')::uuid,jsonb_build_object(
    'operation','delete','requestId','22800000-0000-4000-8000-000000000013',
    'routineId',current_setting('r.id'),'expectedRevision',2)),(select r from deleted),
  'a lost delete response replays after the definition is gone');
select is((select count(*) from atum_private.agent_routines where id=current_setting('r.id')::uuid),0::bigint,
  'delete removes only the selected routine while retaining replay state');

select is((atum.cloud_controller_agent_routine_inventory(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
  jsonb_build_object('profile','atum.controller-routine-inventory/1','generation',8,'schedules',
    jsonb_build_array(jsonb_build_object('scheduleId','legacy_brief','definitionDigest',repeat('a',64))))
  )->>'state'),'present','a later home generation can close the platform routine gate');
select throws_ok(format($q$select atum.matrix_agent_routine_mutate(%L::uuid,%L::uuid,
  jsonb_build_object('operation','create','requestId','22800000-0000-4000-8000-000000000015',
    'title','Blocked','instruction','Do not duplicate','schedule',jsonb_build_object('kind','daily','hour',8,'minute',0),
    'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true))$q$,
  current_setting('f.owner'),current_setting('r.assistant')),
  'P0001','matrix_denied','legacy schedules block platform creation rather than double-running');
select is((atum.cloud_controller_agent_routines('16100000-0000-4000-8000-000000000001',
  current_setting('f.executor')::uuid,repeat('c',64))->>'legacyState'),'present',
  'the controller feed closes when legacy schedules are present');
select atum.cloud_controller_agent_routine_inventory(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
  '{"profile":"atum.controller-routine-inventory/1","generation":9,"schedules":[]}'::jsonb);

select throws_ok(format($q$select atum.matrix_agent_routine_mutate(%L::uuid,%L::uuid,
  jsonb_build_object('operation','create','requestId','22800000-0000-4000-8000-000000000014',
    'title','Bad zone','instruction','Never run','schedule',jsonb_build_object('kind','daily','hour',8,'minute',0),
    'timezone','Not/A_Zone','enabled',true,'notifications',true))$q$,
  current_setting('f.owner'),current_setting('r.assistant')),
  'P0001','matrix_invalid','unknown timezones never enter routine state');

-- The wrapper must preserve the predecessor authority's durable revocation
-- outcome for both legacy and platform-managed occurrences.
create temporary table revoke_created as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,jsonb_build_object(
    'operation','create','requestId','22800000-0000-4000-8000-000000000016',
    'title','Revocation proof','instruction','This must never dispatch.',
    'schedule',jsonb_build_object('kind','once','runAt',
      to_char((clock_timestamp()+interval '10 seconds') at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')),
    'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)) r;
create temporary table revoke_feed as select atum.cloud_controller_agent_routines(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64)) r;
create temporary table revoke_claim as select atum.cloud_controller_occurrence(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),
    'scheduleId',(select r->'routines'->0->>'scheduleId' from revoke_feed),
    'occurrenceAt',(select (r->'routines'->0->>'nextOccurrenceAt')::bigint from revoke_feed),
    'definitionDigest',(select r->'routines'->0->>'definitionDigest' from revoke_feed),
    'catchupWindowMs',(select (r->'routines'->0->>'catchupWindowMs')::integer from revoke_feed),
    'roomId','!routine-revoke:test')) r;
select atum.cloud_enrollment_revoke(current_setting('f.owner')::uuid,
  (select id from atum_private.cloud_enrollments where executor=current_setting('f.executor')::uuid));
select is((atum.cloud_controller_occurrence(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),
    'occurrenceId',(select r->>'occurrenceId' from revoke_claim)))->>'skipReason'),
  'revoked','a revoked enrollment durably skips a claimed platform routine');
select ok((select reservation is null and state='skipped' and skip_reason='revoked'
  from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from revoke_claim)),
  'the revoked platform routine reserves no funding');

select * from finish();
rollback;
