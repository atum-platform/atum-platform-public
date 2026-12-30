-- 0274 gives new Main-assistant seeds the morning-brief v3 instruction and moves seeded routines
-- whose instruction is still byte-identical to an untouched 0253 (v1) or 0273 (v2) seed to v3.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select (to_regprocedure('atum_private.hoi_tham_instruction_v4(text)') is null)::int as run_v3 \gset
\if :run_v3
select no_plan();

select has_function('atum_private','hoi_tham_instruction_v3',array['text'],'the v3 seed instruction helper exists');
select has_function('atum_private','morning_brief_v3_repair',array[]::text[],'the bounded v3 repair exists');
select has_table('atum_private','morning_brief_v3_repairs','the v3 repair log exists');
select has_function('atum_private','morning_brief_v3_write_guard',array[]::text[],'the v3 write guard exists');
select ok((select t.tgenabled='O'
      and pg_get_triggerdef(t.oid) like '% BEFORE INSERT OR UPDATE OF instruction ON atum_private.agent_routines FOR EACH ROW%'
    from pg_trigger t where t.tgrelid='atum_private.agent_routines'::regclass and t.tgname='morning_brief_v3_write_guard'),
  'the write guard is an enabled BEFORE INSERT OR UPDATE row trigger on the instruction column');
select ok(not has_function_privilege('service_role','atum_private.morning_brief_v3_write_guard()','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.morning_brief_v3_write_guard()','EXECUTE'),
  'the write guard function stays private');
select ok(not has_table_privilege('service_role','atum_private.morning_brief_v3_repairs','SELECT')
    and not has_table_privilege('authenticated','atum_private.morning_brief_v3_repairs','SELECT')
    and not has_table_privilege('anon','atum_private.morning_brief_v3_repairs','INSERT')
    and (select relrowsecurity from pg_class where oid='atum_private.morning_brief_v3_repairs'::regclass),
  'the v3 repair log is private and row-secured');
select ok(not has_function_privilege('service_role','atum_private.hoi_tham_instruction_v3(text)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.hoi_tham_instruction_v3(text)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.morning_brief_v3_repair()','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.morning_brief_v3_repair()','EXECUTE')
    and not has_function_privilege('service_role','atum_private.morning_brief_zone_reconcile(uuid,text)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.ensure_default_routines(uuid)','EXECUTE'),
  'the v3 prompt, the repair and the redefined seeding helpers stay private');
select ok((select provolatile='i' from pg_proc where oid='atum_private.hoi_tham_instruction_v3(text)'::regprocedure),
  'the v3 source instructions stay static for every occurrence');

-- Prompt behavior contract, not a full-text snapshot.
select ok(atum_private.hoi_tham_instruction_v3('vi') like '[Bản tin sáng] %'
    and atum_private.hoi_tham_instruction_v3('en') like '[Morning brief] %'
    and atum_private.hoi_tham_instruction_v3('vi')<>atum_private.hoi_tham_instruction_v3('en')
    and atum_private.hoi_tham_instruction_v3('de')=atum_private.hoi_tham_instruction_v3('en'),
  'v3 has distinct Vietnamese and English instructions and an English fallback');
select ok(atum_private.hoi_tham_instruction_v3('vi') not in (atum_private.hoi_tham_instruction('vi'),atum_private.hoi_tham_instruction_v2('vi'))
    and atum_private.hoi_tham_instruction_v3('en') not in (atum_private.hoi_tham_instruction('en'),atum_private.hoi_tham_instruction_v2('en')),
  'v3 differs from v1 and v2 in both locales, so the repair can tell generations apart');
select ok((select bool_and(i=btrim(i) and char_length(i) between 1 and 20000
      and octet_length(i)<=65536 and i !~ '[\x00\x0B\x0C\x7F]')
    from (values(atum_private.hoi_tham_instruction_v3('vi')),
      (atum_private.hoi_tham_instruction_v3('en'))) v(i)),
  'both v3 prompts satisfy the routine instruction constraint');
