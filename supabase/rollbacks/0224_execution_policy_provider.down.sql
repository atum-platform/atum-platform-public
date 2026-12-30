-- Roll back H-F only while no owner has saved an execution policy. Once a
-- policy exists, silently restoring the legacy two-mode authority would change
-- which machine may answer and is therefore refused.
begin;

do $$
begin
  if exists(select 1 from atum_private.matrix_execution_policies)
      or exists(select 1 from atum_private.matrix_execution_policy_requests) then
    raise exception '0224 rollback refused: accepted execution policies exist';
  end if;
end $$;

drop function if exists atum.matrix_execution_status(uuid,uuid);
drop function if exists atum.matrix_execution_policy_write(uuid,uuid,jsonb);
drop function if exists atum.matrix_execution_policy_read(uuid,uuid);
drop function if exists atum.matrix_agent_set_answering_mode(uuid,uuid,text,text);
drop function if exists atum.cloud_controller_invocation(uuid,jsonb);
drop function if exists atum.cloud_controller_lease(uuid,jsonb);
drop function if exists atum.matrix_executor_lease(uuid,jsonb);

alter function atum_private.matrix_executor_lease_pre_0224(uuid,jsonb)
  rename to matrix_executor_lease;
alter function atum_private.matrix_executor_lease(uuid,jsonb) set schema atum;
alter function atum_private.cloud_controller_lease_pre_0224(uuid,jsonb)
  rename to cloud_controller_lease;
alter function atum_private.cloud_controller_lease(uuid,jsonb) set schema atum;
alter function atum.cloud_controller_invocation_pre_0224(uuid,jsonb)
  rename to cloud_controller_invocation;
alter function atum_private.matrix_agent_set_answering_mode_pre_0224(uuid,uuid,text,text)
  rename to matrix_agent_set_answering_mode;
alter function atum_private.matrix_agent_set_answering_mode(uuid,uuid,text,text) set schema atum;

create or replace function atum_private.matrix_answering_fenced(p_agent uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_agent is null then return false; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
  return exists(select 1 from atum.matrix_agents where principal=p_agent and answering_mode='cloud');
end $$;

drop function if exists atum_private.matrix_invocation_selected(uuid,jsonb,boolean);
alter function atum_private.matrix_invocation_selected_pre_0224(uuid,jsonb,boolean)
  rename to matrix_invocation_selected;

drop function if exists atum_private.matrix_execution_policy_invocation_guard(uuid,jsonb,boolean);
drop function if exists atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb);
drop function if exists atum_private.matrix_execution_desired(uuid,uuid);
drop function if exists atum_private.matrix_execution_policy_snapshot(uuid,uuid);
drop function if exists atum_private.matrix_execution_inventory(uuid,uuid);
drop function if exists atum_private.matrix_execution_destination(uuid,uuid,uuid);

drop table if exists atum_private.matrix_execution_policy_requests;
drop table if exists atum_private.matrix_execution_policies;

revoke all on function atum.matrix_executor_lease(uuid,jsonb),atum.cloud_controller_lease(uuid,jsonb),
  atum.matrix_invocation(uuid,jsonb),atum.cloud_controller_invocation(uuid,jsonb),
  atum.matrix_agent_set_answering_mode(uuid,uuid,text,text)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.matrix_executor_lease(uuid,jsonb),atum.cloud_controller_lease(uuid,jsonb),
  atum.matrix_invocation(uuid,jsonb),atum.cloud_controller_invocation(uuid,jsonb),
  atum.matrix_agent_set_answering_mode(uuid,uuid,text,text) to service_role;

commit;
