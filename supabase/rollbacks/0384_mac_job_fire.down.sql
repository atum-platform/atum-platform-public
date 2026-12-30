begin;
do $$ begin
 if exists(select 1 from atum_private.cloud_model_grants where enrollment is null) then
   raise exception '0384 rollback requires draining and retiring Mac grants; preserve ledger evidence'; end if;
end $$;

drop function atum.matrix_agent_job_store_binding(uuid,text);
drop function atum.matrix_agent_job_gateway_context(uuid,uuid,uuid,text);
drop function atum.matrix_agent_job_snapshot(uuid,uuid,jsonb,text,boolean);
drop function atum.matrix_agent_job_canary_set(uuid,uuid,boolean);
alter table atum_private.agent_sweep_state drop column mac_jobs_selected;
create or replace function atum.cloud_controller_agent_job_reconcile_pre_0381(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; l atum_private.matrix_executor_leases; j atum_private.agent_jobs;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or not atum_private.json_keys_exact(p_input,array['profile','operation','leaseToken'])
    or p_input->>'profile'<>'atum.controller-job-reconcile/1'
    or p_input->>'operation'<>'reconcile' or not atum_private.json_uuid(p_input->'leaseToken')
  then raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  select * into l from atum_private.matrix_executor_leases where agent=a.principal
    and executor=p_executor and token=(p_input->>'leaseToken')::uuid
    and expires_at>clock_timestamp() for share;
  if not found then raise exception 'matrix_denied' using detail='stale_term'; end if;
  if atum_private.agent_routine_legacy_state(a.principal)<>'clear'
  then raise exception 'matrix_denied' using detail='legacy_present'; end if;
  update atum_private.agent_jobs set execution_generation=greatest(execution_generation,1),
    clock_state='external',updated_at=clock_timestamp()
    where agent=a.principal and deleted_at is null;
  for j in select x.* from atum_private.agent_jobs x where x.agent=a.principal
      and x.deleted_at is null for update loop
    perform atum_private.agent_job_arm_reconcile(j.job_id);
  end loop;
  return atum.cloud_controller_agent_jobs(p_controller,p_executor,p_credential_digest);
end $fn$;


drop function atum_private.agent_job_reconcile(uuid);

drop function atum.matrix_agent_job_replay_admit(uuid,uuid,uuid,text,boolean,jsonb);

drop trigger job_occurrence_bind on atum_private.cloud_occurrences;
drop function atum_private.job_occurrence_bind();
drop function atum.matrix_agent_job_fire(uuid,uuid,jsonb,text,boolean);
drop function atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb);
drop function atum_private.agent_job_fire(uuid,uuid,jsonb);
alter function atum.cloud_controller_agent_job_fire_pre_0384(uuid,uuid,text,jsonb) rename to cloud_controller_agent_job_fire;
grant execute on function atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb) to service_role;
drop function atum.matrix_agent_job_model_grant_check(uuid,uuid,jsonb,text,boolean);
drop function atum_private.job_model_grant_policy(text,uuid,jsonb);
drop function atum_private.cloud_model_grant_check_pre_0226(text,uuid,text);
drop function atum_private.job_model_grant_check(text,uuid,text);
drop function atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean);
drop function atum_private.cloud_occurrence_complete(uuid,uuid,text,integer);
drop function atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb);
drop function atum_private.job_occurrence(uuid,uuid,uuid,uuid,uuid,jsonb);
drop function atum_private.job_occurrence_fence(uuid);
drop function atum_private.job_placement(uuid,uuid,uuid);
alter function atum_private.cloud_controller_occurrence_pre_0384(uuid,text,uuid,jsonb) rename to cloud_controller_occurrence_pre_0226;
alter function atum_private.cloud_occurrence_complete_pre_0384(uuid,uuid,text,integer) rename to cloud_occurrence_complete;
alter function atum_private.cloud_model_grant_check_pre_0384(text,uuid,text) rename to cloud_model_grant_check_pre_0226;
alter table atum_private.cloud_occurrences drop column placement_authority;
alter table atum_private.cloud_model_grants drop constraint job_grant_executor_kind, alter column enrollment set not null, alter column controller set not null;
alter table atum_private.agent_job_arms drop column placement_authority;
drop function atum_private.matrix_model_eligibility(uuid,uuid,text,text);
alter function atum_private.matrix_model_eligibility_pre_0384(uuid,uuid,text,text) rename to matrix_model_eligibility;
commit;
