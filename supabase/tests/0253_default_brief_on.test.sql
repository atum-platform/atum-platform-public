-- 0253 the morning brief is ON by default for every Main agent, in the owner's language, with an idempotent backfill.
begin;
-- Exercise the morning-brief contract independently of later default templates.
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='weekly_roundup';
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
update atum.assistants set is_default=true where id=current_setting('r.assistant')::uuid;
-- the fixture's enrollment may already have seeded this agent under the default gate; start from no seeded row.
delete from atum_private.agent_routines;
delete from atum_private.agent_routine_seeds;
select set_config('r.current_0273',
  (to_regprocedure('atum_private.hoi_tham_instruction_v2(text)') is not null)::text,true);

select has_function('atum_private','hoi_tham_instruction',array['text'],'the brief prompt is one server-owned function');
select has_function('atum_private','agent_routine_seed_backfill',array['integer'],'the backfill exists');
select ok(not has_function_privilege('service_role','atum_private.agent_routine_seed_backfill(integer)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.agent_routine_seed_backfill(integer)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.hoi_tham_instruction(text)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.ensure_default_routines(uuid)','EXECUTE'),
  'the seeder, its prompt and the backfill stay private');
select is((select enabled from atum_private.agent_routine_seed_settings where seed_key='hoi_tham' and agent is null),
  true,'0253 turns the default gate ON');

-- ---- the prompt (behaviour contract, not a snapshot of the words) ----
select ok(atum_private.hoi_tham_instruction('vi') like '[Bản tin sáng · việc định kỳ]%'
    and atum_private.hoi_tham_instruction('en') like '[Morning brief · scheduled task]%'
    and atum_private.hoi_tham_instruction('vi')<>atum_private.hoi_tham_instruction('en'),
  'there is one Vietnamese and one English prompt');
select ok((select bool_and(i=btrim(i) and char_length(i) between 1 and 20000 and octet_length(i)<=65536 and i !~ '[\x00\x0B\x0C\x7F]')
    from (values(atum_private.hoi_tham_instruction('vi')),(atum_private.hoi_tham_instruction('en'))) v(i)),
  'both prompts satisfy the routine instruction constraint');
select ok((select bool_and(i like '%atum_google%' and i like '%"action":"status"%'
      and i like '%"action":"agenda"%' and i like '%"action":"search_mail"%' and i like '%"action":"read_thread"%'
      and i like '%atum_chats%' and i like '%"op":"list"%' and i like '%"op":"read"%' and i like '%[SILENT]%')
    from (values(atum_private.hoi_tham_instruction('vi')),(atum_private.hoi_tham_instruction('en'))) v(i)),
  'both prompts name only the live read tools and their exact read operations');
select ok((select bool_and(i like '%"unreadOnly":true%' and i like '%"sinceMs":CUTOFF%' and i like '%86,400,000%'
      and i not like '%"sinceMs":86400000%' and i like '%"limit":40%' and i like '%encrypted=true%'
      and i like '%text=null%' and i like '%notifications%' and i like '%lastAt%')
    from (values(atum_private.hoi_tham_instruction('vi')),(atum_private.hoi_tham_instruction('en'))) v(i)),
  'both prompts require an absolute previous-24h cutoff, bounded reads and metadata-only encrypted rooms');
select ok(atum_private.hoi_tham_instruction('vi') like '%tối đa 5 phòng%người, nhóm, trợ lý và bot%'
    and atum_private.hoi_tham_instruction('en') like '%at most 5 relevant unread rooms%people, groups, assistants and bots%',
  'both prompts retain at most five relevant unread rooms across every owner room kind');
select ok((select bool_and(i not ilike '%atum_recall%' and i not ilike '%brain.retrieve%' and i not ilike '%gbrain%'
      and i not like '%"action":"send_email"%' and i not like '%"action":"create_event"%'
      and i not like '%"action":"update_event"%' and i not like '%"op":"send"%' and i not like '%send_message%')
    from (values(atum_private.hoi_tham_instruction('vi')),(atum_private.hoi_tham_instruction('en'))) v(i)),
  'the prompt has no parked brain path and no send or write tool action');
select ok(atum_private.hoi_tham_instruction('vi') like '%âm thầm bỏ mục đó%không nói "không có thư/chat"%'
    and atum_private.hoi_tham_instruction('en') like '%silently omit that item%do not say there is no mail or chat%',
  'a failed or unavailable source is omitted without being reported as an empty source');
