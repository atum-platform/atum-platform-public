begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
update atum_private.agent_routine_seed_settings set enabled=true where seed_key in ('hoi_tham','weekly_roundup');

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


select has_function('atum_private','hoi_tham_instruction_v6',array['text'],'the v6 brief helper exists');
select has_function('atum_private','morning_brief_v6_repair',array[]::text[],'the v6 repair exists');
select ok(pg_temp.write_guard_name() is not null,'the current write guard exists');
select has_table('atum_private','morning_brief_v6_repairs','the v6 repair proof exists');
select ok((select t.tgenabled='O' from pg_trigger t
    where t.tgrelid='atum_private.agent_routines'::regclass and t.tgname=pg_temp.write_guard_name()),
  'the v6 guard is enabled');
select ok(not exists(select 1 from pg_trigger t
    where t.tgrelid='atum_private.agent_routines'::regclass and t.tgname='morning_brief_v5_write_guard'),
  'the v6 guard replaces the v5 guard');
select ok(not has_function_privilege('service_role','atum_private.hoi_tham_instruction_v6(text)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.morning_brief_v6_repair()','EXECUTE')
    and not has_table_privilege('service_role','atum_private.morning_brief_v6_repairs','SELECT'),
  'v6 prompt and repair authority stay private');

select ok(atum_private.hoi_tham_instruction_v6('vi')=atum_private.hoi_tham_instruction_v6('en')
    and atum_private.hoi_tham_instruction_v6('en') like '%Investigate before reporting.%'
    and atum_private.hoi_tham_instruction_v6('en') like '%do every available read-only check yourself now%'
    and atum_private.hoi_tham_instruction_v6('en') like '%Never ask whether the owner wants you to inspect, look up, map or check%'
    and atum_private.hoi_tham_instruction_v6('en') like '%the verified finding%one concrete recommendation%'
    and atum_private.hoi_tham_instruction_v6('en') like '%Ask only before an action with side effects%'
    and atum_private.hoi_tham_instruction_v6('en') like '%sending, paying, deleting, or changing billing or settings%',
  'v6 requires investigate-first findings and asks only before side effects');
select ok(atum_private.hoi_tham_instruction_v6('en') like '%{"action":"read_thread"%'
    and atum_private.hoi_tham_instruction_v6('en') like '%{"action":"agenda","when":"today"}%'
    and atum_private.hoi_tham_instruction_v6('en') like '%{"action":"read_file"%'
    and atum_private.hoi_tham_instruction_v6('en') like '%Write in the language your owner uses with you.%'
    and atum_private.hoi_tham_instruction_v6('en') not like '%"action":"send_email"%',
  'v6 retains full read actions, owner language and no write action');
select ok(atum_private.hoi_tham_instruction_v6('en')=btrim(atum_private.hoi_tham_instruction_v6('en'))
    and char_length(atum_private.hoi_tham_instruction_v6('en')) between 1 and 20000
    and octet_length(atum_private.hoi_tham_instruction_v6('en'))<=65536,
  'the v6 instruction fits routine bounds');

select ok(atum_private.hoi_tham_instruction_v6('en') like '%discovery limits, not a cap on consequential follow-up%'
  and atum_private.hoi_tham_instruction_v6('en') like '%For each consequential finding (travel changes, money, deadlines, security, or people waiting on the owner)%'
  and atum_private.hoi_tham_instruction_v6('en') like '%including findings from a Drive digest or another source%'
  and atum_private.hoi_tham_instruction_v6('en') like '%targeted follow-up searches%nextPages%read the original message/thread%'
  and atum_private.hoi_tham_instruction_v6('en') like '%Gmail message ids, thread ids and Gmail links%'
  and atum_private.hoi_tham_instruction_v6('en') like '%Never assume a message id is a thread id%',
  'consequential originals escape discovery limits, including digest Gmail leads and pagination');
select ok(atum_private.hoi_tham_instruction_v6('en') like '%only after an actual failed tool call to open or resolve that original%'
  and atum_private.hoi_tham_instruction_v6('en') like '%If you did not attempt the check, say "not checked" and why%'
  and atum_private.hoi_tham_instruction_v6('en') like '%do not send or draft replies, mark read/unread, archive, label, trash or otherwise change the mailbox%',
  'unattempted checks are honest and scheduled mail remains read-only');

create function pg_temp.u(p_kind text,p_n integer) returns uuid language sql immutable as $$
  select format('42100000-0000-4000-8000-%s%s',case p_kind when 'owner' then '0001' when 'agent' then '0002'
    when 'assistant' then '0003' else '0004' end,lpad(p_n::text,8,'0'))::uuid $$;
create function pg_temp.mk(p_n integer) returns void language plpgsql as $$
begin
  insert into atum.principals(id,kind,state) values(pg_temp.u('owner',p_n),'human','active'),
    (pg_temp.u('agent',p_n),'agent','active');
  insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status)
    values(pg_temp.u('assistant',p_n),pg_temp.u('owner',p_n),pg_temp.u('agent',p_n),gen_random_uuid(),
      'Assistant '||p_n,true,'active');
end $$;

