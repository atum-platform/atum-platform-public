-- Roll 0327 back to 0274's v3 seeding, zone-reconcile and write-guard paths.
-- Existing routine rows are owner data and remain untouched, including rows already moved to
-- the v4 text. Customized and deleted routines remain customized or deleted. Repeatable.
begin;

do $$ begin
  if to_regprocedure('atum_private.hoi_tham_instruction_v3(text)') is null then
    raise exception '0327 rollback refused: 0274 prompt helper is missing';
  end if;
end $$;

drop trigger if exists morning_brief_v4_write_guard on atum_private.agent_routines;
drop function if exists atum_private.morning_brief_v4_write_guard();
drop function if exists atum_private.morning_brief_v4_repair();

-- 0274's bodies, restored verbatim except for comments.
create or replace function atum_private.ensure_default_routines(p_agent uuid)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; v_key constant text:='hoi_tham';
  v_schedule constant jsonb:='{"kind":"daily","hour":8,"minute":0}';
  v_enabled boolean; v_routine uuid; v_zone text; v_next timestamptz; v_locale text; v_title text; r atum_private.agent_routines;
begin
  select * into a from atum.assistants s where s.principal=p_agent and s.is_default and s.status='active';
  if not found then return 0; end if;
  select s.enabled into v_enabled from atum_private.agent_routine_seed_settings s where s.seed_key=v_key and s.agent=p_agent;
  if not found then
    select s.enabled into v_enabled from atum_private.agent_routine_seed_settings s where s.seed_key=v_key and s.agent is null;
  end if;
  if not coalesce(v_enabled,false) then return 0; end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-seed:'||p_agent::text,228));
  if exists(select 1 from atum_private.agent_routine_seeds where agent=p_agent and seed_key=v_key) then return 0; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-quota:'||a.id::text,228));

  select id into v_routine from atum_private.agent_routines
    where owner=a.owner_principal and assistant=a.id and title in ('Hỏi thăm','Morning brief') order by created_at,id limit 1;
  if found then
    insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(p_agent,v_key,v_routine);
    return 0;
  end if;
  if (select count(*) from atum_private.agent_routines where owner=a.owner_principal and assistant=a.id)>=64 then
    return 0;
  end if;

  select z.zone into v_zone from atum_private.owner_time_zones z
    where z.owner=a.owner_principal and exists(select 1 from pg_timezone_names n where n.name=z.zone);
  if not found then return 0; end if;
  v_locale:=case when v_zone in ('Asia/Ho_Chi_Minh','Asia/Saigon') then 'vi' else 'en' end;
  v_title:=case when v_locale='vi' then 'Hỏi thăm' else 'Morning brief' end;
  v_next:=atum_private.agent_routine_next_at(v_schedule,v_zone,clock_timestamp());
  if v_next is null then return 0; end if;
  insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,
    enabled,notifications,next_run_at)
  values(a.owner_principal,a.id,p_agent,v_title,atum_private.hoi_tham_instruction_v3(v_locale),v_schedule,v_zone,true,true,v_next)
  returning * into r;
  insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(p_agent,v_key,r.id);
  return 1;
end $$;

create or replace function atum_private.morning_brief_zone_reconcile(p_owner uuid,p_zone text)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; r atum_private.agent_routines; v_locale text; v_next timestamptz;
  changed integer:=0; made integer:=0;
begin
  if p_owner is null or p_zone is null
    or not exists(select 1 from pg_timezone_names n where n.name=p_zone) then return 0; end if;
  select * into a from atum.assistants s
    where s.owner_principal=p_owner and s.is_default and s.status='active';
  if not found then return 0; end if;

  select routine.* into r from atum_private.agent_routine_seeds seed
    join atum_private.agent_routines routine on routine.id=seed.routine
    where seed.agent=a.principal and seed.seed_key='hoi_tham'
      and routine.owner=a.owner_principal and routine.assistant=a.id and routine.agent=a.principal
    for update of routine;
  if found and p_zone<>r.timezone
    and (r.revision=1 or (r.revision=2 and exists(select 1 from atum_private.morning_brief_v3_repairs w
      where w.routine=r.id and w.from_revision=1)))
    and r.timezone='Asia/Ho_Chi_Minh'
    and r.title='Hỏi thăm' and r.schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb
    and r.enabled and r.notifications and r.manual_run_at is null
    and r.instruction in (atum_private.hoi_tham_instruction('vi'),atum_private.hoi_tham_instruction_v2('vi'),
      atum_private.hoi_tham_instruction_v3('vi')) then
    v_locale:=case when p_zone in ('Asia/Ho_Chi_Minh','Asia/Saigon') then 'vi' else 'en' end;
    v_next:=atum_private.agent_routine_next_at(r.schedule,p_zone,clock_timestamp());
    if v_next is not null then
      update atum_private.agent_routines set
        title=case when v_locale='vi' then 'Hỏi thăm' else 'Morning brief' end,
        instruction=atum_private.hoi_tham_instruction_v3(v_locale),
        timezone=p_zone,next_run_at=v_next,revision=revision+1,updated_at=clock_timestamp()
        where id=r.id;
      changed:=1;
    end if;
  end if;
  made:=atum_private.ensure_default_routines(a.principal);
  return changed+made;
end $$;

drop function if exists atum_private.hoi_tham_instruction_v4(text);
drop table if exists atum_private.morning_brief_v4_repairs;

-- Restore 0274's v3 self-healing guard for late v1/v2 system writes.
create or replace function atum_private.morning_brief_v3_write_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.title not in ('Hỏi thăm','Morning brief') then return new; end if;
  if new.instruction not in (atum_private.hoi_tham_instruction('vi'),atum_private.hoi_tham_instruction('en'),
      atum_private.hoi_tham_instruction_v2('vi'),atum_private.hoi_tham_instruction_v2('en')) then
    return new;
  end if;
  if tg_op='UPDATE' and old.instruction not in (
      atum_private.hoi_tham_instruction('vi'),atum_private.hoi_tham_instruction('en'),
      atum_private.hoi_tham_instruction_v2('vi'),atum_private.hoi_tham_instruction_v2('en'),
      atum_private.hoi_tham_instruction_v3('vi'),atum_private.hoi_tham_instruction_v3('en')) then
    return new;
  end if;
  new.instruction:=case when new.instruction in (atum_private.hoi_tham_instruction('vi'),
      atum_private.hoi_tham_instruction_v2('vi'))
    then atum_private.hoi_tham_instruction_v3('vi') else atum_private.hoi_tham_instruction_v3('en') end;
  return new;
end $$;
revoke all on function atum_private.morning_brief_v3_write_guard()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
drop trigger if exists morning_brief_v3_write_guard on atum_private.agent_routines;
create trigger morning_brief_v3_write_guard before insert or update of instruction
  on atum_private.agent_routines for each row execute function atum_private.morning_brief_v3_write_guard();

revoke all on function atum_private.morning_brief_zone_reconcile(uuid,text),
  atum_private.ensure_default_routines(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
