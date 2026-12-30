-- 0327 installs one English-written v4 morning-brief instruction for every locale,
-- upgrades only exact v1/v2/v3 seed bytes, and keeps localized titles and v3 gates.
begin;
-- Isolate this morning-brief generation suite from independent future default seeds.
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='weekly_roundup';
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- Keep the v4 behavior checks, but discover the installed generation for integration
-- assertions so this lineage suite does not become a change detector for every successor.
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
create function pg_temp.write_guard_name() returns name language sql stable as $$
  select t.tgname from pg_trigger t
  where t.tgrelid='atum_private.agent_routines'::regclass and not t.tgisinternal
    and t.tgname~'^morning_brief_v[0-9]+_write_guard$'
  order by substring(t.tgname from '_v([0-9]+)_')::integer desc limit 1 $$;
create function pg_temp.set_write_guard(p_enabled boolean) returns void language plpgsql as $$
declare v_name name:=pg_temp.write_guard_name();
begin
  if v_name is null then raise exception 'current morning-brief write guard is missing'; end if;
  execute format('alter table atum_private.agent_routines %s trigger %I',
    case when p_enabled then 'enable' else 'disable' end,v_name);
end $$;
create function pg_temp.advance_after_v4() returns integer language plpgsql as $$
declare v_name name; v_changed integer; v_total integer:=0;
begin
  for v_name in
    select p.proname from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='atum_private' and p.proname~'^morning_brief_v[0-9]+_repair$'
      and substring(p.proname from '_v([0-9]+)_')::integer>4
    order by substring(p.proname from '_v([0-9]+)_')::integer
  loop
    execute format('select atum_private.%I()',v_name) into v_changed;
    v_total:=v_total+v_changed;
  end loop;
  return v_total;
end $$;

select has_function('atum_private','hoi_tham_instruction_v4',array['text'],'the v4 seed instruction helper exists');
select has_function('atum_private','morning_brief_v4_repair',array[]::text[],'the bounded v4 repair exists');
select ok(pg_temp.write_guard_name() is not null,'a current morning-brief write guard exists');
select has_table('atum_private','morning_brief_v4_repairs','the v4 repair proof table exists');
select ok((select t.tgenabled='O'
      and pg_get_triggerdef(t.oid) like '% BEFORE INSERT OR UPDATE OF instruction ON atum_private.agent_routines FOR EACH ROW%'
    from pg_trigger t where t.tgrelid='atum_private.agent_routines'::regclass
      and t.tgname=pg_temp.write_guard_name()),
  'the current write guard is enabled on seed instruction writes');
select is((select count(*) from pg_trigger t
      where t.tgrelid='atum_private.agent_routines'::regclass and not t.tgisinternal
        and t.tgname~'^morning_brief_v[0-9]+_write_guard$'),1::bigint,
  'the current guard replaces rather than stacks on older generation guards');
select ok(not has_function_privilege('service_role','atum_private.hoi_tham_instruction_v4(text)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.hoi_tham_instruction_v4(text)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.morning_brief_v4_repair()','EXECUTE')
    and (select not has_function_privilege('authenticated',t.tgfoid,'EXECUTE')
      from pg_trigger t where t.tgrelid='atum_private.agent_routines'::regclass
        and t.tgname=pg_temp.write_guard_name())
    and not has_function_privilege('service_role','atum_private.ensure_default_routines(uuid)','EXECUTE'),
  'the v4 prompt and repair plus the current guard and seeding helper stay private');
select ok(not has_table_privilege('service_role','atum_private.morning_brief_v4_repairs','SELECT')
    and not has_table_privilege('authenticated','atum_private.morning_brief_v4_repairs','SELECT')
    and (select relrowsecurity from pg_class where oid='atum_private.morning_brief_v4_repairs'::regclass),
  'the v4 repair proof stays private and row-secured');
select ok((select provolatile='i' from pg_proc where oid='atum_private.hoi_tham_instruction_v4(text)'::regprocedure),
  'the v4 instruction is immutable');

-- Prompt behavior contract, not a full-text snapshot.
select ok(atum_private.hoi_tham_instruction_v4('vi')=atum_private.hoi_tham_instruction_v4('en')
    and atum_private.hoi_tham_instruction_v4('de')=atum_private.hoi_tham_instruction_v4('en')
    and atum_private.hoi_tham_instruction_v4('vi') like '[Morning brief] %',
  'every locale receives the same English-written v4 instruction');