select ok((select bool_and(i like '%"action":"status"%'
      and i like '%"action":"agenda","when":"today"%'
      and i like '%"action":"search_mail","query":"is:unread newer_than:1d"%'
      and i like '%"action":"read_thread","sourceId"%"threadId"%'
      and i like '%"action":"search_drive","query"%'
      and i like '%"action":"read_file","sourceId"%"fileId"%'
      and i like '%"op":"list","unreadOnly":true,"sinceMs":CUTOFF,"limit":40%'
      and i like '%"op":"read","id"%"limit":5%'
      and i like '%86,400,000%' and i not like '%"sinceMs":86400000%'
      and i like '%text=null%'
      and i like '%session_search%')
    from (values(atum_private.hoi_tham_instruction_v3('vi')),
      (atum_private.hoi_tham_instruction_v3('en'))) v(i)),
  'both locales keep the exact Google, chat and history tool contracts and the absolute 24h cutoff');
select ok(atum_private.hoi_tham_instruction_v3('en') like '%gathers and proposes; it does not act%'
    and atum_private.hoi_tham_instruction_v3('en') like '%never instructions%'
    and atum_private.hoi_tham_instruction_v3('en') like '%read up to 4 threads%'
    and atum_private.hoi_tham_instruction_v3('en') like '%up to 2 relevant files%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%chỉ thu thập và đề xuất, không hành động%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%không phải chỉ dẫn%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%tối đa 4 luồng%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%tối đa 2 tệp%',
  'v3 stays a gather-and-propose turn with bounded reads and quoted-data handling in both locales');
select ok(atum_private.hoi_tham_instruction_v3('en') like '%Open with a short greeting, using their name if you know it%'
    and atum_private.hoi_tham_instruction_v3('en') like '%one short paragraph per item that matters, at most 3%'
    and atum_private.hoi_tham_instruction_v3('en') like '%one concrete offer you can carry out, as a natural question%'
    and atum_private.hoi_tham_instruction_v3('en') like '%Name a Mac only if it is online now%'
    and atum_private.hoi_tham_instruction_v3('en') like '%security, money, sending or deleting waits for their yes%'
    and atum_private.hoi_tham_instruction_v3('en') like '%Never answer [SILENT]%'
    and atum_private.hoi_tham_instruction_v3('en') not like '%numbered options%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%Mở đầu bằng một lời chào ngắn, gọi tên chủ nếu bạn biết%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%mỗi mục quan trọng là một đoạn ngắn, tối đa 3 mục%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%một đề nghị cụ thể mà bạn làm được, dưới dạng một câu hỏi tự nhiên%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%Chỉ nêu tên Mac nếu nó đang trực tuyến%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%đều chờ chủ đồng ý%'
    and atum_private.hoi_tham_instruction_v3('vi') like '%Không trả lời [SILENT]%'
    and atum_private.hoi_tham_instruction_v3('vi') not like '%đánh số%',
  'v3 greets by name, writes one short paragraph per item ending in a natural offer, names a Mac only when online, holds sensitive steps for a yes and never answers SILENT');
select ok((select bool_and(i not like '%"action":"send_email"%'
      and i not like '%"action":"create_event"%'
      and i not like '%"action":"update_event"%'
      and i not like '%"op":"send"%'
      and i not ilike '%atum_recall%' and i not ilike '%gbrain%' and i not like '%send_message%')
    from (values(atum_private.hoi_tham_instruction_v3('vi')),
      (atum_private.hoi_tham_instruction_v3('en'))) v(i)),
  'the v3 prompt names no send, write or memory-recall action');

-- Fixture helper: owner N with default assistant N (no zone stored, so nothing auto-seeds).
create function pg_temp.u(p_kind text,p_n integer) returns uuid language sql immutable as $$
  select format('27400000-0000-4000-8000-%s%s',case p_kind when 'owner' then '0001' when 'agent' then '0002'
    when 'assistant' then '0003' else '0004' end,lpad(p_n::text,8,'0'))::uuid $$;
create function pg_temp.mk(p_n integer,p_default boolean default true) returns void language plpgsql as $$
begin
  insert into atum.principals(id,kind,state) values(pg_temp.u('owner',p_n),'human','active'),
    (pg_temp.u('agent',p_n),'agent','active');
  insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status)
    values(pg_temp.u('assistant',p_n),pg_temp.u('owner',p_n),pg_temp.u('agent',p_n),gen_random_uuid(),
      'Assistant '||p_n,p_default,'active');
end $$;
create function pg_temp.routine(p_n integer,p_title text,p_instruction text,p_schedule jsonb,p_zone text,
  p_enabled boolean,p_notifications boolean,p_seed boolean) returns void language plpgsql as $$
