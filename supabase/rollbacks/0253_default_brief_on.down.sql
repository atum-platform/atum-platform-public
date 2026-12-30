-- Rolls 0253 back to the 0250 state: the default gate goes OFF and ensure_default_routines returns to its 0250 body (one Vietnamese
-- prompt, the "Hỏi thăm" adoption title only). It never deletes a routine or a seed receipt: a brief already seeded stays an
-- ordinary row the owner can delete, and its receipt still prevents a come-back.
-- Repeatable: every step is conditional or idempotent.
begin;

update atum_private.agent_routine_seed_settings set enabled=false,updated_at=clock_timestamp()
  where seed_key='hoi_tham' and agent is null;

drop function if exists atum_private.agent_routine_seed_backfill(integer);

-- 0250's body, verbatim from supabase/migrations/0250_agent_routine_commands.sql.
create or replace function atum_private.ensure_default_routines(p_agent uuid)
returns integer language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; v_key constant text:='hoi_tham'; v_title constant text:='Hỏi thăm';
  v_schedule constant jsonb:='{"kind":"daily","hour":8,"minute":0}';
  v_instruction constant text:=$brief$[Bản tin sáng · việc định kỳ] You are running your owner's morning brief on your own. Only read; do not send, post, buy, delete, schedule or change anything, and do not create or change scheduled jobs. Look at your memory notes and recent conversation for anything dated today or this week: meetings, deadlines, people waiting on the owner. If Google Calendar or Gmail read tools are available, also check today's calendar and mail from the last 24 hours (read-only). Then write ONE message in Vietnamese, warm and plain, no emoji: at most 3 items joined with " · ", each under 140 characters. If nothing needs attention, write one short line saying so. Never invent anything you did not read. Do not answer [SILENT]; always write the message.$brief$;
  v_enabled boolean; v_routine uuid; v_zone text; v_next timestamptz; r atum_private.agent_routines;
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

  select id into v_routine from atum_private.agent_routines
    where owner=a.owner_principal and assistant=a.id and title=v_title order by created_at,id limit 1;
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
  v_next:=atum_private.agent_routine_next_at(v_schedule,v_zone,clock_timestamp());
  if v_next is null then return 0; end if;
  insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,
    enabled,notifications,next_run_at)
  values(a.owner_principal,a.id,p_agent,v_title,v_instruction,v_schedule,v_zone,true,true,v_next)
  returning * into r;
  insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(p_agent,v_key,r.id);
  return 1;
end $$;

drop function if exists atum_private.hoi_tham_instruction(text);

commit;