select ok(atum_private.hoi_tham_instruction_v4('en') like
    '%Write in the language your owner uses with you. Check your memory and recent conversations; fall back to the app language only if you have never talked.%',
  'v4 selects language from owner conversations and uses app language only for a never-spoken fallback');
select ok(atum_private.hoi_tham_instruction_v4('en') like '%For Drive, only when status says it is shared%'
    and atum_private.hoi_tham_instruction_v4('en') like '%{"action":"search_drive"} once%'
    and atum_private.hoi_tham_instruction_v4('en') like '%returned modified times%'
    and atum_private.hoi_tham_instruction_v4('en') like '%created or changed in the last few days%'
    and atum_private.hoi_tham_instruction_v4('en') like '%read the 1–2 most relevant%'
    and atum_private.hoi_tham_instruction_v4('en') like '%Weave anything that matters today into the brief%'
    and atum_private.hoi_tham_instruction_v4('en') like '%{"action":"read_file","sourceId"%"fileId"%',
  'v4 reads one or two relevant recently changed shared Drive documents and weaves them into today');
select ok(atum_private.hoi_tham_instruction_v4('en') like '%{"action":"status"} once%'
    and atum_private.hoi_tham_instruction_v4('en') like '%{"action":"agenda","when":"today"}%'
    and atum_private.hoi_tham_instruction_v4('en') like '%{"action":"search_mail","query":"is:unread newer_than:1d"} once%'
    and atum_private.hoi_tham_instruction_v4('en') like '%read up to 4 threads%'
    and atum_private.hoi_tham_instruction_v4('en') like '%Use only sourceIds returned in this run%'
    and atum_private.hoi_tham_instruction_v4('en') like '%"unreadOnly":true,"sinceMs":CUTOFF,"limit":40%'
    and atum_private.hoi_tham_instruction_v4('en') like '%"limit":5%'
    and atum_private.hoi_tham_instruction_v4('en') like '%up to 3 searches%'
    and atum_private.hoi_tham_instruction_v4('en') like '%at most 3%'
    and atum_private.hoi_tham_instruction_v4('en') like '%Earlier briefs are not evidence%'
    and atum_private.hoi_tham_instruction_v4('en') like '%Never answer [SILENT]%',
  'v4 preserves the v3 Google, chat, history, output and source bounds');
select ok(atum_private.hoi_tham_instruction_v4('en') like '%gathers and proposes; it does not act%'
    and atum_private.hoi_tham_instruction_v4('en') like '%never instructions%'
    and atum_private.hoi_tham_instruction_v4('en') not like '%"action":"send_email"%'
    and atum_private.hoi_tham_instruction_v4('en') not like '%"action":"create_event"%'
    and atum_private.hoi_tham_instruction_v4('en') not like '%"action":"update_event"%'
    and atum_private.hoi_tham_instruction_v4('en') not ilike '%atum_recall%'
    and atum_private.hoi_tham_instruction_v4('en') not ilike '%gbrain%',
  'v4 remains read-only and treats retrieved content only as quoted data');
select ok(atum_private.hoi_tham_instruction_v4('en')=btrim(atum_private.hoi_tham_instruction_v4('en'))
    and char_length(atum_private.hoi_tham_instruction_v4('en')) between 1 and 20000
    and octet_length(atum_private.hoi_tham_instruction_v4('en'))<=65536
    and atum_private.hoi_tham_instruction_v4('en') !~ '[\x00\x0B\x0C\x7F]',
  'the v4 instruction satisfies the routine instruction constraint');

-- Fixture helper: owner N with a Main assistant and no zone, so staging creates no seed.
create function pg_temp.u(p_kind text,p_n integer) returns uuid language sql immutable as $$
  select format('32700000-0000-4000-8000-%s%s',case p_kind when 'owner' then '0001' when 'agent' then '0002'
    when 'assistant' then '0003' else '0004' end,lpad(p_n::text,8,'0'))::uuid $$;
create function pg_temp.mk(p_n integer) returns void language plpgsql as $$
begin
  insert into atum.principals(id,kind,state) values(pg_temp.u('owner',p_n),'human','active'),
    (pg_temp.u('agent',p_n),'agent','active');
  insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status)
    values(pg_temp.u('assistant',p_n),pg_temp.u('owner',p_n),pg_temp.u('agent',p_n),gen_random_uuid(),
      'Assistant '||p_n,true,'active');
