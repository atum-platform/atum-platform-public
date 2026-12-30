-- Restore v5 producers without rewriting existing routines. Repeatable.
begin;
set local lock_timeout='30s';
do $$ begin
  if exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='atum_private' and p.proname~'^hoi_tham_instruction_v[0-9]+$'
      and substring(p.proname from '_v([0-9]+)$')::integer>6) then
    raise exception '0421 rollback refused: a successor morning-brief generation is installed';
  end if;
end $$;
lock table atum_private.agent_routines, atum_private.agent_routine_seeds in share row exclusive mode;
drop trigger if exists morning_brief_v6_write_guard on atum_private.agent_routines;
drop function if exists atum_private.morning_brief_v6_write_guard();
drop function if exists atum_private.morning_brief_v6_repair();
-- Exact pg_get_functiondef exports from the replayed pre-0421 state.
CREATE OR REPLACE FUNCTION atum_private.ensure_default_routines(p_agent uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare a atum.assistants; v_key text; v_made integer:=0;
  v_schedule jsonb;
  v_enabled boolean; v_routine uuid; v_zone text; v_next timestamptz; v_locale text; v_title text; r atum_private.agent_routines;
begin
  select * into a from atum.assistants s where s.principal=p_agent and s.is_default and s.status='active';
  if not found then return 0; end if;
  for v_key in select unnest(array['hoi_tham','weekly_roundup']) loop
  v_schedule:=case when v_key='hoi_tham' then '{"kind":"daily","hour":8,"minute":0}'::jsonb else '{"kind":"weekly","weekdays":[1],"hour":8,"minute":0}'::jsonb end;
  select s.enabled into v_enabled from atum_private.agent_routine_seed_settings s where s.seed_key=v_key and s.agent=p_agent;
  if not found then
    select s.enabled into v_enabled from atum_private.agent_routine_seed_settings s where s.seed_key=v_key and s.agent is null;
  end if;
  if not coalesce(v_enabled,false) then continue; end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-seed:'||p_agent::text,228));
  if exists(select 1 from atum_private.agent_routine_seeds where agent=p_agent and seed_key=v_key) then continue; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-quota:'||a.id::text,228));

  select id into v_routine from atum_private.agent_routines
    where owner=a.owner_principal and assistant=a.id and title = any(case when v_key='hoi_tham' then array['Hỏi thăm','Morning brief'] else array['Tổng kết tuần','Weekly roundup'] end) order by created_at,id limit 1;
  if found then
    insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(p_agent,v_key,v_routine);
    continue;
  end if;
  if (select count(*) from atum_private.agent_routines where owner=a.owner_principal and assistant=a.id)>=64 then
    continue;
  end if;

  select z.zone into v_zone from atum_private.owner_time_zones z
    where z.owner=a.owner_principal and exists(select 1 from pg_timezone_names n where n.name=z.zone);
  if not found then continue; end if;
  v_locale:=case when v_zone in ('Asia/Ho_Chi_Minh','Asia/Saigon') then 'vi' else 'en' end;
  v_title:=case when v_key='hoi_tham' then case when v_locale='vi' then 'Hỏi thăm' else 'Morning brief' end else case when v_locale='vi' then 'Tổng kết tuần' else 'Weekly roundup' end end;
  v_next:=atum_private.agent_routine_next_at(v_schedule,v_zone,case when v_key='weekly_roundup' then greatest(clock_timestamp(),a.created_at+interval '3 days') else clock_timestamp() end);
  if v_next is null then continue; end if;
  insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,
    enabled,notifications,next_run_at)
  values(a.owner_principal,a.id,p_agent,v_title,case when v_key='hoi_tham' then atum_private.hoi_tham_instruction_v5(v_locale) else atum_private.weekly_roundup_instruction_v1() end,v_schedule,v_zone,true,true,v_next)
  returning * into r;
  insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(p_agent,v_key,r.id);
  v_made:=v_made+1;
  end loop;
  return v_made;
end $function$;

