-- Never discard accepted routine definitions or request replay state.
begin;

do $$ begin
  if exists(select 1 from atum_private.agent_routines)
    or exists(select 1 from atum_private.agent_routine_requests) then
    raise exception '0230 rollback refused: routine state exists';
  end if;
end $$;

drop function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb);
alter function atum_private.cloud_controller_occurrence_pre_0230(uuid,text,uuid,jsonb)
  set schema atum;
alter function atum.cloud_controller_occurrence_pre_0230(uuid,text,uuid,jsonb)
  rename to cloud_controller_occurrence;
revoke all on function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) to service_role;

drop function atum_private.agent_routine_before_occurrence(uuid,text,uuid,jsonb);
drop function atum_private.agent_routine_after_claim(jsonb,jsonb);
drop function atum.cloud_controller_agent_routine_inventory(uuid,uuid,text,jsonb);
drop function atum.cloud_controller_agent_routines(uuid,uuid,text);
drop function atum.matrix_agent_routine_runs(uuid,uuid,uuid);
drop function atum.matrix_agent_routine_mutate(uuid,uuid,jsonb);
drop function atum_private.agent_routine_input(text,text,jsonb,text);
drop function atum.matrix_agent_routines(uuid,uuid);
drop function atum_private.agent_routine_json(atum_private.agent_routines);
drop function atum_private.agent_routine_digest(atum_private.agent_routines);
drop function atum_private.agent_routine_effective_at(atum_private.agent_routines);
drop table atum_private.agent_routine_requests;
drop table atum_private.agent_routines;
drop function atum_private.agent_routine_legacy_state(uuid);
drop table atum_private.agent_routine_inventory;
drop function atum_private.agent_routine_next_at(jsonb,text,timestamptz);
drop function atum_private.agent_routine_schedule_id(uuid);
drop function atum_private.agent_routine_schedule_valid(jsonb);
drop function atum_private.agent_routine_exact(jsonb,text[]);

commit;