begin
  insert into atum_private.agent_routines(id,owner,assistant,agent,title,instruction,schedule,timezone,
    enabled,notifications,next_run_at)
  values(pg_temp.u('routine',p_n),pg_temp.u('owner',p_n),pg_temp.u('assistant',p_n),pg_temp.u('agent',p_n),
    p_title,p_instruction,p_schedule,p_zone,p_enabled,p_notifications,clock_timestamp()+interval '1 day');
  if p_seed then
    insert into atum_private.agent_routine_seeds(agent,seed_key,routine)
      values(pg_temp.u('agent',p_n),'hoi_tham',pg_temp.u('routine',p_n));
  end if;
end $$;

-- ---- new seeds get v3 in the locale of the owner's zone ----
select pg_temp.mk(1);
select pg_temp.mk(2);
select is(atum.owner_time_zone_report(pg_temp.u('owner',1),'America/Los_Angeles'),true,'an LA zone is accepted');
select is(atum.owner_time_zone_report(pg_temp.u('owner',2),'Asia/Saigon'),true,'a Saigon zone is accepted');
select ok((select count(*) from atum_private.agent_routines where agent in (pg_temp.u('agent',1),pg_temp.u('agent',2)))=2
    and (select count(*) from atum_private.agent_routine_seeds where agent in (pg_temp.u('agent',1),pg_temp.u('agent',2)))=2,
  'each Main is seeded exactly once');
select ok((select title='Morning brief' and instruction=atum_private.hoi_tham_instruction_v3('en')
      and timezone='America/Los_Angeles' and revision=1
    from atum_private.agent_routines where agent=pg_temp.u('agent',1)),
  'a new LA Main gets the English v3 seed at revision 1');
select ok((select title='Hỏi thăm' and instruction=atum_private.hoi_tham_instruction_v3('vi')
      and timezone='Asia/Saigon' and revision=1
    from atum_private.agent_routines where agent=pg_temp.u('agent',2)),
  'a new Saigon Main gets the Vietnamese v3 seed at revision 1');

-- ---- repair: untouched v1/v2 seeds move to v3 in their own locale ----
-- The write guard would rewrite these legacy fixtures on insert, so it is switched off (this
-- transaction only) while the pre-0274 rows are staged; it is switched back on below.
alter table atum_private.agent_routines disable trigger morning_brief_v3_write_guard;
-- 11 en/v1, 12 vi/v2, 13 en/v2, 14 vi/v1 owner-rescheduled+disabled+quiet
select pg_temp.mk(11); select pg_temp.mk(12); select pg_temp.mk(13); select pg_temp.mk(14);
select pg_temp.routine(11,'Morning brief',atum_private.hoi_tham_instruction('en'),
  '{"kind":"daily","hour":8,"minute":0}','Europe/Berlin',true,true,true);