CREATE OR REPLACE FUNCTION atum_private.morning_brief_zone_reconcile(p_owner uuid, p_zone text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare a atum.assistants; r atum_private.agent_routines; v_locale text; v_next timestamptz; changed integer:=0; made integer:=0;
begin
  if p_owner is null or p_zone is null or not exists(select 1 from pg_timezone_names n where n.name=p_zone) then return 0; end if;
  select * into a from atum.assistants s where s.owner_principal=p_owner and s.is_default and s.status='active';
  if not found then return 0; end if;
  select routine.* into r from atum_private.agent_routine_seeds seed join atum_private.agent_routines routine on routine.id=seed.routine
    where seed.agent=a.principal and seed.seed_key='hoi_tham' and routine.owner=a.owner_principal
      and routine.assistant=a.id and routine.agent=a.principal for update of routine;
  if found and p_zone<>r.timezone
    and (r.revision=1 or exists(
      select 1 from atum_private.morning_brief_v5_repairs v5
      where v5.routine=r.id and r.revision=v5.from_revision+1
        and (v5.from_revision=1 or exists(
          select 1 from atum_private.morning_brief_v4_repairs v4
          where v4.routine=r.id and v5.from_revision=v4.from_revision+1
            and (v4.from_revision=1 or (v4.from_revision=2 and exists(
              select 1 from atum_private.morning_brief_v3_repairs v3
              where v3.routine=r.id and v3.from_revision=1)))))))
    and r.timezone='Asia/Ho_Chi_Minh' and r.title='Hỏi thăm'
    and r.schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb and r.enabled and r.notifications
    and r.manual_run_at is null and r.instruction=atum_private.hoi_tham_instruction_v5('vi') then
    v_locale:=case when p_zone in ('Asia/Ho_Chi_Minh','Asia/Saigon') then 'vi' else 'en' end;
    v_next:=atum_private.agent_routine_next_at(r.schedule,p_zone,clock_timestamp());
    if v_next is not null then
      update atum_private.agent_routines set title=case when v_locale='vi' then 'Hỏi thăm' else 'Morning brief' end,
        instruction=atum_private.hoi_tham_instruction_v5(v_locale),timezone=p_zone,next_run_at=v_next,
        revision=revision+1,updated_at=clock_timestamp() where id=r.id;
      changed:=1;
    end if;
  end if;
  select routine.* into r from atum_private.agent_routine_seeds seed
    join atum_private.agent_routines routine on routine.id=seed.routine
    where seed.agent=a.principal and seed.seed_key='weekly_roundup'
      and routine.owner=p_owner and routine.agent=a.principal and routine.assistant=a.id for update of routine;
  if found and r.revision=1 and r.timezone='Asia/Ho_Chi_Minh' and p_zone<>r.timezone
    and r.title='Tổng kết tuần' and r.schedule='{"kind":"weekly","weekdays":[1],"hour":8,"minute":0}'::jsonb
    and r.enabled and r.notifications and r.manual_run_at is null
    and r.instruction=atum_private.weekly_roundup_instruction_v1() then
    update atum_private.agent_routines set timezone=p_zone,
      title=case when p_zone in ('Asia/Ho_Chi_Minh','Asia/Saigon') then 'Tổng kết tuần' else 'Weekly roundup' end,
      next_run_at=atum_private.agent_routine_next_at(r.schedule,p_zone,greatest(clock_timestamp(),a.created_at+interval '3 days')),
      revision=revision+1,updated_at=clock_timestamp() where id=r.id;
    changed:=changed+1;
  end if;
  made:=atum_private.ensure_default_routines(a.principal);
  return changed+made;
end $function$;

drop function if exists atum_private.hoi_tham_instruction_v6(text);
drop table if exists atum_private.morning_brief_v6_repairs;
drop trigger if exists morning_brief_v5_write_guard on atum_private.agent_routines;
create or replace function atum_private.morning_brief_v5_write_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.title not in ('Hỏi thăm','Morning brief') then return new; end if;
  if new.instruction not in (atum_private.hoi_tham_instruction('vi'),atum_private.hoi_tham_instruction('en'),
      atum_private.hoi_tham_instruction_v2('vi'),atum_private.hoi_tham_instruction_v2('en'),
      atum_private.hoi_tham_instruction_v3('vi'),atum_private.hoi_tham_instruction_v3('en'),
      atum_private.hoi_tham_instruction_v4('vi'),atum_private.hoi_tham_instruction_v4('en')) then return new; end if;
  if tg_op='UPDATE' and old.instruction not in (
      atum_private.hoi_tham_instruction('vi'),atum_private.hoi_tham_instruction('en'),
      atum_private.hoi_tham_instruction_v2('vi'),atum_private.hoi_tham_instruction_v2('en'),
      atum_private.hoi_tham_instruction_v3('vi'),atum_private.hoi_tham_instruction_v3('en'),
      atum_private.hoi_tham_instruction_v4('vi'),atum_private.hoi_tham_instruction_v4('en'),
      atum_private.hoi_tham_instruction_v5('vi')) then return new; end if;
  new.instruction:=atum_private.hoi_tham_instruction_v5('en');
  return new;
end $$;
revoke all on function atum_private.morning_brief_v5_write_guard()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create trigger morning_brief_v5_write_guard before insert or update of instruction
  on atum_private.agent_routines for each row execute function atum_private.morning_brief_v5_write_guard();

revoke all on function atum_private.morning_brief_zone_reconcile(uuid,text),atum_private.ensure_default_routines(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
commit;
