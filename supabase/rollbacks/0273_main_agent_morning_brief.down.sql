-- Roll 0273 back to 0253's seeding path. Existing routines and receipts are
-- deliberately untouched: customized prompts remain customized and deleted
-- seeded routines remain tombstoned.
begin;

drop trigger if exists agent_routine_seed_after_owner_time_zone on atum_private.owner_time_zones;
drop trigger if exists agent_routine_seed_after_assistant on atum.assistants;
drop function if exists atum_private.agent_routine_seed_on_owner_time_zone();
drop function if exists atum_private.agent_routine_seed_on_assistant();
drop function if exists atum_private.morning_brief_zone_reconcile(uuid,text);

do $$ begin
  if to_regprocedure('atum_private.hoi_tham_instruction(text)') is null then
    raise exception '0273 rollback refused: 0253 prompt helper is missing';
  end if;
end $$;

-- 0253's ensure body, restored without changing any row.
create or replace function atum_private.ensure_default_routines(p_agent uuid)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; v_key constant text:='hoi_tham';
  v_schedule constant jsonb:='{"kind":"daily","hour":8,"minute":0}';
  v_enabled boolean; v_routine uuid; v_zone text; v_next timestamptz; v_locale text; v_title text; r atum_private.agent_routines;
begin
  -- Main agent only (owner decision, LA15 Q2): the owner's default assistant, active.
  select * into a from atum.assistants s where s.principal=p_agent and s.is_default and s.status='active';
  if not found then return 0; end if;
  select s.enabled into v_enabled from atum_private.agent_routine_seed_settings s where s.seed_key=v_key and s.agent=p_agent;
  if not found then
    select s.enabled into v_enabled from atum_private.agent_routine_seed_settings s where s.seed_key=v_key and s.agent is null;
  end if;
  if not coalesce(v_enabled,false) then return 0; end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-seed:'||p_agent::text,228));
  if exists(select 1 from atum_private.agent_routine_seeds where agent=p_agent and seed_key=v_key) then return 0; end if;
  -- The same mutex as an owner/agent create, so the quota count and the insert are one decision.
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-quota:'||a.id::text,228));

  -- A brief the owner made by hand (either language's title) is adopted by id, not duplicated.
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
  v_zone:=coalesce(v_zone,'Asia/Ho_Chi_Minh');
  -- Stopgap language choice (no account locale on the platform yet): Vietnam or unreported -> Vietnamese.
  v_locale:=case when v_zone in ('Asia/Ho_Chi_Minh','Asia/Saigon') then 'vi' else 'en' end;
  v_title:=case when v_locale='vi' then 'Hỏi thăm' else 'Morning brief' end;
  v_next:=atum_private.agent_routine_next_at(v_schedule,v_zone,clock_timestamp());
  if v_next is null then return 0; end if;
  insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,
    enabled,notifications,next_run_at)
  values(a.owner_principal,a.id,p_agent,v_title,atum_private.hoi_tham_instruction(v_locale),v_schedule,v_zone,true,true,v_next)
  returning * into r;
  insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(p_agent,v_key,r.id);
  return 1;
end $$;

drop function if exists atum_private.hoi_tham_instruction_v2(text);

commit;