select ok((select provolatile='i' from pg_proc where oid='atum_private.hoi_tham_instruction(text)'::regprocedure),
  'the source instructions stay static for every occurrence');
select is(atum_private.hoi_tham_instruction('de'),atum_private.hoi_tham_instruction('en'),'an unknown language falls back to English');

-- ---- seeding by language ----
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),
  case when current_setting('r.current_0273')::boolean then 0 else 1 end,
  'no-zone behavior matches the installed seed generation');
select ok(case when current_setting('r.current_0273')::boolean then
    not exists(select 1 from atum_private.agent_routines)
      and not exists(select 1 from atum_private.agent_routine_seeds)
  else (select r.title='Hỏi thăm' and r.timezone='Asia/Ho_Chi_Minh'
      and r.schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb
      and r.enabled and r.notifications and r.instruction=atum_private.hoi_tham_instruction('vi')
    from atum_private.agent_routines r) end,
  '0253 falls back historically while current 0273 defers without a receipt');
select ok(case when current_setting('r.current_0273')::boolean then
    jsonb_array_length((atum.matrix_agent_routines(current_setting('f.owner')::uuid,
      current_setting('r.assistant')::uuid))->'routines')=0
  else ((atum.matrix_agent_routines(current_setting('f.owner')::uuid,
      current_setting('r.assistant')::uuid))->'routines'->0->>'title')='Hỏi thăm' end,
  'the owner routine list reflects the installed no-zone policy');

delete from atum_private.agent_routines; delete from atum_private.agent_routine_seeds;
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,'America/Los_Angeles');
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),
  case when current_setting('r.current_0273')::boolean then 0 else 1 end,
  'an owner abroad is seeded exactly once by the installed call site');
select ok((select r.title='Morning brief' and r.timezone='America/Los_Angeles'
    and r.instruction=pg_temp.seed_prompt('en')
    and r.schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb from atum_private.agent_routines r),
  'the English brief runs at 08:00 in the owner zone');
delete from atum_private.agent_routines; delete from atum_private.agent_routine_seeds;
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,'Asia/Saigon');
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),
  case when current_setting('r.current_0273')::boolean then 0 else 1 end,'Asia/Saigon seeds exactly once');
select ok((select instruction=pg_temp.seed_prompt('vi') from atum_private.agent_routines),
  'Asia/Saigon receives the installed prompt generation');
-- an English-titled brief the owner made by hand is adopted, not duplicated. The controller's clear inventory (which itself seeds
-- under the default gate) opens the list for writes; then the seed is removed so the hand-made row is the only one.
select atum.cloud_controller_agent_routine_inventory(
  '16100000-0000-4000-8000-000000000001'::uuid,current_setting('f.executor')::uuid,repeat('c',64),
  jsonb_build_object('profile','atum.controller-routine-inventory/1','generation',2,'schedules','[]'::jsonb));
delete from atum_private.agent_routines; delete from atum_private.agent_routine_seeds;
create temporary table by_hand as select atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,
  current_setting('r.assistant')::uuid,jsonb_build_object('operation','create',
    'requestId','22800000-0000-4000-8000-000000000071','title','Morning brief','instruction','By hand.',
    'schedule','{"kind":"daily","hour":7,"minute":30}'::jsonb,'timezone','Asia/Saigon','enabled',true,'notifications',true)) r;
select is(atum_private.ensure_default_routines(current_setting('f.agent')::uuid),0,'an owner-made Morning brief is adopted');
select ok((select count(*)=1 from atum_private.agent_routines) and (select s.routine=(select (r->'routine'->>'id')::uuid from by_hand)
    from atum_private.agent_routine_seeds s where s.agent=current_setting('f.agent')::uuid),'and never duplicated');
delete from atum_private.agent_routines; delete from atum_private.agent_routine_seeds;
delete from atum_private.owner_time_zones;

