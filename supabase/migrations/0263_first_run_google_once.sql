-- One account-wide first Google run, admitted atomically with its existing platform routine.
-- No new scheduler or funding authority. 0290's full-power policy remains unchanged.
begin;
create table atum_private.first_run_google (
  owner uuid primary key references atum.principals(id) on delete restrict,
  assistant uuid not null,
  routine uuid unique,
  google_revision bigint,
  state text not null check (state in ('admitted','cancelled')),
  created_at timestamptz not null default clock_timestamp()
);
alter table atum_private.first_run_google enable row level security;
revoke all on atum_private.first_run_google from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum.matrix_first_run_google(p_owner uuid,p_assistant uuid,p_action text,p_instruction text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; f atum_private.first_run_google; c atum_private.google_connections;
  created jsonb; request_id uuid; running boolean;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if p_action not in ('admit','cancel') or p_action is null then raise exception 'matrix_invalid'; end if;
  -- Shared with dispatch's existing owner serialization: cancel cannot overtake an admitted dispatch.
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.first-run-google:'||p_owner::text,263));
  select * into f from atum_private.first_run_google where owner=p_owner for update;
  if p_action='cancel' then
    if f.routine is not null then
      select exists(select 1 from atum_private.cloud_occurrences where
        schedule_id=atum_private.agent_routine_schedule_id(f.routine) and state in ('dispatched','completed')) into running;
      if running then return jsonb_build_object('state','in_flight','routineId',f.routine); end if;
      -- Definition revision is checked again by the existing occurrence wrapper before funds are reserved.
      update atum_private.agent_routines set enabled=false,next_run_at=null,manual_run_at=null,revision=revision+1
        where id=f.routine;
    end if;
    insert into atum_private.first_run_google(owner,assistant,state) values(p_owner,a.id,'cancelled')
      on conflict(owner) do update set state='cancelled';
    return jsonb_build_object('state','cancelled');
  end if;
  if f.owner is not null then
    return jsonb_strip_nulls(jsonb_build_object('state',case when f.state='cancelled' then 'cancelled' else 'existing' end,'routineId',f.routine));
  end if;
  if not a.is_default or not atum_private.google_main_agent(p_owner,a.principal) then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.google_connections where owner=p_owner and state='ready' for share;
  if not found then raise exception 'matrix_denied' using detail='not_connected'; end if;
  -- The existing routine authority enforces inventory readiness and quota; dispatch retains eligibility/funding.
  request_id:=md5('atum.first-run-google/1:'||p_owner::text)::uuid;
  created:=atum.matrix_agent_routine_mutate(p_owner,a.id,jsonb_build_object(
    'operation','create','requestId',request_id,'title','Google first look','instruction',p_instruction,
    'schedule',jsonb_build_object('kind','once','runAt',to_char((clock_timestamp()+interval '5 seconds')
      at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')),
    'timezone','UTC','enabled',true,'notifications',false));
  insert into atum_private.first_run_google(owner,assistant,routine,google_revision,state)
    values(p_owner,a.id,(created->'routine'->>'id')::uuid,c.revision,'admitted') returning * into f;
  return jsonb_build_object('state','created','routineId',f.routine);
end $$;

-- This routine cannot be re-run, edited into an unrestricted task, or removed to reset once.
alter function atum.matrix_agent_routine_mutate(uuid,uuid,jsonb) rename to matrix_agent_routine_mutate_pre_0263;
create function atum.matrix_agent_routine_mutate(p_owner uuid,p_assistant uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if exists(select 1 from atum_private.first_run_google where owner=p_owner and routine::text=p_input->>'routineId')
    then raise exception 'matrix_denied'; end if;
  return atum.matrix_agent_routine_mutate_pre_0263(p_owner,p_assistant,p_input);
end $$;

-- Execution profile is server-derived and bound to an immutable first-run routine ID.
alter function atum.cloud_controller_agent_routines(uuid,uuid,text) rename to cloud_controller_agent_routines_pre_0263;
create function atum.cloud_controller_agent_routines(p_controller uuid,p_executor uuid,p_credential_digest text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; a atum.assistants; extra jsonb;
begin
  result:=atum.cloud_controller_agent_routines_pre_0263(p_controller,p_executor,p_credential_digest);
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  select coalesce(jsonb_agg(item || case when f.routine is null then '{}'::jsonb else
    '{"executionProfile":"first-run-google/1"}'::jsonb end),'[]'::jsonb) into extra
    from jsonb_array_elements(result->'routines') item left join atum_private.first_run_google f
      on item->>'scheduleId'=atum_private.agent_routine_schedule_id(f.routine);
  -- Recover a crash after SQL claim but before the producer persisted/enqueued its record.
  select extra || coalesce(jsonb_agg(jsonb_build_object(
    'scheduleId',o.schedule_id,'definitionDigest',o.definition_digest,'nextOccurrenceAt',o.occurrence_at_ms,
    'catchupWindowMs',120000,'title',r.title,'prompt',r.instruction,'notifications',false,
    'executionProfile','first-run-google/1')),'[]'::jsonb) into extra
    from atum_private.first_run_google f join atum_private.agent_routines r on r.id=f.routine
    join atum_private.cloud_occurrences o on o.agent=r.agent and o.schedule_id=atum_private.agent_routine_schedule_id(r.id)
    where f.owner=a.owner_principal and f.assistant=a.id and f.state='admitted' and o.state='claimed'
      and atum_private.agent_routine_effective_at(r) is null;
  return jsonb_set(result,'{routines}',extra);
end $$;

-- Check the primary and exact Google link again at dispatch, before existing admission reserves funds.
alter function atum_private.agent_routine_before_occurrence(uuid,text,uuid,jsonb) rename to agent_routine_before_occurrence_pre_0263;
create function atum_private.agent_routine_before_occurrence(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; o atum_private.cloud_occurrences; f atum_private.first_run_google;
begin
  result:=atum_private.agent_routine_before_occurrence_pre_0263(p_controller,p_credential_digest,p_executor,p_input);
  if result is not null or p_input->>'operation'<>'dispatch' then return result; end if;
  select * into o from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid;
  select * into f from atum_private.first_run_google where routine is not null
    and atum_private.agent_routine_schedule_id(routine)=o.schedule_id and owner=o.owner;
  if f.owner is not null and o.state='claimed' and (f.state<>'admitted'
    or not exists(select 1 from atum.assistants where id=f.assistant and is_default and status='active' and principal=o.agent)
    or not exists(select 1 from atum_private.google_connections where owner=f.owner and revision=f.google_revision and state='ready')) then
    update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
      updated_at=clock_timestamp() where id=o.id returning * into o;
    return atum_private.cloud_occurrence_json(o);
  end if;
  return null;
end $$;
revoke all on function atum.matrix_first_run_google(uuid,uuid,text,text),
  atum.matrix_agent_routine_mutate(uuid,uuid,jsonb),atum.cloud_controller_agent_routines(uuid,uuid,text),
  atum.matrix_agent_routine_mutate_pre_0263(uuid,uuid,jsonb),atum.cloud_controller_agent_routines_pre_0263(uuid,uuid,text),
  atum_private.agent_routine_before_occurrence_pre_0263(uuid,text,uuid,jsonb),
  atum_private.agent_routine_before_occurrence(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_first_run_google(uuid,uuid,text,text),
  atum.matrix_agent_routine_mutate(uuid,uuid,jsonb),atum.cloud_controller_agent_routines(uuid,uuid,text) to service_role;
commit;