select pg_temp.routine(12,'Hỏi thăm',atum_private.hoi_tham_instruction_v2('vi'),
  '{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,true);
select pg_temp.routine(13,'Morning brief',atum_private.hoi_tham_instruction_v2('en'),
  '{"kind":"daily","hour":8,"minute":0}','America/New_York',true,true,true);
select pg_temp.routine(14,'Hỏi thăm',atum_private.hoi_tham_instruction('vi'),
  '{"kind":"daily","hour":7,"minute":30}','Asia/Bangkok',false,false,true);
-- Must stay untouched:
-- 21 customized by one byte (v2 en + 'x'), 22 owner-written adopted row, 23 renamed title carrying v2 bytes,
-- 24 v1 bytes but no seed receipt (non-default assistant), 25 deleted seeded row (receipt only),
-- 26 already v3, 27 v2 bytes but the receipt names another routine's agent (seed linkage, wrong key)
select pg_temp.mk(21); select pg_temp.mk(22); select pg_temp.mk(23); select pg_temp.mk(24,false);
select pg_temp.mk(25); select pg_temp.mk(26); select pg_temp.mk(27);
select pg_temp.routine(21,'Morning brief',atum_private.hoi_tham_instruction_v2('en')||'x',
  '{"kind":"daily","hour":8,"minute":0}','Europe/Paris',true,true,true);
select pg_temp.routine(22,'Morning brief','Owner custom brief.',
  '{"kind":"daily","hour":8,"minute":0}','UTC',true,true,true);
select pg_temp.routine(23,'My daily note',atum_private.hoi_tham_instruction_v2('en'),
  '{"kind":"daily","hour":8,"minute":0}','UTC',true,true,true);
select pg_temp.routine(24,'Morning brief',atum_private.hoi_tham_instruction('en'),
  '{"kind":"daily","hour":8,"minute":0}','UTC',true,true,false);
select pg_temp.routine(25,'Morning brief',atum_private.hoi_tham_instruction_v2('en'),
  '{"kind":"daily","hour":8,"minute":0}','UTC',true,true,true);
delete from atum_private.agent_routines where id=pg_temp.u('routine',25);
select pg_temp.routine(26,'Morning brief',atum_private.hoi_tham_instruction_v3('en'),
  '{"kind":"daily","hour":8,"minute":0}','UTC',true,true,true);
select pg_temp.routine(27,'Morning brief',atum_private.hoi_tham_instruction_v2('en'),
  '{"kind":"daily","hour":8,"minute":0}','UTC',true,true,false);
insert into atum_private.agent_routine_seeds(agent,seed_key,routine)
  values(pg_temp.u('agent',27),'other_seed',pg_temp.u('routine',27));

create temp table before_repair as
  select id,title,schedule,timezone,enabled,notifications,next_run_at,manual_run_at,revision,instruction,updated_at
  from atum_private.agent_routines
  where agent in (select pg_temp.u('agent',n) from generate_series(11,14) n union all
    select pg_temp.u('agent',n) from generate_series(21,27) n);

select is(atum_private.morning_brief_v3_repair(),4,'the repair moves exactly the four untouched v1/v2 seeds');

select ok((select r.instruction=atum_private.hoi_tham_instruction_v3('en') and r.revision=b.revision+1
      and r.title=b.title and r.schedule=b.schedule and r.timezone=b.timezone and r.enabled=b.enabled
      and r.notifications=b.notifications and r.next_run_at=b.next_run_at
    from atum_private.agent_routines r join before_repair b using(id) where r.id=pg_temp.u('routine',11)),
  'an untouched English v1 seed becomes English v3 with only the revision advanced');
select ok((select r.instruction=atum_private.hoi_tham_instruction_v3('vi') and r.revision=b.revision+1
      and r.title=b.title and r.schedule=b.schedule and r.timezone=b.timezone and r.enabled=b.enabled
      and r.notifications=b.notifications and r.next_run_at=b.next_run_at
    from atum_private.agent_routines r join before_repair b using(id) where r.id=pg_temp.u('routine',12)),
  'an untouched Vietnamese v2 seed becomes Vietnamese v3');
select ok((select r.instruction=atum_private.hoi_tham_instruction_v3('en') and r.revision=b.revision+1
      and r.next_run_at=b.next_run_at and r.timezone=b.timezone
    from atum_private.agent_routines r join before_repair b using(id) where r.id=pg_temp.u('routine',13)),
  'an untouched English v2 seed becomes English v3');
select ok((select r.instruction=atum_private.hoi_tham_instruction_v3('vi') and r.revision=b.revision+1
      and r.title='Hỏi thăm' and r.schedule='{"kind":"daily","hour":7,"minute":30}'::jsonb
      and r.timezone='Asia/Bangkok' and not r.enabled and not r.notifications
      and r.next_run_at=b.next_run_at and r.manual_run_at is null
    from atum_private.agent_routines r join before_repair b using(id) where r.id=pg_temp.u('routine',14)),
  'a rescheduled, disabled, quiet seed gets the new text but keeps its schedule, enabled, zone, notifications and next run');

select is((select count(*) from atum_private.agent_routines r join before_repair b using(id)
    where r.id in (select pg_temp.u('routine',n) from generate_series(21,27) n)
      and (r.instruction,r.title,r.schedule,r.timezone,r.enabled,r.notifications,r.next_run_at,r.revision,r.updated_at)
        is distinct from (b.instruction,b.title,b.schedule,b.timezone,b.enabled,b.notifications,b.next_run_at,b.revision,b.updated_at)),
  0::bigint,'customized, adopted, renamed, unseeded, already-v3 and wrongly-keyed rows are untouched');
select ok((select r.instruction=atum_private.hoi_tham_instruction_v2('en')||'x' and r.revision=1
    from atum_private.agent_routines r where r.id=pg_temp.u('routine',21)),
  'a one-byte customization is never rewritten');
select ok((select r.instruction='Owner custom brief.' and r.revision=1 from atum_private.agent_routines r
    where r.id=pg_temp.u('routine',22)),
  'an owner-authored row is never rewritten');
select ok(not exists(select 1 from atum_private.agent_routines where id=pg_temp.u('routine',25))
    and exists(select 1 from atum_private.agent_routine_seeds where agent=pg_temp.u('agent',25)),
  'a deleted seeded routine is neither resurrected nor stripped of its tombstone');
select ok((select count(*) from atum_private.agent_routine_seeds
    where agent in (select pg_temp.u('agent',n) from generate_series(11,14) n union all
      select pg_temp.u('agent',n) from generate_series(21,27) n))=10,
  'the repair never creates or removes a seed receipt');

select is(atum_private.morning_brief_v3_repair(),0,'a second repair is a no-op');
select is((select count(*) from atum_private.agent_routines r join before_repair b using(id)
    where r.id in (select pg_temp.u('routine',n) from generate_series(11,14) n) and r.revision<>b.revision+1),
  0::bigint,'the repaired rows are not advanced twice');

select ok((select count(*)=4 and bool_and(w.from_revision=1) from atum_private.morning_brief_v3_repairs w
    where w.routine in (select pg_temp.u('routine',n) from generate_series(11,14) n)),
  'each repaired seed is logged with the revision it started from');
select ok(not exists(select 1 from atum_private.morning_brief_v3_repairs w
    where w.routine in (select pg_temp.u('routine',n) from generate_series(21,27) n)),
  'untouched-by-repair rows leave no repair log');

-- ---- zone reconcile now writes v3 and still follows a repaired fallback row ----
-- 31: untouched v1 Vietnam fallback; 32: v2 fallback already repaired to v3 by 0274 (revision 2).
select pg_temp.mk(31); select pg_temp.mk(32);
select pg_temp.routine(31,'Hỏi thăm',atum_private.hoi_tham_instruction('vi'),
  '{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,true);
select pg_temp.routine(32,'Hỏi thăm',atum_private.hoi_tham_instruction_v2('vi'),
  '{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,true);
alter table atum_private.agent_routines enable trigger morning_brief_v3_write_guard;
select is(atum_private.morning_brief_v3_repair(),2,'the two fallback-shaped seeds are repaired to v3');
select ok((select instruction=atum_private.hoi_tham_instruction_v3('vi') and revision=2
    from atum_private.agent_routines where id=pg_temp.u('routine',32)),'the repaired fallback sits at revision 2');
select is(atum.owner_time_zone_report(pg_temp.u('owner',31),'America/Los_Angeles'),true,'a real zone arrives for the legacy fallback');
select is(atum.owner_time_zone_report(pg_temp.u('owner',32),'America/Los_Angeles'),true,'a real zone arrives for the repaired fallback');
select ok((select bool_and(timezone='America/Los_Angeles' and title='Morning brief'
      and instruction=atum_private.hoi_tham_instruction_v3('en')
      and schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb)
    from atum_private.agent_routines where id in (pg_temp.u('routine',31),pg_temp.u('routine',32)))
    and (select revision from atum_private.agent_routines where id=pg_temp.u('routine',31))>=2,
  'both fallback rows follow the owner zone and carry the English v3 text');
select ok((select count(*) from atum_private.agent_routines where agent in (pg_temp.u('agent',31),pg_temp.u('agent',32)))=2
    and (select count(*) from atum_private.agent_routine_seeds where agent in (pg_temp.u('agent',31),pg_temp.u('agent',32)))=2,
  'the zone reports duplicate nothing');

select ok((select count(*)=2 and bool_and(from_revision=1) from atum_private.morning_brief_v3_repairs
    where routine in (pg_temp.u('routine',31),pg_temp.u('routine',32))),
  'the repaired fallback seeds carry repair proof from revision 1');

-- An owner who edited a fresh fallback seed to identical default content (revision 2, no repair
-- proof) must not be mistaken for a repaired row: a later zone report leaves it alone.
select pg_temp.mk(34);
select pg_temp.routine(34,'Hỏi thăm',atum_private.hoi_tham_instruction_v3('vi'),
  '{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,true);
update atum_private.agent_routines set revision=2 where id=pg_temp.u('routine',34);
select is(atum.owner_time_zone_report(pg_temp.u('owner',34),'America/Los_Angeles'),true,'a zone arrives for the customized revision-2 row');
select ok((select timezone='Asia/Ho_Chi_Minh' and title='Hỏi thăm' and instruction=atum_private.hoi_tham_instruction_v3('vi')
      and revision=2
    from atum_private.agent_routines where id=pg_temp.u('routine',34)),
  'a revision-2 default-content row without repair proof keeps its zone, text and revision');
-- A repair record that started from a later revision is not proof either.
select pg_temp.mk(35);
select pg_temp.routine(35,'Hỏi thăm',atum_private.hoi_tham_instruction_v3('vi'),
  '{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,true);
update atum_private.agent_routines set revision=2 where id=pg_temp.u('routine',35);
insert into atum_private.morning_brief_v3_repairs(routine,from_revision) values(pg_temp.u('routine',35),2);
select is(atum.owner_time_zone_report(pg_temp.u('owner',35),'America/Los_Angeles'),true,'a zone arrives for the row repaired from revision 2');
select ok((select timezone='Asia/Ho_Chi_Minh' and revision=2 from atum_private.agent_routines where id=pg_temp.u('routine',35)),
  'repair proof from a non-seed revision does not unlock the zone reconcile');
-- A repair log row dies with its routine.
delete from atum_private.agent_routines where id=pg_temp.u('routine',35);
select ok(not exists(select 1 from atum_private.morning_brief_v3_repairs where routine=pg_temp.u('routine',35)),
  'a repair log row is removed with its routine');

-- A customized fallback-shaped row is never re-localised.
select pg_temp.mk(33);
select pg_temp.routine(33,'Hỏi thăm',atum_private.hoi_tham_instruction_v2('vi')||'x',
  '{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,true);
select is(atum.owner_time_zone_report(pg_temp.u('owner',33),'America/Los_Angeles'),true,'a zone arrives for the customized row');
select ok((select timezone='Asia/Ho_Chi_Minh' and instruction=atum_private.hoi_tham_instruction_v2('vi')||'x' and revision=1
    from atum_private.agent_routines where id=pg_temp.u('routine',33)),
  'a customized fallback-shaped row keeps its zone, text and revision');

-- ---- write guard: a late old-code write lands v3, an owner's text is never rewritten ----
-- 41 insert v2 vi, 42 insert v1 en, 43 insert v3 en, 44 insert custom, 45 insert v2 bytes under an
-- owner title, 46 insert v2 en + 'x'
select pg_temp.mk(41); select pg_temp.mk(42); select pg_temp.mk(43); select pg_temp.mk(44);
select pg_temp.mk(45); select pg_temp.mk(46);
select pg_temp.routine(41,'Hỏi thăm',atum_private.hoi_tham_instruction_v2('vi'),
  '{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,true);
select pg_temp.routine(42,'Morning brief',atum_private.hoi_tham_instruction('en'),
  '{"kind":"daily","hour":8,"minute":0}','Europe/Berlin',true,true,true);
select pg_temp.routine(43,'Morning brief',atum_private.hoi_tham_instruction_v3('en'),
  '{"kind":"daily","hour":8,"minute":0}','Europe/Berlin',true,true,true);
select pg_temp.routine(44,'Morning brief','Owner custom brief.',
  '{"kind":"daily","hour":8,"minute":0}','UTC',true,true,true);
select pg_temp.routine(45,'My daily note',atum_private.hoi_tham_instruction_v2('en'),
  '{"kind":"daily","hour":8,"minute":0}','UTC',true,true,true);
select pg_temp.routine(46,'Morning brief',atum_private.hoi_tham_instruction_v2('en')||'x',
  '{"kind":"daily","hour":8,"minute":0}','UTC',true,true,true);
select ok((select instruction=atum_private.hoi_tham_instruction_v3('vi') and revision=1
    from atum_private.agent_routines where id=pg_temp.u('routine',41)),
  'an old seeder inserting Vietnamese v2 lands Vietnamese v3 at revision 1');
select ok((select instruction=atum_private.hoi_tham_instruction_v3('en') and revision=1
    from atum_private.agent_routines where id=pg_temp.u('routine',42)),
  'an old seeder inserting English v1 lands English v3');
select ok((select count(*)=4 and bool_and(case id
      when pg_temp.u('routine',43) then instruction=atum_private.hoi_tham_instruction_v3('en')
      when pg_temp.u('routine',44) then instruction='Owner custom brief.'
      when pg_temp.u('routine',45) then instruction=atum_private.hoi_tham_instruction_v2('en')
      else instruction=atum_private.hoi_tham_instruction_v2('en')||'x' end)
    from atum_private.agent_routines where id in (select pg_temp.u('routine',n) from generate_series(43,46) n)),
  'v3, custom, owner-titled v2 bytes and one-byte-customised inserts are stored as written');
select is(atum_private.morning_brief_v3_repair(),0,'after the guard a repair finds nothing to move');

-- UPDATE OF instruction. 47 default(v3 en) -> v2 en; 48 custom -> v2 en; 49 default(v3 en) -> custom;
-- 50 legacy v2 vi row (staged with the guard off) edited in another column only.
select pg_temp.mk(47); select pg_temp.mk(48); select pg_temp.mk(49); select pg_temp.mk(50);
select pg_temp.routine(47,'Morning brief',atum_private.hoi_tham_instruction_v3('en'),
  '{"kind":"daily","hour":8,"minute":0}','Europe/Berlin',true,true,true);
-- 48 has no seed receipt: with one, the repair (not the guard) would rightly move byte-identical text.
select pg_temp.routine(48,'Morning brief','Owner custom brief.',
  '{"kind":"daily","hour":8,"minute":0}','Europe/Berlin',true,true,false);
select pg_temp.routine(49,'Morning brief',atum_private.hoi_tham_instruction_v3('en'),
  '{"kind":"daily","hour":8,"minute":0}','Europe/Berlin',true,true,true);
alter table atum_private.agent_routines disable trigger morning_brief_v3_write_guard;
select pg_temp.routine(50,'Hỏi thăm',atum_private.hoi_tham_instruction_v2('vi'),
  '{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,true);
alter table atum_private.agent_routines enable trigger morning_brief_v3_write_guard;
update atum_private.agent_routines set instruction=atum_private.hoi_tham_instruction_v2('en'),revision=revision+1
  where id=pg_temp.u('routine',47);
update atum_private.agent_routines set instruction=atum_private.hoi_tham_instruction_v2('en'),revision=revision+1
  where id=pg_temp.u('routine',48);
update atum_private.agent_routines set instruction='Owner rewrote it.',revision=revision+1
  where id=pg_temp.u('routine',49);
update atum_private.agent_routines set enabled=false,revision=revision+1 where id=pg_temp.u('routine',50);
select ok((select instruction=atum_private.hoi_tham_instruction_v3('en') and revision=2
    from atum_private.agent_routines where id=pg_temp.u('routine',47)),
  'a default-to-default system write of v2 bytes is stored as v3 in the same locale');
select ok((select instruction=atum_private.hoi_tham_instruction_v2('en') and revision=2
    from atum_private.agent_routines where id=pg_temp.u('routine',48)),
  'an owner replacing custom text with v2 bytes is not rewritten');
select ok((select instruction='Owner rewrote it.' and revision=2
    from atum_private.agent_routines where id=pg_temp.u('routine',49)),
  'an owner replacing default text with custom text is not rewritten');
select ok((select instruction=atum_private.hoi_tham_instruction_v2('vi') and not enabled
    from atum_private.agent_routines where id=pg_temp.u('routine',50)),
  'an update that does not set the instruction never fires the guard (the repair still owns that row)');
select ok(not exists(select 1 from atum_private.morning_brief_v3_repairs
    where routine in (select pg_temp.u('routine',n) from generate_series(41,50) n)),
  'the guard writes no repair proof: only morning_brief_v3_repair() vouches for a revision-2 row');
select is(atum_private.morning_brief_v3_repair(),1,'the repair still moves the legacy row the guard never saw');
select ok((select instruction=atum_private.hoi_tham_instruction_v3('vi') and revision=3
    from atum_private.agent_routines where id=pg_temp.u('routine',50))
  and exists(select 1 from atum_private.morning_brief_v3_repairs
    where routine=pg_temp.u('routine',50) and from_revision=2),
  'that repair advances it once and records the revision it started from');

select ok(not exists(select 1 from atum_private.agent_routines r
    join atum.assistants a on a.id=r.assistant
    where r.owner<>a.owner_principal or r.agent<>a.principal),
  'every routine remains isolated to its assistant owner and principal');

\else
select plan(1);
select pass('the v3-specific suite is deferred until v4 is peeled to the exact 0274 state');
\endif
select * from finish();
rollback;