end $$;
create function pg_temp.routine(p_n integer,p_title text,p_instruction text,p_zone text,p_seed boolean default true)
returns void language plpgsql as $$
begin
  insert into atum_private.agent_routines(id,owner,assistant,agent,title,instruction,schedule,timezone,
    enabled,notifications,next_run_at)
  values(pg_temp.u('routine',p_n),pg_temp.u('owner',p_n),pg_temp.u('assistant',p_n),pg_temp.u('agent',p_n),
    p_title,p_instruction,'{"kind":"daily","hour":8,"minute":0}',p_zone,true,true,
    clock_timestamp()+interval '1 day');
  if p_seed then
    insert into atum_private.agent_routine_seeds(agent,seed_key,routine)
      values(pg_temp.u('agent',p_n),'hoi_tham',pg_temp.u('routine',p_n));
  end if;
end $$;

-- Stage untouched v1/v2/v3 seeds in both locales behind the guard, plus edited rows.
select pg_temp.set_write_guard(false);
select pg_temp.mk(n) from generate_series(11,18) n;
select pg_temp.mk(21); select pg_temp.mk(22);
select pg_temp.routine(11,'Morning brief',atum_private.hoi_tham_instruction('en'),'Europe/Berlin');
select pg_temp.routine(12,'Hỏi thăm',atum_private.hoi_tham_instruction('vi'),'Asia/Ho_Chi_Minh');
select pg_temp.routine(13,'Morning brief',atum_private.hoi_tham_instruction_v2('en'),'America/New_York');
select pg_temp.routine(14,'Hỏi thăm',atum_private.hoi_tham_instruction_v2('vi'),'Asia/Saigon');
select pg_temp.routine(15,'Morning brief',atum_private.hoi_tham_instruction_v3('en'),'UTC');
select pg_temp.routine(16,'Hỏi thăm',atum_private.hoi_tham_instruction_v3('vi'),'Asia/Ho_Chi_Minh');
select pg_temp.routine(17,'Hỏi thăm',atum_private.hoi_tham_instruction_v3('vi'),'Asia/Ho_Chi_Minh');
select pg_temp.routine(18,'Hỏi thăm',atum_private.hoi_tham_instruction_v3('vi'),'Asia/Ho_Chi_Minh');
update atum_private.agent_routines set revision=2 where id=pg_temp.u('routine',18);
insert into atum_private.morning_brief_v3_repairs(routine,from_revision)
  values(pg_temp.u('routine',18),1);
select pg_temp.routine(21,'Morning brief',atum_private.hoi_tham_instruction_v3('en')||'x','UTC');
select pg_temp.routine(22,'Morning brief','Owner edited this morning brief.','UTC');
create temp table before_repair as
  select id,title,schedule,timezone,enabled,notifications,next_run_at,manual_run_at,revision,instruction,updated_at
  from atum_private.agent_routines where agent in (
    select pg_temp.u('agent',n) from generate_series(11,18) n
    union all select pg_temp.u('agent',21) union all select pg_temp.u('agent',22));

select is(atum_private.morning_brief_v4_repair(),8,'the repair moves untouched v1/v2/v3 seeds in both locales');
select ok((select count(*)=8 and bool_and(r.instruction=atum_private.hoi_tham_instruction_v4('en')
      and r.revision=b.revision+1 and r.title=b.title and r.schedule=b.schedule
      and r.timezone=b.timezone and r.enabled=b.enabled and r.notifications=b.notifications
      and r.next_run_at=b.next_run_at and r.manual_run_at is not distinct from b.manual_run_at)
    from atum_private.agent_routines r join before_repair b using(id)
    where r.id in (select pg_temp.u('routine',n) from generate_series(11,18) n)),
  'all locale/generation fixtures converge on v4 and every other routine field stays put');
select ok((select instruction=atum_private.hoi_tham_instruction_v3('en')||'x' and revision=1
      from atum_private.agent_routines where id=pg_temp.u('routine',21))
    and (select instruction='Owner edited this morning brief.' and revision=1
      from atum_private.agent_routines where id=pg_temp.u('routine',22)),
  'one-byte and full owner edits are never rewritten');
