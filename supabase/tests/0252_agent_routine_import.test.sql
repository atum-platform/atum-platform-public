-- 0252 agent routine import (atum.agent-routines/1.3 `import`) and enable-on-clear.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('r.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid
    and principal=current_setting('f.agent')::uuid),true);
select set_config('r.controller','16100000-0000-4000-8000-000000000001',true);
-- 0253 seeds a Main agent's morning brief by default; these checks count the routines an import makes, so they start from an
-- agent with no seeded row (the seed has its own test).
do $$ begin
  if to_regclass('atum_private.agent_routine_seed_settings') is not null then
    update atum_private.agent_routine_seed_settings set enabled=false where agent is null;
    delete from atum_private.agent_routines;
    delete from atum_private.agent_routine_seeds;
  end if;
end $$;

select has_table('atum_private','agent_routine_imports','import receipts are private platform state');
select has_table('atum_private','agent_routine_import_items','per-job import records are private platform state');
select has_function('atum','cloud_controller_agent_routine_import',array['uuid','uuid','text','jsonb'],'the controller import RPC exists');
select ok(has_function_privilege('service_role','atum.cloud_controller_agent_routine_import(uuid,uuid,text,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_controller_agent_routine_import(uuid,uuid,text,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.agent_routine_import_enable_on_clear()','EXECUTE')
    and not has_table_privilege('service_role','atum_private.agent_routine_imports','SELECT')
    and not has_table_privilege('service_role','atum_private.agent_routine_import_items','SELECT'),
  'only service composition reaches the import; receipts and the trigger stay private');

create function pg_temp.imp(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent_routine_import(current_setting('r.controller')::uuid,
    current_setting('f.executor')::uuid,repeat('c',64),p_input);
$$;
create function pg_temp.cmd(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent_routine_command(current_setting('r.controller')::uuid,
    current_setting('f.executor')::uuid,repeat('c',64),p_input);
$$;
create function pg_temp.inventory(p_generation integer,p_schedules jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent_routine_inventory(current_setting('r.controller')::uuid,
    current_setting('f.executor')::uuid,repeat('c',64),
    jsonb_build_object('profile','atum.controller-routine-inventory/1','generation',p_generation,'schedules',p_schedules));
$$;
create function pg_temp.draft(p_job text,p_hour integer default 8,p_enable boolean default false) returns jsonb language sql as $$
  select jsonb_build_object('homeJobId',p_job,'title','Job '||p_job,'instruction','Do '||p_job||'.',
    'schedule',jsonb_build_object('kind','daily','hour',p_hour,'minute',0),'timezone','Asia/Ho_Chi_Minh',
    'notifications',true,'enableOnClear',p_enable);
$$;
create function pg_temp.req(p_id text,p_generation integer,p_jobs jsonb) returns jsonb language sql as $$
  select jsonb_build_object('profile','atum.agent-routine-command/1','operation','import',
    'requestId',p_id,'generation',p_generation,'jobs',p_jobs);
$$;
select set_config('r.unsupported',$$Atum's cloud does not run a schedule more often than once an hour.$$,true);
create function pg_temp.unsupported(p_job text) returns jsonb language sql as $$
  select jsonb_build_object('homeJobId',p_job,'title','Poll '||p_job,'unsupportedReason',current_setting('r.unsupported'));
$$;

-- A home that still holds two live jobs: the list is read-only for the agent.
select pg_temp.inventory(5,'[{"scheduleId":"job_a","definitionDigest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},{"scheduleId":"job_b","definitionDigest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]'::jsonb);
select is(pg_temp.cmd(jsonb_build_object('profile','atum.agent-routine-command/1','operation','create',
  'requestId','22800000-0000-4000-8000-000000000a01','title','Blocked','instruction','y',
  'schedule','{"kind":"daily","hour":8,"minute":0}'::jsonb,'timezone','UTC','enabled',true,'notifications',true))->>'reason',
  'legacy_schedules_present','before the import a chat-made task is refused by the legacy gate');

-- 1. A mixed import: two routines and one unsupported job, paused, with a receipt, while the gate is still present.
create temporary table i1 as select pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b01',5,
  jsonb_build_array(pg_temp.draft('job_a'),pg_temp.draft('job_b',9),pg_temp.unsupported('job_c')))) r;
select ok((select r->>'profile'='atum.agent-routine-command-result/1' and r->>'operation'='import'
    and (r->>'generation')::bigint=5 and jsonb_array_length(r->'imported')=2 and jsonb_array_length(r->'skipped')=1
    and r->'skipped'->0->>'homeJobId'='job_c' and r->'skipped'->0->>'reason'='unsupported'
    and r->'skipped'->0->>'note'=current_setting('r.unsupported')
    and not (r ? 'outcome') from i1),'the import answers the closed form: imported ids and the skipped job with its reason');
select is((select count(*) from atum_private.agent_routines),2::bigint,'only supported jobs become routines');
select ok((select bool_and(not enabled and revision=1 and next_run_at is not null and manual_run_at is null) from atum_private.agent_routines),
  'every imported routine is paused with its next run computed for when it is turned on');
select ok((select r.title='Job job_a' and r.instruction='Do job_a.' and r.schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb
    and r.owner=current_setting('f.owner')::uuid and r.agent=current_setting('f.agent')::uuid
  from atum_private.agent_routines r where r.id=((select r->'imported'->0->>'routineId' from i1)::uuid)),
  'a routine carries the old job words and the identity of the bound agent');
select is((select count(*) from atum_private.agent_routine_imports where receipt=(select (r->>'receiptId')::uuid from i1)),1::bigint,
  'the receipt exists');
select is((select count(*) from atum_private.agent_routine_import_items),3::bigint,'one record per job, the unsupported one included');
select ok((select value->>'legacyState'='present' and (select count(*) from jsonb_array_elements(value->'routines') e where e->>'enabled'='true')=0
    from (select atum.matrix_agent_routines(current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid) value) s),
  'the owner list shows both routines paused while the gate is present');
select is((select count(*) from atum_private.cloud_occurrences),0::bigint,'importing schedules nothing to run');

-- 2. Idempotency: the same request replays; a new request over the same jobs creates nothing.
select is(pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b01',5,
  jsonb_build_array(pg_temp.draft('job_a'),pg_temp.draft('job_b',9),pg_temp.unsupported('job_c')))),(select r from i1),
  'an exact lost response replays the stored result');
