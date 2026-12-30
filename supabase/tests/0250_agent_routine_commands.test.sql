-- 0250 agent routine commands (atum.agent-routines/1.2) and the default-routine seed.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.seed_prompt(p_locale text) returns text language plpgsql as $$
declare v_name name; v_prompt text;
begin
  select p.proname into v_name from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='atum_private' and p.proname~'^hoi_tham_instruction_v[0-9]+$'
      and p.pronargs=1 and p.proargtypes='25'::oidvector
    order by substring(p.proname from '_v([0-9]+)$')::integer desc limit 1;
  if v_name is null then v_name:='hoi_tham_instruction'; end if;
  execute format('select atum_private.%I($1)',v_name) into v_prompt using p_locale;
  return v_prompt;
end $$;

select set_config('r.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid
    and principal=current_setting('f.agent')::uuid),true);
select set_config('r.controller','16100000-0000-4000-8000-000000000001',true);
-- Exercise the hoi_tham gate independently of later default templates.
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='weekly_roundup';
-- 0253 seeds a Main agent's brief by default, including while the fixture enrolls it; start from an agent with no seeded row.
do $$ begin
  delete from atum_private.agent_routines;
  delete from atum_private.agent_routine_seeds;
end $$;

select has_table('atum_private','agent_routine_seeds','seed receipts are private platform state');
select has_table('atum_private','agent_routine_seed_settings','the seed gate is private platform state');
select has_function('atum','cloud_controller_agent_routine_command',array['uuid','uuid','text','jsonb'],
  'the controller command RPC exists');
select ok(has_function_privilege('service_role','atum.cloud_controller_agent_routine_command(uuid,uuid,text,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_controller_agent_routine_command(uuid,uuid,text,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.ensure_default_routines(uuid)','EXECUTE')
    and not has_table_privilege('service_role','atum_private.agent_routine_seeds','SELECT')
    and not has_table_privilege('service_role','atum_private.agent_routine_seed_settings','SELECT'),
  'only service composition reaches the command; seed state and the seeder stay private');
select ok(exists(select 1 from atum_private.agent_routine_seed_settings where seed_key='hoi_tham' and agent is null),
  'the default seed gate row exists');
-- 0253 turns the default gate ON; these checks choose the gate they exercise instead of reading the shipped default.
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='hoi_tham' and agent is null;

-- Helpers: one command call as the authenticated controller of the fixture executor.
create function pg_temp.cmd(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent_routine_command(current_setting('r.controller')::uuid,
    current_setting('f.executor')::uuid,repeat('c',64),p_input);
$$;
create function pg_temp.inventory(p_generation integer,p_schedules jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent_routine_inventory(current_setting('r.controller')::uuid,
    current_setting('f.executor')::uuid,repeat('c',64),
    jsonb_build_object('profile','atum.controller-routine-inventory/1','generation',p_generation,'schedules',p_schedules));
$$;

-- Nothing seeds while the gate is OFF, even for a Main agent whose inventory is written.
update atum.assistants set is_default=true where id=current_setting('r.assistant')::uuid;
select pg_temp.inventory(7,'[]'::jsonb);
select is((select count(*) from atum_private.agent_routine_seeds),0::bigint,'a gate that is OFF seeds nothing on an inventory write');
select is((select count(*) from atum_private.agent_routines),0::bigint,'a gate that is OFF creates no routine');

-- list: identity-free result, the owner's gate state, no invented routines.
select is(pg_temp.cmd('{"profile":"atum.agent-routine-command/1","operation":"list"}')-'serverTime',
  '{"profile":"atum.agent-routine-command-result/1","operation":"list","legacyState":"clear","routines":[]}'::jsonb,
  'list returns the closed list result for the bound agent only');
select ok((pg_temp.cmd('{"profile":"atum.agent-routine-command/1","operation":"list"}')->>'serverTime')::bigint>0,
  'list carries the server clock');

-- create through the command lands in the owner's own list (one table, one authority).
select set_config('r.req1','22800000-0000-4000-8000-000000000041',true);
create temporary table c_create as select pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','create','requestId',current_setting('r.req1'),
  'title','Morning brief','instruction','Summarize my priorities.',
  'schedule','{"kind":"daily","hour":8,"minute":0}'::jsonb,'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)) r;
select set_config('r.id',(select r->'routine'->>'id' from c_create),true);
select ok((select r->>'profile'='atum.agent-routine-command-result/1' and r->>'operation'='create'
    and r->'routine'->>'title'='Morning brief' and (r->'routine'->>'revision')::bigint=1
    and r->'routine'->>'enabled'='true' and (r->'routine'->>'nextRunAt')::bigint>0
    and not (r ? 'outcome') from c_create),'create returns the closed create result with a revisioned routine');
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','create','requestId',current_setting('r.req1'),
  'title','Morning brief','instruction','Summarize my priorities.',
  'schedule','{"kind":"daily","hour":8,"minute":0}'::jsonb,'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)),
  (select r from c_create),'an exact lost response replays the original result');
select is((select count(*) from atum_private.agent_routines where id=current_setting('r.id')::uuid),1::bigint,
  'replay never duplicates the routine');
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','create','requestId',current_setting('r.req1'),
  'title','Changed','instruction','Summarize my priorities.',
  'schedule','{"kind":"daily","hour":8,"minute":0}'::jsonb,'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)),
  '{"profile":"atum.agent-routine-command-result/1","operation":"create","outcome":"refused","reason":"request_conflict"}'::jsonb,
  'the same request ID with different bytes is a request_conflict result');