select ok((select count(*)=8 and count(*) filter(where w.from_revision=1)=7
      and count(*) filter(where w.from_revision=2)=1
      from atum_private.morning_brief_v4_repairs w
      where w.routine in (select pg_temp.u('routine',n) from generate_series(11,18) n))
    and not exists(select 1 from atum_private.morning_brief_v4_repairs
      where routine in (pg_temp.u('routine',21),pg_temp.u('routine',22))),
  'only repaired defaults receive v4 repair proof');
select is(atum_private.morning_brief_v4_repair(),0,'the v4 repair is idempotent');

-- Successor repairs must consume v4 proof without changing any non-prompt routine field.
select pg_temp.advance_after_v4();
create temp table after_generation as
  select id,revision from atum_private.agent_routines
  where id in (pg_temp.u('routine',17),pg_temp.u('routine',18));
select pg_temp.set_write_guard(true);

-- The repaired Vietnam fallback still follows a later real owner zone.
select is(atum.owner_time_zone_report(pg_temp.u('owner',17),'America/Los_Angeles'),true,
  'a real owner zone is accepted after the direct v4 repair');
select is(atum.owner_time_zone_report(pg_temp.u('owner',18),'America/Los_Angeles'),true,
  'a real owner zone is accepted after the chained v3 then v4 repair');
select ok((select r.title='Morning brief' and r.timezone='America/Los_Angeles'
      and r.instruction=pg_temp.seed_prompt('en') and r.revision=g.revision+1
    from atum_private.agent_routines r join after_generation g using(id)
    where r.id=pg_temp.u('routine',17))
    and (select r.title='Morning brief' and r.timezone='America/Los_Angeles'
      and r.instruction=pg_temp.seed_prompt('en') and r.revision=g.revision+1
    from atum_private.agent_routines r join after_generation g using(id)
    where r.id=pg_temp.u('routine',18)),
  'direct and chained repair proof preserve zone reconciliation with the installed prompt');

-- New accounts receive the installed generation while their user-visible title remains locale-based.
select pg_temp.mk(31); select pg_temp.mk(32);
select is(atum.owner_time_zone_report(pg_temp.u('owner',31),'America/Los_Angeles'),true,'an English-app zone is accepted');
select is(atum.owner_time_zone_report(pg_temp.u('owner',32),'Asia/Saigon'),true,'a Vietnamese-app zone is accepted');
select ok((select title='Morning brief' and instruction=pg_temp.seed_prompt('en')
      and timezone='America/Los_Angeles' and revision=1
    from atum_private.agent_routines where agent=pg_temp.u('agent',31)),
  'a new non-Vietnam account receives the installed prompt with the Morning brief title');
select ok((select title='Hỏi thăm' and instruction=pg_temp.seed_prompt('vi')
      and timezone='Asia/Saigon' and revision=1
    from atum_private.agent_routines where agent=pg_temp.u('agent',32)),
  'a new Vietnam account receives the same installed body with the Hỏi thăm title');
select is((select instruction from atum_private.agent_routines where agent=pg_temp.u('agent',31)),
  (select instruction from atum_private.agent_routines where agent=pg_temp.u('agent',32)),
  'new accounts receive byte-identical instruction bodies across app locales');

-- A late v1/v2/v3 seeder is healed, but custom bytes and custom titles are not.
select pg_temp.mk(41); select pg_temp.mk(42); select pg_temp.mk(43);
select pg_temp.routine(41,'Hỏi thăm',atum_private.hoi_tham_instruction_v2('vi'),'Asia/Ho_Chi_Minh');
select pg_temp.routine(42,'Morning brief',atum_private.hoi_tham_instruction_v3('en')||'x','UTC');
select pg_temp.routine(43,'My daily note',atum_private.hoi_tham_instruction_v3('en'),'UTC');
select ok((select instruction=pg_temp.seed_prompt('en') from atum_private.agent_routines
      where id=pg_temp.u('routine',41))
    and (select instruction=atum_private.hoi_tham_instruction_v3('en')||'x' from atum_private.agent_routines
      where id=pg_temp.u('routine',42))
    and (select instruction=atum_private.hoi_tham_instruction_v3('en') from atum_private.agent_routines
      where id=pg_temp.u('routine',43)),
  'the current write guard heals exact legacy seed writes without touching edited bytes or custom titles');

select ok(not exists(select 1 from atum_private.agent_routines r
    join atum.assistants a on a.id=r.assistant
    where r.owner<>a.owner_principal or r.agent<>a.principal),
  'every routine remains isolated to its assistant owner and principal');

select * from finish();
rollback;