create temporary table i2 as select pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b02',5,
  jsonb_build_array(pg_temp.draft('job_a'),pg_temp.draft('job_b',9),pg_temp.unsupported('job_c')))) r;
select is((select r->'imported' from i2),(select r->'imported' from i1),'a second request returns the first routine ids');
select is((select r->'skipped' from i2),(select r->'skipped' from i1),'and the same recorded skip');
select is((select count(*) from atum_private.agent_routines),2::bigint,'importing twice creates no duplicates');
select is((select count(*) from atum_private.agent_routine_import_items),3::bigint,'and no second record per job');
select isnt((select r->>'receiptId' from i2),(select r->>'receiptId' from i1),'each accepted call is its own receipt');
select is(pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b01',5,jsonb_build_array(pg_temp.draft('job_other')))),
  '{"profile":"atum.agent-routine-command-result/1","operation":"import","outcome":"refused","reason":"request_conflict"}'::jsonb,
  'the same request id with different bytes is a request_conflict');

-- 3. A stale home read is refused and stores nothing.
select is(pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b03',4,jsonb_build_array(pg_temp.draft('job_d')))),
  '{"profile":"atum.agent-routine-command-result/1","operation":"import","outcome":"refused","reason":"stale_generation"}'::jsonb,
  'a home generation older than the last inventory report is refused');
select is((select count(*) from atum_private.agent_routine_import_items where home_job='job_d'),0::bigint,'a refused import records nothing');

-- 4. Malformed requests are invalid and store nothing.
select is(pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b04',5,'[]'::jsonb)),
  '{"profile":"atum.agent-routine-command-result/1","operation":"import","outcome":"error","reason":"invalid"}'::jsonb,'no jobs is invalid');
select is(pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b05',5,jsonb_build_array(pg_temp.draft('job_d'),pg_temp.draft('job_d'))))->>'reason',
  'invalid','a repeated homeJobId in one request is invalid');
select is(pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b06',5,
  (select jsonb_agg(pg_temp.draft('job_'||g)) from generate_series(1,17) g)))->>'reason','invalid','more than 16 jobs is invalid');
