-- Align first-run admission/cancellation with dispatch: owner fence before assistant row locks.
-- CREATE OR REPLACE preserves the existing service-only ACL; 0263 remains immutable.
begin;
create or replace function atum.matrix_first_run_google(p_owner uuid,p_assistant uuid,p_action text,p_instruction text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; f atum_private.first_run_google; c atum_private.google_connections;
  created jsonb; request_id uuid; running boolean;
begin
  if p_action not in ('admit','cancel') or p_action is null then raise exception 'matrix_invalid'; end if;
  -- Shared with dispatch's existing owner serialization: cancel cannot overtake an admitted dispatch.
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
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
commit;
