begin;
set local lock_timeout='10s';

do $guard$
begin
  if exists(select 1 from atum_private.cloud_occurrences where outcome_stage is not null) then
    raise exception '0353 rollback refused: typed occurrence outcomes have been recorded';
  end if;
end $guard$;

drop function atum.cloud_controller_agent(uuid,text,uuid,jsonb);
alter function atum_private.cloud_controller_agent_pre_0353(uuid,text,uuid,jsonb) set schema atum;
alter function atum.cloud_controller_agent_pre_0353(uuid,text,uuid,jsonb) rename to cloud_controller_agent;

drop function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb);
alter function atum_private.cloud_controller_occurrence_pre_0353(uuid,text,uuid,jsonb) set schema atum;
alter function atum.cloud_controller_occurrence_pre_0353(uuid,text,uuid,jsonb) rename to cloud_controller_occurrence;

drop function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint);
alter function atum_private.cloud_controller_agent_sweep_v2_pre_0353(uuid,text,uuid,jsonb,jsonb,bigint) set schema atum;
alter function atum.cloud_controller_agent_sweep_v2_pre_0353(uuid,text,uuid,jsonb,jsonb,bigint)
  rename to cloud_controller_agent_sweep_v2;

drop function atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint);
alter function atum_private.matrix_agent_sweep_executor_v2_pre_0353(uuid,uuid,jsonb,text,boolean,jsonb,bigint) set schema atum;
alter function atum.matrix_agent_sweep_executor_v2_pre_0353(uuid,uuid,jsonb,text,boolean,jsonb,bigint)
  rename to matrix_agent_sweep_executor_v2;

drop function atum_private.cloud_occurrence_json(atum_private.cloud_occurrences);
alter function atum_private.cloud_occurrence_json_pre_0353(atum_private.cloud_occurrences)
  rename to cloud_occurrence_json;
drop function atum_private.cloud_occurrence_outcome_store(uuid,jsonb);
drop function atum_private.occurrence_outcome_json(atum_private.cloud_occurrences);
drop function atum_private.occurrence_outcome_valid(jsonb,text);

alter table atum_private.cloud_occurrences
  drop constraint cloud_occurrences_sweep_failure_code_check,
  drop constraint cloud_occurrences_outcome_record_check,
  drop constraint cloud_occurrences_native_execution_id_check,
  drop constraint cloud_occurrences_native_job_id_check,
  drop constraint cloud_occurrences_outcome_disposition_check,
  drop constraint cloud_occurrences_outcome_code_check,
  drop constraint cloud_occurrences_outcome_stage_check,
  drop column sweep_failure_code,
  drop column native_execution_id,
  drop column native_job_id,
  drop column outcome_disposition,
  drop column outcome_retryable,
  drop column outcome_code,
  drop column outcome_stage;

revoke all on function atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint),
  atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint),
  atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint)
  to service_role;

commit;