select ok((select value->'routines'->0->>'id'=current_setting('r.id')
    from (select atum.matrix_agent_routines(current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid) value) s),
  'the owner list sees the routine the agent created');
select ok((select owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid
    and assistant=current_setting('r.assistant')::uuid from atum_private.agent_routines
    where id=current_setting('r.id')::uuid),'identity was derived from the executor binding');

-- the owner edits through the owner route; the agent's stale edit is a revision_conflict with the current revision.
select atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,
  jsonb_build_object('operation','update','requestId','22800000-0000-4000-8000-000000000051',
    'routineId',current_setting('r.id'),'expectedRevision',1,'title','Owner brief','instruction','Owner text.',
    'schedule','{"kind":"daily","hour":9,"minute":30}'::jsonb,'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true));
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','update','requestId','22800000-0000-4000-8000-000000000042',
  'routineId',current_setting('r.id'),'expectedRevision',1,'title','Stale','instruction','Stale text.',
  'schedule','{"kind":"daily","hour":8,"minute":0}'::jsonb,'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)),
  '{"profile":"atum.agent-routine-command-result/1","operation":"update","outcome":"refused","reason":"revision_conflict","revision":2}'::jsonb,
  'a stale agent edit surfaces revision_conflict with the owner edit current revision');
select is((select title from atum_private.agent_routines where id=current_setting('r.id')::uuid),'Owner brief',
  'a conflicted edit changes nothing');

-- pause / resume are full-replacement updates; list shows the owner-visible state.
create temporary table c_pause as select pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','update','requestId','22800000-0000-4000-8000-000000000043',
  'routineId',current_setting('r.id'),'expectedRevision',2,'title','Owner brief','instruction','Owner text.',
  'schedule','{"kind":"daily","hour":9,"minute":30}'::jsonb,'timezone','Asia/Ho_Chi_Minh','enabled',false,'notifications',true)) r;
select ok((select r->>'operation'='update' and r->'routine'->>'enabled'='false'
  and (r->'routine'->>'revision')::bigint=3 and r->'routine'->>'nextRunAt' is null from c_pause),
  'pause is an update with enabled=false and no next run');
select is((select jsonb_array_length(pg_temp.cmd('{"profile":"atum.agent-routine-command/1","operation":"list"}')->'routines')),1,
  'list returns the owner-visible routine ids');
