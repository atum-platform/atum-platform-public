begin;
-- Refuse to destroy evidence for a native occurrence; roll back before activation or retain the migration.
do $$ begin
 if exists(select 1 from atum_private.agent_job_arms a join atum_private.agent_jobs j using(job_id)
   where j.source_kind='sweep' and a.occurrence is not null) then raise exception 'unsafe_0381_rollback'; end if;
end $$;
drop trigger native_sweep_job_bind on atum_private.cloud_occurrences;
drop trigger native_sweep_job_state on atum_private.agent_sweep_state;
drop trigger native_sweep_job_policy on atum_private.agent_sweep_policy;
drop function atum_private.agent_sweep_job_bind();
drop function atum_private.agent_sweep_job_trigger();
drop function atum_private.agent_sweep_job_project(uuid);
drop function atum_private.agent_sweep_claim(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean);
alter function atum_private.agent_sweep_claim_pre_0381(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean) rename to agent_sweep_claim;
drop function atum_private.agent_sweep_claim_v11(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean);
alter function atum_private.agent_sweep_claim_v11_pre_0381(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean) rename to agent_sweep_claim_v11;
drop function atum_private.agent_sweep_job_admit(uuid,uuid,uuid,jsonb);
drop function atum.cloud_controller_agent_job_reconcile(uuid,uuid,text,jsonb);
alter function atum.cloud_controller_agent_job_reconcile_pre_0381(uuid,uuid,text,jsonb) rename to cloud_controller_agent_job_reconcile;
grant execute on function atum.cloud_controller_agent_job_reconcile(uuid,uuid,text,jsonb) to service_role;
delete from atum_private.agent_job_arms where job_id in(select job_id from atum_private.agent_jobs where source_kind='sweep');
delete from atum_private.agent_job_definitions where job_id in(select job_id from atum_private.agent_jobs where source_kind='sweep');
delete from atum_private.agent_jobs where source_kind='sweep';
alter table atum_private.agent_sweep_state drop column native_job_active;
alter table atum_private.agent_jobs drop constraint agent_jobs_source_kind_check,
 add constraint agent_jobs_source_kind_check check(source_kind='routine'),
 drop constraint agent_jobs_source_schedule_kind_check,
 add constraint agent_jobs_source_schedule_kind_check check(source_schedule_kind in ('once','daily','weekly','monthly'));
create or replace function atum_private.agent_job_arm_reconcile(p_job text)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare j atum_private.agent_jobs; v_runtime jsonb; v_at bigint; v_trigger text; v_window integer;
begin
  select * into j from atum_private.agent_jobs where job_id=p_job for update;
  if not found then return; end if;
  v_runtime:=atum_private.agent_job_runtime_json(j);
  v_at:=case when v_runtime->'nextOccurrenceAt'='null'::jsonb then null
    else (v_runtime->>'nextOccurrenceAt')::bigint end;
  v_trigger:=v_runtime->>'nextTrigger';
  v_window:=case when j.source_schedule_kind='once' then 120000 else 7200000 end;

  update atum_private.agent_job_arms set state='cancelled',updated_at=clock_timestamp()
    where agent=j.agent and job_id=j.job_id and state='armed'
      and (j.execution_generation=0 or j.clock_state<>'external' or j.deleted_at is not null
        or not j.enabled or v_at is null
        or definition_revision<>j.definition_revision or definition_digest<>j.definition_digest
        or execution_generation<>j.execution_generation or occurrence_at_ms<>v_at
        or trigger_kind<>v_trigger);

  if j.execution_generation=0 or j.clock_state<>'external' or j.deleted_at is not null
    or not j.enabled or v_at is null then return; end if;
  if exists(select 1 from atum_private.agent_job_arms a where a.agent=j.agent and a.job_id=j.job_id
      and a.definition_revision=j.definition_revision and a.definition_digest=j.definition_digest
      and a.execution_generation=j.execution_generation and a.occurrence_at_ms=v_at
      and a.trigger_kind=v_trigger and a.state in ('armed','claimed')) then return; end if;
  insert into atum_private.agent_job_arms(owner,assistant,agent,job_id,definition_revision,
    definition_digest,execution_generation,occurrence_at_ms,trigger_kind,catchup_window_ms,state)
  values(j.owner,j.assistant,j.agent,j.job_id,j.definition_revision,j.definition_digest,
    j.execution_generation,v_at,v_trigger,v_window,'armed');
