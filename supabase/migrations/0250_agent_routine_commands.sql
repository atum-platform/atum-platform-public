-- 0250: the agent's own routine commands and the default-routine seed.
--
-- (b) atum.cloud_controller_agent_routine_command is the SQL half of
--     atum.agent-routines/1.2 `POST /cloud/controller/executors/{id}/routines/commands`.
--     The agent (the cloud `cronjob` proxy) writes the SAME rows as the owner's phone/desktop:
--     it delegates to 0230's atum.matrix_agent_routine_mutate, so CAS, request replay, the quota of
--     64 and the legacy-inventory gate are one implementation. Identity comes only from the
--     authenticated executor binding (atum_private.cloud_controller_assistant); the body carries
--     none. Domain refusals are returned as the contract's closed result forms, not as errors.
--     `interval` is a schedule kind the 1.1 type admits but 0230's authority has not activated, so
--     it is refused with `unsupported_schedule` (1.2 A1), never dropped and never reported invalid.
--
-- (c) agent_routine_seeds + atum_private.ensure_default_routines seed the Main agent's first
--     routine ("Hỏi thăm", daily 08:00 in the owner's zone, read-only prompt) as an ordinary row.
--     The receipt stores the routine id and is kept after the routine is deleted, so a deleted
--     seed is never re-created. An existing routine titled "Hỏi thăm" (one the owner made by hand)
--     is adopted by id instead of duplicated. The seed is gated by agent_routine_seed_settings
--     (default row OFF; a per-agent row overrides the default) and is called after an enrollment
--     becomes active (placement) and after every inventory write. Both call sites are triggers, so
--     no 0159/0169/0212/0230 body is replaced; a seed failure only warns and never blocks either.
--
-- Depends on 0230 (routines) and 0247 (owner time zone). Rollback: supabase/rollbacks/0250_agent_routine_commands.down.sql.
begin;

do $$ begin
  if to_regprocedure('atum.matrix_agent_routine_mutate(uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.matrix_agent_routines(uuid,uuid)') is null
    or to_regprocedure('atum_private.agent_routine_next_at(jsonb,text,timestamptz)') is null then
    raise exception '0250 refused: 0230 (agent routines) must be applied first';
  end if;
  if to_regclass('atum_private.owner_time_zones') is null then
    raise exception '0250 refused: 0247 (owner time zone) must be applied first';
  end if;
  if to_regprocedure('atum_private.cloud_controller_assistant(uuid,uuid,text)') is null
    or to_regclass('atum_private.cloud_enrollments') is null then
    raise exception '0250 refused: the cloud controller authority is missing';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- (c) seeds
-- ---------------------------------------------------------------------------
create table atum_private.agent_routine_seed_settings (
  seed_key text not null check (seed_key ~ '^[a-z][a-z0-9_]{0,31}$'),
  agent uuid references atum.principals(id) on delete cascade,
  enabled boolean not null,
  updated_at timestamptz not null default clock_timestamp()
);
-- One default row per seed (agent null) and at most one override per agent.
create unique index agent_routine_seed_settings_key
  on atum_private.agent_routine_seed_settings(seed_key,coalesce(agent,'00000000-0000-0000-0000-000000000000'::uuid));
alter table atum_private.agent_routine_seed_settings enable row level security;
revoke all on atum_private.agent_routine_seed_settings from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
-- Default OFF: nothing seeds until an operator turns the default (or one agent) on.
insert into atum_private.agent_routine_seed_settings(seed_key,agent,enabled) values('hoi_tham',null,false);

create table atum_private.agent_routine_seeds (
  agent uuid not null references atum.principals(id) on delete cascade,
  seed_key text not null check (seed_key ~ '^[a-z][a-z0-9_]{0,31}$'),
  -- No foreign key: the receipt outlives the routine, which is the point.
  routine uuid not null,
  seeded_at timestamptz not null default clock_timestamp(),
  primary key(agent,seed_key)
);
alter table atum_private.agent_routine_seeds enable row level security;
revoke all on atum_private.agent_routine_seeds from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.ensure_default_routines(p_agent uuid)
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

-- Seeding is best effort at both call sites: a failure here must never fail a trust report or an
-- inventory write, and the next inventory write retries.
create function atum_private.agent_routine_seed_on_enrollment() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.kind='cloud' and new.state='active' then
    begin perform atum_private.ensure_default_routines(new.agent);
    exception when others then raise warning '0250: default routine seed failed (enrollment): %',sqlerrm; end;
  end if;
  return null;
end $$;
create trigger agent_routine_seed_after_enrollment
  after insert or update of state on atum_private.cloud_enrollments
  for each row when (new.state='active')
  execute function atum_private.agent_routine_seed_on_enrollment();

create function atum_private.agent_routine_seed_on_inventory() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  begin perform atum_private.ensure_default_routines(new.agent);
  exception when others then raise warning '0250: default routine seed failed (inventory): %',sqlerrm; end;
  return null;
end $$;
create trigger agent_routine_seed_after_inventory
  after insert or update on atum_private.agent_routine_inventory
  for each row execute function atum_private.agent_routine_seed_on_inventory();

-- ---------------------------------------------------------------------------
-- (b) the agent's command route
-- ---------------------------------------------------------------------------
create function atum_private.agent_routine_command_refused(p_operation text,p_reason text,p_revision bigint default null)
returns jsonb language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_strip_nulls(jsonb_build_object('profile','atum.agent-routine-command-result/1','operation',p_operation,
    'outcome','refused','reason',p_reason,'revision',p_revision));
$$;

create function atum.cloud_controller_agent_routine_command(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; op text; body jsonb; res jsonb; snap jsonb; schedule jsonb; routine_id uuid;
  current_revision bigint; msg text; det text;
begin
  -- Owner, assistant and agent come from the authenticated executor binding and nothing else.
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or p_input->>'profile' is distinct from 'atum.agent-routine-command/1'
    or coalesce(p_input->>'operation','') not in ('list','create','update','run','delete') then
    raise exception 'matrix_invalid'; end if;
  op:=p_input->>'operation';
  body:=p_input-'profile';

  if op='list' then
    if not atum_private.agent_routine_exact(p_input,array['profile','operation']) then
      return jsonb_build_object('profile','atum.agent-routine-command-result/1','operation',op,
        'outcome','error','reason','invalid'); end if;
    snap:=atum.matrix_agent_routines(a.owner_principal,a.id);
    return jsonb_build_object('profile','atum.agent-routine-command-result/1','operation','list',
      'serverTime',snap->'serverTime','legacyState',snap->'legacyState','routines',snap->'routines');
  end if;

  -- A valid schedule kind that 0230 has not activated is refused with its reason, not dropped.
  if op in ('create','update') then
    schedule:=body->'schedule';
    if jsonb_typeof(schedule)='object' and schedule->>'kind'='interval' then
      if atum_private.agent_routine_exact(schedule,array['kind','everyHours'])
        and jsonb_typeof(schedule->'everyHours')='number'
        and (schedule->>'everyHours') ~ '^[1-9][0-9]{0,3}$' and (schedule->>'everyHours')::integer<=8760 then
        return atum_private.agent_routine_command_refused(op,'unsupported_schedule');
      end if;
      return jsonb_build_object('profile','atum.agent-routine-command-result/1','operation',op,
        'outcome','error','reason','invalid');
    end if;
  end if;

  begin
    res:=atum.matrix_agent_routine_mutate(a.owner_principal,a.id,body);
  exception when others then
    get stacked diagnostics msg=message_text,det=pg_exception_detail;
    if msg='matrix_conflict' then return atum_private.agent_routine_command_refused(op,'request_conflict');
    elsif msg='revision_conflict' then
      routine_id:=(body->>'routineId')::uuid;
      select r.revision into current_revision from atum_private.agent_routines r
        where r.id=routine_id and r.owner=a.owner_principal and r.assistant=a.id;
      if current_revision is null then return atum_private.agent_routine_command_refused(op,'not_found'); end if;
      return atum_private.agent_routine_command_refused(op,'revision_conflict',current_revision);
    elsif msg='matrix_quota' then return atum_private.agent_routine_command_refused(op,'quota');
    elsif msg='matrix_not_found' then return atum_private.agent_routine_command_refused(op,'not_found');
    elsif msg='matrix_denied' then
      return atum_private.agent_routine_command_refused(op,
        case when det='legacy_schedules_present' then 'legacy_schedules_present' else 'denied' end);
    elsif msg='matrix_invalid' then
      return jsonb_build_object('profile','atum.agent-routine-command-result/1','operation',op,
        'outcome','error','reason','invalid');
    end if;
    raise;
  end;

  if op='delete' then
    return jsonb_build_object('profile','atum.agent-routine-command-result/1','operation','delete',
      'outcome',res->'outcome','routineId',res->'routineId','revision',res->'revision');
  end if;
  return jsonb_build_object('profile','atum.agent-routine-command-result/1','operation',op,'routine',res->'routine');
end $$;

revoke all on function atum_private.ensure_default_routines(uuid),
  atum_private.agent_routine_seed_on_enrollment(),
  atum_private.agent_routine_seed_on_inventory(),
  atum_private.agent_routine_command_refused(text,text,bigint)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_agent_routine_command(uuid,uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent_routine_command(uuid,uuid,text,jsonb) to service_role;

commit;