select is(pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b07',5,jsonb_build_array(pg_temp.draft('job_d')||'{"cron":"0 8 * * *"}')))->>'reason',
  'invalid','a draft with a raw cron field is invalid');
select is(pg_temp.imp(jsonb_build_object('profile','atum.agent-routine-command/1','operation','import',
  'requestId','22800000-0000-4000-8000-000000000b08','generation',5,'agentPrincipal',current_setting('f.agent'),
  'jobs',jsonb_build_array(pg_temp.draft('job_d'))))->>'reason','invalid','an identity in the body is invalid');
select is((select count(*) from atum_private.agent_routines),2::bigint,'malformed requests change nothing');
select throws_ok(format($q$select atum.cloud_controller_agent_routine_import(%L::uuid,%L::uuid,repeat('d',64),%L::jsonb)$q$,
  current_setting('r.controller'),current_setting('f.executor'),pg_temp.req('22800000-0000-4000-8000-000000000b09',5,jsonb_build_array(pg_temp.draft('job_d')))),
  'P0001','matrix_denied','a wrong controller credential is denied');

-- 5. A draft the authority rejects is a recorded, final skip; the others in the call still import.
create temporary table i5 as select pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b10',6,
  jsonb_build_array(pg_temp.draft('job_e'),(pg_temp.draft('job_f')||'{"timezone":"Nowhere/Land"}'::jsonb)))) r;
select ok((select jsonb_array_length(r->'imported')=1 and r->'skipped'->0->>'homeJobId'='job_f' and r->'skipped'->0->>'reason'='invalid' from i5),
  'a draft that is not a valid routine is skipped as invalid while its neighbour imports');
select is((select outcome from atum_private.agent_routine_import_items where home_job='job_f'),'invalid','the invalid skip is recorded');
select is((select jsonb_array_length(r->'imported') from (select pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b11',6,
  jsonb_build_array(pg_temp.draft('job_f')))) r) s),0,'an invalid job is final: it is not retried into a routine');

-- 6. Atomic: a failure on any job rolls back the whole call.
create function pg_temp.boom() returns trigger language plpgsql as $$ begin
  if new.home_job='job_boom' then raise exception 'boom'; end if; return new; end $$;
create trigger boom before insert on atum_private.agent_routine_import_items for each row execute function pg_temp.boom();
do $$ begin
  begin
    perform pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b12',6,jsonb_build_array(pg_temp.draft('job_g'),pg_temp.draft('job_boom'))));
  exception when others then perform set_config('r.boom',sqlerrm,true); end;
end $$;
select is(current_setting('r.boom'),'boom','the failing call raised');
select is((select count(*) from atum_private.agent_routines where title='Job job_g'),0::bigint,'no routine of a failed call survives');
select is((select count(*) from atum_private.agent_routine_imports where request='22800000-0000-4000-8000-000000000b12'),0::bigint,
  'and no receipt');
drop trigger boom on atum_private.agent_routine_import_items;
create temporary table i6 as select pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b12',6,
  jsonb_build_array(pg_temp.draft('job_g'),pg_temp.draft('job_boom')))) r;
select is((select jsonb_array_length(r->'imported') from i6),2,'the same request after the fault imports cleanly (restart resumes)');

-- 7. Enable-on-clear. Three flagged jobs and one unflagged: while the home is not clear nothing changes.
create temporary table i7 as select pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b13',7,
  jsonb_build_array(pg_temp.draft('flag_on',10,true),pg_temp.draft('flag_edited',11,true),pg_temp.draft('flag_off',12,false),
    jsonb_build_object('homeJobId','flag_past','title','Past one-shot','instruction','Old.',
      'schedule','{"kind":"once","runAt":"2020-01-01T00:00:00Z"}'::jsonb,'timezone','UTC','notifications',true,'enableOnClear',true)))) r;
select pg_temp.inventory(7,'[{"scheduleId":"job_a","definitionDigest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb);
select is((select count(*) from atum_private.agent_routines where enabled),0::bigint,'a home that is not clear enables nothing');
-- the owner edits one flagged routine before the home clears: their edit wins.
select atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,
  jsonb_build_object('operation','update','requestId','22800000-0000-4000-8000-000000000c01',
    'routineId',(select e->>'routineId' from i7,jsonb_array_elements(r->'imported') e where e->>'homeJobId'='flag_edited'),
    'expectedRevision',1,'title','Edited by owner','instruction','Edited.','schedule','{"kind":"daily","hour":11,"minute":0}'::jsonb,
    'timezone','Asia/Ho_Chi_Minh','enabled',false,'notifications',true));