end $fn$;
create or replace function atum.cloud_controller_agent_job_fire(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; l atum_private.matrix_executor_leases; arm atum_private.agent_job_arms;
  d atum_private.agent_job_definitions; o atum_private.cloud_occurrences; v_op text:=p_input->>'operation';
  v_occurrence uuid; v_outcome text;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or v_op not in ('claim','complete')
    or p_input->>'profile'<>'atum.controller-job-fire/1'
    or not atum_private.json_uuid(p_input->'leaseToken')
    or (v_op='claim' and not atum_private.json_keys_exact(p_input,array['profile','operation','leaseToken']))
    or (v_op='complete' and (not atum_private.json_keys_exact(p_input,
        array['profile','operation','leaseToken','armId','occurrenceId','outcome'])
      or not atum_private.json_uuid(p_input->'armId')
      or (p_input->'occurrenceId'<>'null'::jsonb and not atum_private.json_uuid(p_input->'occurrenceId'))
      or p_input->>'outcome' not in ('queued','missed','daily_cap','terminal')))
  then raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
  select * into l from atum_private.matrix_executor_leases where agent=a.principal
    and executor=p_executor and token=(p_input->>'leaseToken')::uuid
    and expires_at>clock_timestamp() for share;
  if not found then raise exception 'matrix_denied' using detail='stale_term'; end if;

  if v_op='claim' then
    select candidate.* into arm from atum_private.agent_job_arms candidate
      join atum_private.agent_jobs j on j.job_id=candidate.job_id and j.agent=candidate.agent
        and j.execution_generation=candidate.execution_generation and j.clock_state='external'
      where candidate.agent=a.principal and candidate.occurrence_at_ms<=floor(extract(epoch from clock_timestamp())*1000)
        and (candidate.state='armed' or candidate.state='claimed'
          and (candidate.lease_token=(p_input->>'leaseToken')::uuid
            or candidate.claim_expires_at<=clock_timestamp()))
      order by candidate.occurrence_at_ms,candidate.created_at
      for update of candidate skip locked limit 1;
    if not found then return jsonb_build_object('profile','atum.controller-job-fire/1',
      'operation','claimed','agentPrincipal',a.principal,'fire','null'::jsonb); end if;
    update atum_private.agent_job_arms set state='claimed',executor=p_executor,
      lease_token=(p_input->>'leaseToken')::uuid,
      claim_expires_at=least(l.expires_at,clock_timestamp()+interval '120 seconds'),
      updated_at=clock_timestamp() where id=arm.id returning * into arm;
    select * into d from atum_private.agent_job_definitions where job_id=arm.job_id
      and definition_revision=arm.definition_revision and definition_digest=arm.definition_digest;
    return jsonb_build_object('profile','atum.controller-job-fire/1','operation','claimed',
      'agentPrincipal',a.principal,'fire',atum_private.agent_job_definition_json(d)
        ||jsonb_build_object('arm',atum_private.agent_job_arm_json(arm)));
  end if;

  v_occurrence:=case when p_input->'occurrenceId'='null'::jsonb then null
    else (p_input->>'occurrenceId')::uuid end;
  v_outcome:=p_input->>'outcome';
  select * into arm from atum_private.agent_job_arms where id=(p_input->>'armId')::uuid
    and agent=a.principal for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if arm.state='fired' and arm.occurrence is not distinct from v_occurrence
    and arm.terminal_outcome=v_outcome then
    return jsonb_build_object('profile','atum.controller-job-fire/1','operation','completed',
      'agentPrincipal',a.principal,'armId',arm.id,'occurrenceId',arm.occurrence,
      'outcome',arm.terminal_outcome);
  end if;
  if arm.state<>'claimed' or arm.executor<>p_executor
    or arm.lease_token<>(p_input->>'leaseToken')::uuid
  then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  if v_occurrence is null then
    if v_outcome<>'daily_cap' then raise exception 'matrix_invalid' using detail='occurrence_required'; end if;
  else
    select * into o from atum_private.cloud_occurrences where id=v_occurrence and agent=arm.agent
      and schedule_id=arm.job_id and occurrence_at_ms=arm.occurrence_at_ms
      and definition_digest=arm.definition_digest;
    if not found then raise exception 'matrix_conflict' using errcode='PT409',detail='occurrence_mismatch'; end if;
  end if;
  update atum_private.agent_job_arms set state='fired',occurrence=v_occurrence,
    terminal_outcome=v_outcome,updated_at=clock_timestamp() where id=arm.id returning * into arm;
  return jsonb_build_object('profile','atum.controller-job-fire/1','operation','completed',
    'agentPrincipal',a.principal,'armId',arm.id,'occurrenceId',arm.occurrence,
    'outcome',arm.terminal_outcome);
end $fn$;
drop function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb);
alter function atum.cloud_controller_occurrence_pre_0381(uuid,text,uuid,jsonb) rename to cloud_controller_occurrence;
grant execute on function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) to service_role;
commit;
