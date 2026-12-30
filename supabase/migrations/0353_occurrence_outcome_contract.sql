-- 0353: one typed occurrence outcome for scheduled jobs and follow-up sweeps.
-- Frozen predecessor profiles remain exact. New callers negotiate agent-home/1.9
-- or agent-sweep/2.1; old rows remain nullable and are never rewritten.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.cloud_occurrences') is null
    or to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)') is null
    or to_regprocedure('atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)') is null
    or to_regprocedure('atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint)') is null
    or to_regprocedure('atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint)') is null
  then raise exception '0353 refused: apply the scheduled and source-aware sweep authorities first'; end if;
  if exists(select 1 from pg_attribute where attrelid='atum_private.cloud_occurrences'::regclass
      and attname in ('outcome_stage','outcome_code','outcome_retryable','outcome_disposition',
        'native_job_id','native_execution_id','sweep_failure_code') and not attisdropped)
  then raise exception '0353 refused: occurrence outcome columns already exist'; end if;
end $guard$;

alter table atum_private.cloud_occurrences
  add column outcome_stage text,
  add column outcome_code text,
  add column outcome_retryable boolean,
  add column outcome_disposition text,
  add column native_job_id text,
  add column native_execution_id text,
  add column sweep_failure_code text,
  add constraint cloud_occurrences_outcome_stage_check check(
    outcome_stage in ('policy','script','preflight','model','delivery')),
  add constraint cloud_occurrences_outcome_code_check check(outcome_code in (
    'completed','legacy_unclassified','disabled','not_due','owner_active','pending_work',
    'missing_time_zone','audience_unavailable','source_denied','source_unavailable','source_failed',
    'no_change','model_budget_exhausted','compute_budget_exhausted','unfunded','lease_lost',
    'definition_stale','tools_policy_mismatch','script_failed','script_timeout','preflight_failed',
    'model_failed','result_invalid','submission_unknown','delivery_pending','delivery_failed','stopped')),
  add constraint cloud_occurrences_outcome_disposition_check check(
    outcome_disposition in ('deferred','silent','offer','delivered','failed','stopped','uncertain')),
  add constraint cloud_occurrences_native_job_id_check check(
    native_job_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'),
  add constraint cloud_occurrences_native_execution_id_check check(
    native_execution_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'),
  add constraint cloud_occurrences_outcome_record_check check(
    (outcome_stage is null and outcome_code is null and outcome_retryable is null
      and outcome_disposition is null and native_job_id is null and native_execution_id is null)
    or (outcome_stage is not null and outcome_code is not null and outcome_retryable is not null
      and outcome_disposition is not null and state='completed'
      and ((native_job_id is null and native_execution_id is null)
        or (native_job_id is not null and native_execution_id is not null))
      and (outcome_code not in ('completed','no_change') or outcome_disposition in ('silent','offer','delivered'))
      and (outcome_disposition not in ('silent','offer','delivered') or outcome_code in ('completed','no_change')))),
  add constraint cloud_occurrences_sweep_failure_code_check check(
    sweep_failure_code is null or (kind in ('followup_sweep','warmup_nudge')
      and outcome in ('failed','stopped','uncertain') and sweep_failure_code=outcome_code));

create function atum_private.occurrence_outcome_valid(p_value jsonb,p_expected_disposition text default null)
returns boolean language sql immutable security definer set search_path=pg_catalog,pg_temp as $fn$
  select p_value is not null and jsonb_typeof(p_value)='object'
    and pg_column_size(p_value)<=1024
    and atum_private.json_keys_exact(p_value,array['profile','stage','code','retryable','disposition','native'])
    and p_value->>'profile'='atum.occurrence-outcome/1'
    and p_value->>'stage' in ('policy','script','preflight','model','delivery')
    and p_value->>'code' in (
      'completed','legacy_unclassified','disabled','not_due','owner_active','pending_work',
      'missing_time_zone','audience_unavailable','source_denied','source_unavailable','source_failed',
      'no_change','model_budget_exhausted','compute_budget_exhausted','unfunded','lease_lost',
      'definition_stale','tools_policy_mismatch','script_failed','script_timeout','preflight_failed',
      'model_failed','result_invalid','submission_unknown','delivery_pending','delivery_failed','stopped')
    and jsonb_typeof(p_value->'retryable')='boolean'
    and p_value->>'disposition' in ('deferred','silent','offer','delivered','failed','stopped','uncertain')
    and (p_expected_disposition is null or p_value->>'disposition'=p_expected_disposition)
    and (p_value->>'code' not in ('completed','no_change')
      or p_value->>'disposition' in ('silent','offer','delivered'))
    and (p_value->>'disposition' not in ('silent','offer','delivered')
      or p_value->>'code' in ('completed','no_change'))
    and (p_value->'native'='null'::jsonb or (
      jsonb_typeof(p_value->'native')='object'
      and atum_private.json_keys_exact(p_value->'native',array['jobId','executionId'])
      and p_value->'native'->>'jobId' ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'
      and p_value->'native'->>'executionId' ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$'))
$fn$;

create function atum_private.occurrence_outcome_json(o atum_private.cloud_occurrences)
returns jsonb language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select case when o.outcome_stage is null then null else jsonb_build_object(
    'profile','atum.occurrence-outcome/1','stage',o.outcome_stage,'code',o.outcome_code,
    'retryable',o.outcome_retryable,'disposition',o.outcome_disposition,
    'native',case when o.native_job_id is null then 'null'::jsonb else jsonb_build_object(
      'jobId',o.native_job_id,'executionId',o.native_execution_id) end) end
$fn$;

create function atum_private.cloud_occurrence_outcome_store(p_occurrence uuid,p_value jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare o atum_private.cloud_occurrences; v_existing jsonb;
begin
  if not atum_private.occurrence_outcome_valid(p_value) then
    raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  select * into o from atum_private.cloud_occurrences where id=p_occurrence for update;
  if not found or o.state<>'completed' then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  v_existing:=atum_private.occurrence_outcome_json(o);
  if v_existing is not null then
    if v_existing<>p_value then raise exception 'matrix_conflict' using errcode='PT409',detail='settlement_conflict'; end if;
    return v_existing;
  end if;
  update atum_private.cloud_occurrences set
    outcome_stage=p_value->>'stage',outcome_code=p_value->>'code',
    outcome_retryable=(p_value->>'retryable')::boolean,outcome_disposition=p_value->>'disposition',
    native_job_id=case when p_value->'native'='null'::jsonb then null else p_value->'native'->>'jobId' end,
    native_execution_id=case when p_value->'native'='null'::jsonb then null else p_value->'native'->>'executionId' end,
    sweep_failure_code=case when kind in ('followup_sweep','warmup_nudge')
      and outcome in ('failed','stopped','uncertain') then p_value->>'code' end,
    updated_at=clock_timestamp()
    where id=p_occurrence returning * into o;
  return atum_private.occurrence_outcome_json(o);
end $fn$;

-- Every existing occurrence projection remains byte-compatible unless a new
-- receipt exists; old rows return exactly the predecessor object.
alter function atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)
  rename to cloud_occurrence_json_pre_0353;
create function atum_private.cloud_occurrence_json(o atum_private.cloud_occurrences) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select case when atum_private.occurrence_outcome_json(o) is null
    then atum_private.cloud_occurrence_json_pre_0353(o)
    else atum_private.cloud_occurrence_json_pre_0353(o)
      || jsonb_build_object('occurrenceOutcome',atum_private.occurrence_outcome_json(o)) end
$fn$;

-- Agent-home/1.9. The predecessor function performs the existing completion,
-- home and outbox transaction. This wrapper removes only the negotiated receipt,
-- invokes those exact bytes, then records the receipt in the same transaction.
alter function atum.cloud_controller_agent(uuid,text,uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_agent(uuid,text,uuid,jsonb)
  rename to cloud_controller_agent_pre_0353;
create function atum.cloud_controller_agent(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_receipt jsonb:=p_input->'occurrenceOutcome'; v_expected text; v_result jsonb;
begin
  if v_receipt is null then return atum_private.cloud_controller_agent_pre_0353(
    p_controller,p_credential_digest,p_executor,p_input); end if;
  if p_input->>'operation'<>'commit' or not atum_private.json_uuid(p_input->'occurrenceId') then
    raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  v_expected:=case when p_input->>'outcome'='answered' then
    case when p_input->>'delivery'='silent' then 'silent' else 'delivered' end
    else p_input->>'outcome' end;
  if not atum_private.occurrence_outcome_valid(v_receipt,v_expected) then
    raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  v_result:=atum_private.cloud_controller_agent_pre_0353(
    p_controller,p_credential_digest,p_executor,p_input-'occurrenceOutcome');
  perform atum_private.cloud_occurrence_outcome_store((p_input->>'occurrenceId')::uuid,v_receipt);
  return v_result;
end $fn$;

-- Cloud-execution occurrence completion protocol 4 adds the same receipt. The
-- old protocol-3 request is unchanged and remains the default.
alter function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_occurrence(uuid,text,uuid,jsonb)
  rename to cloud_controller_occurrence_pre_0353;
create function atum.cloud_controller_occurrence(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_receipt jsonb:=p_input->'occurrenceOutcome'; v_result jsonb; v_normalized jsonb;
begin
  if v_receipt is null then return atum_private.cloud_controller_occurrence_pre_0353(
    p_controller,p_credential_digest,p_executor,p_input); end if;
  if p_input->>'operation'<>'complete' or p_input->>'protocol'<>'4'
    or not atum_private.json_uuid(p_input->'occurrenceId')
    or not atum_private.occurrence_outcome_valid(v_receipt,p_input->>'outcome') then
    raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
  v_normalized:=jsonb_set(p_input-'occurrenceOutcome','{protocol}','3'::jsonb);
  v_result:=atum_private.cloud_controller_occurrence_pre_0353(
    p_controller,p_credential_digest,p_executor,v_normalized);
  perform atum_private.cloud_occurrence_outcome_store((p_input->>'occurrenceId')::uuid,v_receipt);
  return atum_private.cloud_occurrence_json((select o from atum_private.cloud_occurrences o
    where o.id=(p_input->>'occurrenceId')::uuid));
end $fn$;

-- Agent-sweep/2.1 uses the complete /2 authority and cursor machinery. Only
-- profile and receipt bytes are adapted around that frozen implementation.
alter function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint)
  set schema atum_private;
alter function atum_private.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint)
  rename to cloud_controller_agent_sweep_v2_pre_0353;
create function atum.cloud_controller_agent_sweep_v2(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb,p_admitted_sources jsonb,
  p_gate_revision bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_v21 boolean:=p_input->>'profile'='atum.agent-sweep/2.1'; v_receipt jsonb;
  v_normalized jsonb:=p_input; v_result jsonb;
begin
  if not v_v21 then return atum_private.cloud_controller_agent_sweep_v2_pre_0353(
    p_controller,p_credential_digest,p_executor,p_input,p_admitted_sources,p_gate_revision); end if;
  if p_input->>'operation'='settle' then
    v_receipt:=p_input->'occurrenceOutcome';
    if not atum_private.occurrence_outcome_valid(v_receipt,
        case when p_input->>'outcome'='answered' then p_input->>'disposition' else p_input->>'outcome' end)
    then raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
    v_normalized:=v_normalized-'occurrenceOutcome';
  end if;
  v_normalized:=jsonb_set(v_normalized,'{profile}',to_jsonb('atum.agent-sweep/2'::text));
  v_result:=atum_private.cloud_controller_agent_sweep_v2_pre_0353(
    p_controller,p_credential_digest,p_executor,v_normalized,p_admitted_sources,p_gate_revision);
  if v_receipt is not null then
    perform atum_private.cloud_occurrence_outcome_store((p_input->>'occurrenceId')::uuid,v_receipt);
    v_result:=v_result||jsonb_build_object('occurrenceOutcome',v_receipt);
  end if;
  return jsonb_set(v_result,'{profile}',to_jsonb('atum.agent-sweep/2.1'::text));
end $fn$;

alter function atum.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint)
  set schema atum_private;
alter function atum_private.matrix_agent_sweep_executor_v2(uuid,uuid,jsonb,text,boolean,jsonb,bigint)
  rename to matrix_agent_sweep_executor_v2_pre_0353;
create function atum.matrix_agent_sweep_executor_v2(
  p_owner uuid,p_assistant uuid,p_input jsonb,p_signer_key_id text,p_signature_valid boolean,
  p_admitted_sources jsonb,p_gate_revision bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_req jsonb:=p_input->'request'; v_receipt jsonb; v_normalized jsonb:=p_input; v_result jsonb;
begin
  if v_req->>'profile'<>'atum.agent-sweep/2.1' then
    return atum_private.matrix_agent_sweep_executor_v2_pre_0353(
      p_owner,p_assistant,p_input,p_signer_key_id,p_signature_valid,p_admitted_sources,p_gate_revision);
  end if;
  if v_req->>'operation'='settle' then
    v_receipt:=v_req->'occurrenceOutcome';
    if not atum_private.occurrence_outcome_valid(v_receipt,
        case when v_req->>'outcome'='answered' then v_req->>'disposition' else v_req->>'outcome' end)
    then raise exception 'matrix_invalid' using errcode='22023',detail='invalid'; end if;
    v_req:=v_req-'occurrenceOutcome';
  end if;
  v_req:=jsonb_set(v_req,'{profile}',to_jsonb('atum.agent-sweep/2'::text));
  v_normalized:=jsonb_set(v_normalized,'{request}',v_req);
  v_result:=atum_private.matrix_agent_sweep_executor_v2_pre_0353(
    p_owner,p_assistant,v_normalized,p_signer_key_id,p_signature_valid,p_admitted_sources,p_gate_revision);
  if v_receipt is not null then
    perform atum_private.cloud_occurrence_outcome_store((p_input->'request'->>'occurrenceId')::uuid,v_receipt);
    v_result:=v_result||jsonb_build_object('occurrenceOutcome',v_receipt);
  end if;
  return jsonb_set(v_result,'{profile}',to_jsonb('atum.agent-sweep/2.1'::text));
end $fn$;

revoke all on function
  atum_private.occurrence_outcome_valid(jsonb,text),
  atum_private.occurrence_outcome_json(atum_private.cloud_occurrences),
  atum_private.cloud_occurrence_outcome_store(uuid,jsonb),
  atum_private.cloud_occurrence_json(atum_private.cloud_occurrences),
  atum_private.cloud_occurrence_json_pre_0353(atum_private.cloud_occurrences),
  atum_private.cloud_controller_agent_pre_0353(uuid,text,uuid,jsonb),
  atum_private.cloud_controller_occurrence_pre_0353(uuid,text,uuid,jsonb),
  atum_private.cloud_controller_agent_sweep_v2_pre_0353(uuid,text,uuid,jsonb,jsonb,bigint),
  atum_private.matrix_agent_sweep_executor_v2_pre_0353(uuid,uuid,jsonb,text,boolean,jsonb,bigint)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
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