select pg_temp.inventory(8,'[]'::jsonb);
select ok((select enabled and revision=2 and next_run_at>clock_timestamp() from atum_private.agent_routines
    where id=(select (e->>'routineId')::uuid from i7,jsonb_array_elements(r->'imported') e where e->>'homeJobId'='flag_on')),
  'when the home reports clear, a flagged untouched routine is enabled with a fresh next run (one revision)');
select ok((select not enabled and revision=2 from atum_private.agent_routines
    where id=(select (e->>'routineId')::uuid from i7,jsonb_array_elements(r->'imported') e where e->>'homeJobId'='flag_edited')),
  'a routine the owner edited is left exactly as they left it');
select ok((select not enabled and revision=1 from atum_private.agent_routines
    where id=(select (e->>'routineId')::uuid from i7,jsonb_array_elements(r->'imported') e where e->>'homeJobId'='flag_off')),
  'an unflagged routine stays paused: the owner picks');
select ok((select not enabled from atum_private.agent_routines
    where id=(select (e->>'routineId')::uuid from i7,jsonb_array_elements(r->'imported') e where e->>'homeJobId'='flag_past')),
  'a one-shot whose time has passed cannot be enabled and stays as history');
select is((select count(*) from atum_private.agent_routine_import_items where enable_on_clear),0::bigint,'every flag is spent after the clear');
-- the flag is spent: pausing then re-clearing never re-enables.
select atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,
  jsonb_build_object('operation','update','requestId','22800000-0000-4000-8000-000000000c02',
    'routineId',(select e->>'routineId' from i7,jsonb_array_elements(r->'imported') e where e->>'homeJobId'='flag_on'),
    'expectedRevision',2,'title','Job flag_on','instruction','Do flag_on.','schedule','{"kind":"daily","hour":10,"minute":0}'::jsonb,
    'timezone','Asia/Ho_Chi_Minh','enabled',false,'notifications',true));
select pg_temp.inventory(9,'[]'::jsonb);
select ok((select not enabled from atum_private.agent_routines
    where id=(select (e->>'routineId')::uuid from i7,jsonb_array_elements(r->'imported') e where e->>'homeJobId'='flag_on')),
  'a spent flag never re-enables a routine the owner paused');

-- 8. After the home is clear, a chat-made task succeeds and sits beside the imported rows.
select is(pg_temp.cmd(jsonb_build_object('profile','atum.agent-routine-command/1','operation','create',
  'requestId','22800000-0000-4000-8000-000000000c03','title','From chat','instruction','Remind me.',
  'schedule','{"kind":"daily","hour":8,"minute":0}'::jsonb,'timezone','UTC','enabled',true,'notifications',true))->'routine'->>'title',
  'From chat','once the home is clear the agent can add a task');

-- 9. Quota: imports fill to 64; the rest are not recorded and import after room is made.
delete from atum_private.agent_routines;
delete from atum_private.agent_routine_import_items; delete from atum_private.agent_routine_imports;
insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,enabled,notifications,next_run_at)
  select current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,current_setting('f.agent')::uuid,
    'Filler '||g,'Filler.','{"kind":"daily","hour":8,"minute":0}','UTC',false,false,null from generate_series(1,63) g;
create temporary table i9 as select pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b14',9,
  jsonb_build_array(pg_temp.draft('q_one'),pg_temp.draft('q_two')))) r;
select ok((select jsonb_array_length(r->'imported')=1 and r->'skipped'->0->>'homeJobId'='q_two' and r->'skipped'->0->>'reason'='quota' from i9),
  'the 64th routine imports and the next job is a quota skip');
select is((select count(*) from atum_private.agent_routine_import_items where home_job='q_two'),0::bigint,'a quota skip is not recorded');
delete from atum_private.agent_routines where title like 'Filler 1%';
select is((select jsonb_array_length(r->'imported') from (select pg_temp.imp(pg_temp.req('22800000-0000-4000-8000-000000000b15',9,
  jsonb_build_array(pg_temp.draft('q_two')))) r) s),1,'a quota-skipped job imports on a later call once there is room');

select * from finish();
rollback;