create temporary table c_resume as select pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','update','requestId','22800000-0000-4000-8000-000000000044',
  'routineId',current_setting('r.id'),'expectedRevision',3,'title','Owner brief','instruction','Owner text.',
  'schedule','{"kind":"daily","hour":9,"minute":30}'::jsonb,'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)) r;
select ok((select r->'routine'->>'enabled'='true' and (r->'routine'->>'nextRunAt')::bigint>0 from c_resume),
  'resume re-arms the next run');

-- run now / not_found / delete + replay.
create temporary table c_run as select pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','run','requestId','22800000-0000-4000-8000-000000000045',
  'routineId',current_setting('r.id'),'expectedRevision',4)) r;
select ok((select r->>'operation'='run' and (r->'routine'->>'revision')::bigint=4 from c_run),
  'run returns the routine without a definition revision');
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','run','requestId','22800000-0000-4000-8000-000000000046',
  'routineId','22800000-0000-4000-8000-0000000000ff','expectedRevision',1)),
  '{"profile":"atum.agent-routine-command-result/1","operation":"run","outcome":"refused","reason":"not_found"}'::jsonb,
  'an unknown routine is a not_found result');
create temporary table c_delete as select pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','delete','requestId','22800000-0000-4000-8000-000000000047',
  'routineId',current_setting('r.id'),'expectedRevision',4)) r;
select is((select r from c_delete),jsonb_build_object('profile','atum.agent-routine-command-result/1','operation','delete',
  'outcome','deleted','routineId',current_setting('r.id'),'revision',4),'delete returns the closed delete result');
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','delete','requestId','22800000-0000-4000-8000-000000000047',
  'routineId',current_setting('r.id'),'expectedRevision',4)),(select r from c_delete),
  'a lost delete response replays after the definition is gone');

-- interval: valid per the 1.1 type, not activated: refused with its reason, nothing stored.
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','create','requestId','22800000-0000-4000-8000-000000000048',
  'title','Every six hours','instruction','Check the queue.','schedule','{"kind":"interval","everyHours":6}'::jsonb,
  'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)),
  '{"profile":"atum.agent-routine-command-result/1","operation":"create","outcome":"refused","reason":"unsupported_schedule"}'::jsonb,
  'an interval create is refused as unsupported_schedule, not invalid and not dropped');
select is((select count(*) from atum_private.agent_routines),0::bigint,'an unsupported schedule stores nothing');
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','update','requestId','22800000-0000-4000-8000-000000000049',
  'routineId',current_setting('r.id'),'expectedRevision',1,'title','x','instruction','y',
  'schedule','{"kind":"interval","everyHours":8760}'::jsonb,'timezone','UTC','enabled',true,'notifications',true))->>'reason',
  'unsupported_schedule','an interval update is refused the same way');
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','create','requestId','22800000-0000-4000-8000-00000000004a',
  'title','Zero','instruction','y','schedule','{"kind":"interval","everyHours":0}'::jsonb,'timezone','UTC','enabled',true,
  'notifications',true)),
  '{"profile":"atum.agent-routine-command-result/1","operation":"create","outcome":"error","reason":"invalid"}'::jsonb,
  'a malformed interval is invalid');

-- closed shapes: identity, raw cron, foreign profile, unknown field never reach the authority.
select is(pg_temp.cmd('{"profile":"atum.agent-routine-command/1","operation":"list","agentPrincipal":"22800000-0000-4000-8000-000000000002"}'),
  '{"profile":"atum.agent-routine-command-result/1","operation":"list","outcome":"error","reason":"invalid"}'::jsonb,
  'a list that names an identity is invalid');
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','create','requestId','22800000-0000-4000-8000-00000000004b',
  'title','Raw','instruction','y','schedule','{"kind":"daily","hour":8,"minute":0}'::jsonb,'timezone','UTC',
  'enabled',true,'notifications',true,'cron','0 8 * * *'))->>'reason','invalid','raw cron is invalid');
select throws_ok($q$select pg_temp.cmd('{"profile":"atum.agent-routine-command/2","operation":"list"}')$q$,
  'P0001','matrix_invalid','a foreign profile is rejected');