-- ---- backfill: two more accounts, one Main agent each, plus one non-Main agent ----
select set_config('b.owner2',atum.matrix_resolve_principal('https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X5A')->>'principal',true);
select set_config('b.agent2',atum.matrix_assign_agent(current_setting('b.owner2')::uuid,'https://authority.test/','brief-agent-2','@brief-agent-2:authority.test')::text,true);
select set_config('b.owner3',atum.matrix_resolve_principal('https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X5B')->>'principal',true);
select set_config('b.agent3',atum.matrix_assign_agent(current_setting('b.owner3')::uuid,'https://authority.test/','brief-agent-3','@brief-agent-3:authority.test')::text,true);
update atum.assistants set is_default=true where principal in (current_setting('b.agent2')::uuid,current_setting('b.agent3')::uuid);
-- Make accepted zones available without letting the current owner-zone trigger
-- pre-empt the explicit bounded-backfill assertions below.
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='hoi_tham' and agent is null;
select atum.owner_time_zone_report(current_setting('b.owner2')::uuid,'Asia/Ho_Chi_Minh');
select atum.owner_time_zone_report(current_setting('b.owner3')::uuid,'America/Los_Angeles');
update atum_private.agent_routine_seed_settings set enabled=true where seed_key='hoi_tham' and agent is null;
-- the fixture's own agent is demoted so the count below is exactly the two backfill accounts
update atum.assistants set is_default=false,display_name='Side agent' where principal=current_setting('f.agent')::uuid;

select throws_ok($$select atum_private.agent_routine_seed_backfill(0)$$,'matrix_invalid','a zero limit is refused');
select is(atum_private.agent_routine_seed_backfill(1),1,'a batch of one seeds one account');
select is(atum_private.agent_routine_seed_backfill(200),1,'the next run seeds only the remaining account');
select is(atum_private.agent_routine_seed_backfill(200),0,'a third run seeds nothing: the backfill is idempotent');
select is((select count(*) from atum_private.agent_routines where title in ('Hỏi thăm','Morning brief')),2::bigint,'one brief per Main agent');
select is((select count(*) from atum_private.agent_routine_seeds),2::bigint,'one receipt per Main agent');
select ok(not exists(select 1 from atum_private.agent_routines where agent=current_setting('f.agent')::uuid),'a non-Main agent got no brief');

-- an owner who deleted the brief never gets it back, from the backfill or from an inventory write.
delete from atum_private.agent_routines where agent=current_setting('b.agent2')::uuid;
select is(atum_private.agent_routine_seed_backfill(200),0,'a deleted brief is not re-created by the backfill');
select is(atum_private.ensure_default_routines(current_setting('b.agent2')::uuid),0,'nor by a direct ensure');
select ok(not exists(select 1 from atum_private.agent_routines where agent=current_setting('b.agent2')::uuid),'it stays deleted');

-- the per-agent switch beats the default: an account that is switched off is skipped by the backfill.
delete from atum_private.agent_routine_seeds; delete from atum_private.agent_routines;
insert into atum_private.agent_routine_seed_settings(seed_key,agent,enabled) values('hoi_tham',current_setting('b.agent3')::uuid,false);
select is(atum_private.agent_routine_seed_backfill(200),1,'the backfill skips an account switched off');
select ok(not exists(select 1 from atum_private.agent_routines where agent=current_setting('b.agent3')::uuid),'and the switched-off agent has no brief');
delete from atum_private.agent_routine_seed_settings where agent is not null;

-- the gate OFF stops everything new and leaves seeded rows alone.
delete from atum_private.agent_routine_seeds; delete from atum_private.agent_routines;
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='hoi_tham' and agent is null;
select is(atum_private.agent_routine_seed_backfill(200),0,'with the default OFF the backfill seeds nothing');
update atum_private.agent_routine_seed_settings set enabled=true where seed_key='hoi_tham' and agent is null;

-- ---- a new account is seeded by the ordinary call sites, with no operator step ----
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='hoi_tham' and agent is null;
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,'Asia/Ho_Chi_Minh');
update atum.assistants set is_default=true where principal=current_setting('f.agent')::uuid;
delete from atum_private.agent_routine_seeds; delete from atum_private.agent_routines;
update atum_private.agent_routine_seed_settings set enabled=true where seed_key='hoi_tham' and agent is null;
select atum.cloud_controller_agent_routine_inventory(
  '16100000-0000-4000-8000-000000000001'::uuid,current_setting('f.executor')::uuid,repeat('c',64),
  jsonb_build_object('profile','atum.controller-routine-inventory/1','generation',3,'schedules','[]'::jsonb));
select is((select count(*) from atum_private.agent_routines where agent=current_setting('f.agent')::uuid and enabled),1::bigint,
  'an inventory write for a new account seeds its brief with the shipped defaults');

select * from finish();
rollback;