select pg_temp.mk(1); select pg_temp.mk(2); select pg_temp.mk(3); select pg_temp.mk(4);
select pg_temp.set_write_guard(false);
insert into atum_private.agent_routines(id,owner,assistant,agent,title,instruction,schedule,timezone,enabled,notifications,next_run_at)
values
  (pg_temp.u('routine',1),pg_temp.u('owner',1),pg_temp.u('assistant',1),pg_temp.u('agent',1),'Hỏi thăm',
    atum_private.hoi_tham_instruction_v5('vi'),'{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,clock_timestamp()+interval '1 day'),
  (pg_temp.u('routine',2),pg_temp.u('owner',2),pg_temp.u('assistant',2),pg_temp.u('agent',2),'Morning brief',
    'Owner custom instruction.','{"kind":"daily","hour":8,"minute":0}','UTC',true,true,clock_timestamp()+interval '1 day'),
  (pg_temp.u('routine',4),pg_temp.u('owner',4),pg_temp.u('assistant',4),pg_temp.u('agent',4),'Hỏi thăm',
    atum_private.hoi_tham_instruction_v6('vi'),'{"kind":"daily","hour":8,"minute":0}','Asia/Ho_Chi_Minh',true,true,
    clock_timestamp()+interval '1 day');
update atum_private.agent_routines set revision=7 where id=pg_temp.u('routine',4);
insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values
  (pg_temp.u('agent',1),'hoi_tham',pg_temp.u('routine',1)),(pg_temp.u('agent',2),'hoi_tham',pg_temp.u('routine',2)),
  (pg_temp.u('agent',4),'hoi_tham',pg_temp.u('routine',4));
insert into atum_private.morning_brief_v6_repairs(routine,from_revision)
  values(pg_temp.u('routine',4),6);

select is(atum_private.morning_brief_v6_repair(),1,'repair moves only the exact untouched v5 seed');
select ok((select instruction=atum_private.hoi_tham_instruction_v6('en') and revision=2
      from atum_private.agent_routines where id=pg_temp.u('routine',1))
    and (select instruction='Owner custom instruction.' and revision=1
      from atum_private.agent_routines where id=pg_temp.u('routine',2)),
  'repair preserves owner-customized bytes');
select is(atum_private.morning_brief_v6_repair(),0,'the v6 repair is idempotent');
-- Bring historical repair fixtures through the current repair before exercising current producers.
do $$ declare v_name name; begin
  select p.proname into v_name from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='atum_private' and p.proname~'^morning_brief_v[0-9]+_repair$'
    order by substring(p.proname from '_v([0-9]+)_')::integer desc limit 1;
  execute format('select atum_private.%I()',v_name);
end $$;
create temp table brief_revision_before_zone as
  select revision from atum_private.agent_routines where id=pg_temp.u('routine',4);
select pg_temp.set_write_guard(true);

select is(atum.owner_time_zone_report(pg_temp.u('owner',3),'Asia/Ho_Chi_Minh'),true,'a new Main agent reports its zone');
select ok((select title='Hỏi thăm' and instruction=pg_temp.seed_prompt('vi') and revision=1
    from atum_private.agent_routines where id=(select routine from atum_private.agent_routine_seeds
      where agent=pg_temp.u('agent',3) and seed_key='hoi_tham')),
  'new default morning briefs receive the current investigate-first instruction');
select is(atum.owner_time_zone_report(pg_temp.u('owner',4),'America/Los_Angeles'),true,
  'a later real zone is accepted for a row with unproven revision history');
select ok((select timezone='Asia/Ho_Chi_Minh' and title='Hỏi thăm'
        and revision=(select revision from brief_revision_before_zone)
      from atum_private.agent_routines where id=pg_temp.u('routine',4)),
  'a v6 repair marker without the prior generation proof cannot rewrite the fallback zone');

select is(atum.owner_time_zone_report(pg_temp.u('owner',1),'America/Los_Angeles'),true,
  'a proven v6 repair accepts the real owner zone');
select ok((select timezone='America/Los_Angeles' and instruction=pg_temp.seed_prompt('en')
  from atum_private.agent_routines where id=pg_temp.u('routine',1)),
  'v6 keeps fallback-zone reconciliation through a valid revision-one proof');
update atum_private.agent_routines set revision=revision+1,instruction=atum_private.hoi_tham_instruction_v5('en')
  where id=pg_temp.u('routine',1);
select is((select instruction from atum_private.agent_routines where id=pg_temp.u('routine',1)),
  pg_temp.seed_prompt('en'),'legacy seed writers are healed to the current generation');
update atum_private.agent_routines set revision=revision+1,instruction='Owner custom instruction.' where id=pg_temp.u('routine',1);
update atum_private.agent_routines set revision=revision+1,instruction=atum_private.hoi_tham_instruction_v5('en') where id=pg_temp.u('routine',1);
select is((select instruction from atum_private.agent_routines where id=pg_temp.u('routine',1)),
  atum_private.hoi_tham_instruction_v5('en'),'an owner edit back to legacy bytes is preserved');

select is((select count(*) from atum_private.agent_routine_seeds
  where agent=pg_temp.u('agent',3) and seed_key='weekly_roundup'),1::bigint,
  'v6 seeds weekly roundup alongside the morning brief');
select is(atum.owner_time_zone_report(pg_temp.u('owner',3),'America/Los_Angeles'),true,
  'both defaults accept a real zone after fallback');
select ok((select r.timezone='America/Los_Angeles' and r.title='Weekly roundup'
    and r.instruction=atum_private.weekly_roundup_instruction_v1() and r.revision=2
  from atum_private.agent_routine_seeds s join atum_private.agent_routines r on r.id=s.routine
  where s.agent=pg_temp.u('agent',3) and s.seed_key='weekly_roundup'),
  'v6 retains weekly-roundup fallback-zone reconciliation and instruction bytes');

select * from finish();
rollback;