select throws_ok(format($q$select atum.cloud_controller_agent_routine_command(%L::uuid,%L::uuid,repeat('d',64),
  '{"profile":"atum.agent-routine-command/1","operation":"list"}')$q$,current_setting('r.controller'),current_setting('f.executor')),
  'P0001','matrix_denied','a wrong controller credential is denied before any routine is read');

-- the legacy gate: present inventory refuses create/run/enabled update but list still reports it.
select pg_temp.inventory(8,'[{"scheduleId":"legacy_brief","definitionDigest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]'::jsonb);
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','create','requestId','22800000-0000-4000-8000-00000000004c',
  'title','Blocked','instruction','y','schedule','{"kind":"daily","hour":8,"minute":0}'::jsonb,'timezone','UTC',
  'enabled',true,'notifications',true)),
  '{"profile":"atum.agent-routine-command-result/1","operation":"create","outcome":"refused","reason":"legacy_schedules_present"}'::jsonb,
  'legacy schedules refuse a create with their closed reason');
select is(pg_temp.cmd('{"profile":"atum.agent-routine-command/1","operation":"list"}')->>'legacyState','present',
  'list still reports the gate');
select pg_temp.inventory(9,'[]'::jsonb);

-- quota: 64 routines, the 65th is a quota result.
insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,enabled,notifications,next_run_at)
  select current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,current_setting('f.agent')::uuid,
    'Filler '||g,'Filler.','{"kind":"daily","hour":8,"minute":0}','UTC',false,false,null from generate_series(1,64) g;
select is(pg_temp.cmd(jsonb_build_object(
  'profile','atum.agent-routine-command/1','operation','create','requestId','22800000-0000-4000-8000-00000000004d',
  'title','One too many','instruction','y','schedule','{"kind":"daily","hour":8,"minute":0}'::jsonb,'timezone','UTC',
  'enabled',false,'notifications',false)),
  '{"profile":"atum.agent-routine-command-result/1","operation":"create","outcome":"refused","reason":"quota"}'::jsonb,
  'the 65th routine is a quota result');
delete from atum_private.agent_routines;

-- ---- seeds ----
select set_config('r.current_0273',
  (to_regprocedure('atum_private.hoi_tham_instruction_v2(text)') is not null)::text,true);
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='hoi_tham' and agent is null;
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),0,'the gate OFF seeds nothing');
-- 0250 alone owns the historical Vietnam fallback. On the current schema an
-- accepted zone is required before this explicit seed attempt.
select case when current_setting('r.current_0273')::boolean
  then atum.owner_time_zone_report(current_setting('f.owner')::uuid,'Asia/Ho_Chi_Minh') else true end;
update atum_private.agent_routine_seed_settings set enabled=true where seed_key='hoi_tham' and agent is null;
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),1,'the gate ON seeds the Main agent once');
select ok((select r.title='Hỏi thăm' and r.schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb
    and r.timezone='Asia/Ho_Chi_Minh' and r.enabled and r.notifications and r.revision=1
    and (not current_setting('r.current_0273')::boolean and r.instruction like '[Bản tin sáng · việc định kỳ]%'
      or current_setting('r.current_0273')::boolean and r.instruction=pg_temp.seed_prompt('vi'))
    and r.instruction like '%[SILENT]%'
    and r.next_run_at>clock_timestamp()
    and s.routine=r.id
  from atum_private.agent_routines r join atum_private.agent_routine_seeds s on s.agent=r.agent and s.seed_key='hoi_tham' and s.routine=r.id
    where s.agent=current_setting('f.agent')::uuid),
  'the seed is one ordinary daily 08:00 row in the default zone, linked from its receipt');
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),0,'a repeat ensure seeds nothing');
select is((select count(*) from atum_private.agent_routines),1::bigint,'repeat ensure makes one row');
select ok((select (pg_temp.cmd('{"profile":"atum.agent-routine-command/1","operation":"list"}')->'routines'->0->>'title')='Hỏi thăm'),
  'the seed is visible in the agent command list');
-- delete the seed: never re-created, receipt kept.
delete from atum_private.agent_routines;
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),0,'a deleted seed is never re-created');
select is((select count(*) from atum_private.agent_routine_seeds),1::bigint,'the receipt outlives the routine');
-- a non-Main agent is not seeded.
delete from atum_private.agent_routine_seeds;
update atum.assistants set is_default=false,display_name='Side agent' where id=current_setting('r.assistant')::uuid;
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),0,'only the Main (default) agent is seeded');
select is((select count(*) from atum_private.agent_routine_seeds),0::bigint,'a non-Main agent leaves no receipt');
-- per-agent override beats the default.
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='hoi_tham' and agent is null;
update atum.assistants set is_default=true where id=current_setting('r.assistant')::uuid;
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),0,'default OFF seeds nothing');
insert into atum_private.agent_routine_seed_settings(seed_key,agent,enabled) values('hoi_tham',current_setting('f.agent')::uuid,true);
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),1,'a per-agent ON overrides the OFF default');
delete from atum_private.agent_routines; delete from atum_private.agent_routine_seeds;
update atum_private.agent_routine_seed_settings set enabled=true where seed_key='hoi_tham' and agent is null;
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='hoi_tham' and agent=current_setting('f.agent')::uuid;
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),0,'a per-agent OFF overrides the ON default');
delete from atum_private.agent_routine_seed_settings where agent is not null;
-- adoption: a hand-made "Hỏi thăm" is adopted by id, not duplicated.
create temporary table by_hand as select atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,
  current_setting('r.assistant')::uuid,jsonb_build_object('operation','create',
    'requestId','22800000-0000-4000-8000-000000000052','title','Hỏi thăm','instruction','By hand.',
    'schedule','{"kind":"daily","hour":7,"minute":30}'::jsonb,'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)) r;
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),0,'an existing Hỏi thăm is adopted, not duplicated');
select ok((select s.routine=(select (r->'routine'->>'id')::uuid from by_hand) from atum_private.agent_routine_seeds s
    where s.agent=current_setting('f.agent')::uuid and s.seed_key='hoi_tham') and (select count(*) from atum_private.agent_routines)=1,
  'the receipt names the owner-made routine by id');
delete from atum_private.agent_routines; delete from atum_private.agent_routine_seeds;

-- call site 1: the inventory write seeds, in the owner's reported zone.
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='hoi_tham' and agent is null;
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,'America/New_York');
update atum_private.agent_routine_seed_settings set enabled=true where seed_key='hoi_tham' and agent is null;
select pg_temp.inventory(10,'[]'::jsonb);
select ok((select r.timezone='America/New_York' and r.title in ('Hỏi thăm','Morning brief') from atum_private.agent_routines r),
  'an inventory write seeds the Main agent in the owner time zone');
-- call site 2: placement (an enrollment becoming active).
delete from atum_private.agent_routines; delete from atum_private.agent_routine_seeds;
update atum_private.cloud_enrollments set state='active' where executor=current_setting('f.executor')::uuid;
select is((select count(*) from atum_private.agent_routines where title in ('Hỏi thăm','Morning brief')),1::bigint,
  'an enrollment reaching active seeds the Main agent');
-- Historical 0250 falls back; current 0273 defers without consuming a receipt.
delete from atum_private.agent_routines; delete from atum_private.agent_routine_seeds;
update atum_private.owner_time_zones set zone='Not/A_Zone' where owner=current_setting('f.owner')::uuid;
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),
  case when current_setting('r.current_0273')::boolean then 0 else 1 end,
  'unknown-zone behavior matches the installed seed generation');
select ok(case when current_setting('r.current_0273')::boolean then
    not exists(select 1 from atum_private.agent_routines)
      and not exists(select 1 from atum_private.agent_routine_seeds)
  else (select timezone='Asia/Ho_Chi_Minh' from atum_private.agent_routines) end,
  '0250 falls back historically while 0273 defers without a receipt');

select * from finish();
rollback;
