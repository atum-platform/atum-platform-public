-- N6a: existing sweep authority, projected into N5 durable arms. Default off per agent.
begin;
set local lock_timeout='10s';
alter table atum_private.agent_sweep_state add column native_job_active boolean not null default false;
alter table atum_private.agent_jobs drop constraint agent_jobs_source_kind_check,
  add constraint agent_jobs_source_kind_check check(source_kind in ('routine','sweep')),
  drop constraint agent_jobs_source_schedule_kind_check,
  add constraint agent_jobs_source_schedule_kind_check check(source_schedule_kind in ('once','daily','weekly','monthly','sweep'));

create function atum_private.agent_sweep_job_project(p_agent uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy;
  j atum_private.agent_jobs; d atum_private.agent_job_definitions;
  r atum_private.agent_routines; n jsonb; e jsonb; h text; rev bigint;
  jid text:='as_'||replace(p_agent::text,'-','');
begin
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  if not found or not s.native_job_active then return; end if;
  select * into p from atum_private.agent_sweep_policy where singleton;
  select * into j from atum_private.agent_jobs where job_id=jid for update;
  select * into d from atum_private.agent_job_definitions where job_id=jid and definition_revision=j.definition_revision;
  -- Reuse Hermes definition shape; interval is descriptive. The durable due pointer is authoritative.
  r.id:=p_agent; r.title:='Follow-up sweep'; r.instruction:='Evaluate trusted sweep evidence using the sweep execution profile.';
  r.schedule:=jsonb_build_object('kind','daily','hour',8,'minute',0);
  n:=atum_private.agent_job_native_definition(r)||jsonb_build_object('id',jid,
    'origin',jsonb_build_object('platform','atum','kind','managed_job','job_id',jid),
    'schedule',jsonb_build_object('kind','interval','minutes',p.source_interval_ms/60000,'display','Managed sweep'),
    'schedule_display','Managed sweep','model',p.everyday_model,'reasoning_effort',p.everyday_effort,
    'enabled_toolsets','[]'::jsonb);
  e:=jsonb_build_object('profile','atum.managed-sweep-extension/1',
    'source',jsonb_build_object('kind','sweep','agentPrincipal',p_agent,'occurrenceScheduleId','sys_followup_sweep_v1'),
    'sweep',jsonb_build_object('settingsRevision',s.settings_revision,'policyVersion',p.version,
      'policyDigest',p.policy_digest,'occurrenceDefinitionDigest',p.definition_digest,
      'intervalMs',p.source_interval_ms,'quietMs',p.quiet_ms,
      'normalStartHour',p.normal_start_hour,'normalEndHour',p.normal_end_hour,
      'warmupOffsetsMs',to_jsonb(p.warmup_offsets_ms),
      'warmupAnchorAt',case when s.warmup_anchor_at is null then null else floor(extract(epoch from s.warmup_anchor_at)*1000) end,
      'warmupNextIndex',s.warmup_next_index,
      'nextDueAt',floor(extract(epoch from s.next_due_at)*1000),
      'warmupNextDueAt',case when s.warmup_next_due_at is null then null else floor(extract(epoch from s.warmup_next_due_at)*1000) end),
    'execution',jsonb_build_object('class','sweep','budgetClass','sweep',
      'admission','agent-sweep','requestId','armId','executionProfile','atum.native-sweep/1'));
  if d.job_id is not null and d.native_definition=n and d.atum_extension=e then
    rev:=d.definition_revision; h:=d.definition_digest;
  else
    rev:=coalesce(j.definition_revision,0)+1;
    h:=atum_private.agent_job_definition_digest(jid,rev,n,e);
    insert into atum_private.agent_job_definitions(job_id,definition_revision,definition_digest,native_definition,atum_extension)
      values(jid,rev,h,n,e);
  end if;
  insert into atum_private.agent_jobs(job_id,owner,assistant,agent,source_kind,source_id,
    definition_revision,definition_digest,execution_generation,clock_state,enabled,source_schedule_kind,
    scheduled_next_run_at,manual_run_at,last_claimed_at,created_at)
    values(jid,s.owner,s.assistant,s.agent,'sweep',s.agent,rev,h,1,'external',s.enabled,'sweep',
      least(s.next_due_at,s.warmup_next_due_at),null,s.last_claimed_at,clock_timestamp())
    on conflict(job_id) do update set definition_revision=excluded.definition_revision,
      definition_digest=excluded.definition_digest,enabled=excluded.enabled,
      scheduled_next_run_at=excluded.scheduled_next_run_at,last_claimed_at=excluded.last_claimed_at,
      updated_at=clock_timestamp();
  if s.active_occurrence is null then perform atum_private.agent_job_arm_reconcile(jid); end if;
end $fn$;
create function atum_private.agent_sweep_job_trigger() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare s record;
begin
  if tg_table_name='agent_sweep_policy' then
    for s in select agent from atum_private.agent_sweep_state where native_job_active order by agent loop
      perform atum_private.agent_sweep_job_project(s.agent);
    end loop;
  elsif tg_op='DELETE' then
    update atum_private.agent_jobs set enabled=false,deleted_at=clock_timestamp(),scheduled_next_run_at=null
      where source_kind='sweep' and agent=old.agent;
    update atum_private.agent_job_arms set state='cancelled',updated_at=clock_timestamp()
      where agent=old.agent and job_id='as_'||replace(old.agent::text,'-','') and state in ('armed','claimed');
    return old;
  else perform atum_private.agent_sweep_job_project(new.agent); end if;
  return new;
end $fn$;
create trigger native_sweep_job_state after insert or update or delete on atum_private.agent_sweep_state
  for each row execute function atum_private.agent_sweep_job_trigger();
create trigger native_sweep_job_policy after update on atum_private.agent_sweep_policy
  for each row execute function atum_private.agent_sweep_job_trigger();

alter function atum.cloud_controller_agent_job_reconcile(uuid,uuid,text,jsonb) rename to cloud_controller_agent_job_reconcile_pre_0381;
create function atum.cloud_controller_agent_job_reconcile(p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants; result jsonb;
begin
  if p_input->>'profile'='atum.controller-job-reconcile/2' then
    a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
    perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||a.principal::text,316));
    -- N5 performs strict shape, lease, credential and legacy inventory validation.
    result:=atum.cloud_controller_agent_job_reconcile_pre_0381(p_controller,p_executor,p_credential_digest,
      jsonb_set(p_input,'{profile}','"atum.controller-job-reconcile/1"'));
    perform atum_private.agent_sweep_ensure_v11(a.owner_principal,a.id);
    update atum_private.agent_sweep_state set native_job_active=true where agent=a.principal;
    return atum.cloud_controller_agent_jobs(p_controller,p_executor,p_credential_digest);
  end if;
  return atum.cloud_controller_agent_job_reconcile_pre_0381(p_controller,p_executor,p_credential_digest,p_input);
end $fn$;

-- The common admission fence covers v1, warm-up v1.1, source-registry v2 and v2.1.
-- Old receipt retries remain reachable; dispatch/settlement are deliberately untouched.
create function atum_private.agent_sweep_job_admit(p_agent uuid,p_executor uuid,p_lease uuid,p_input jsonb)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  if not exists(select 1 from atum_private.agent_sweep_state where agent=p_agent and native_job_active)
    or exists(select 1 from atum_private.cloud_occurrences where agent=p_agent
      and sweep_claim_request=(p_input->>'requestId')::uuid) then return; end if;
  if not exists(select 1 from atum_private.agent_job_arms a join atum_private.agent_jobs j on j.job_id=a.job_id
    where a.id=(p_input->>'requestId')::uuid and a.agent=p_agent and j.source_kind='sweep'
      and a.state='claimed' and a.executor=p_executor and a.lease_token=p_lease
      and a.claim_expires_at>clock_timestamp() and j.enabled and j.deleted_at is null
      and a.execution_generation=j.execution_generation) then
    raise exception 'matrix_denied' using detail='native_sweep_arm_required';
  end if;
end $fn$;

alter function atum_private.agent_sweep_claim(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean)
  rename to agent_sweep_claim_pre_0381;
create function atum_private.agent_sweep_claim(p_owner uuid,p_agent uuid,p_assistant uuid,p_executor uuid,p_execution_home text,
  p_lease_token uuid,p_lease_expires timestamptz,p_authority jsonb,p_input jsonb,p_queue boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  perform atum_private.agent_sweep_job_admit(p_agent,p_executor,p_lease_token,p_input);
  return atum_private.agent_sweep_claim_pre_0381(p_owner,p_agent,p_assistant,p_executor,p_execution_home,
    p_lease_token,p_lease_expires,p_authority,p_input,p_queue);
end $fn$;

alter function atum_private.agent_sweep_claim_v11(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean)
  rename to agent_sweep_claim_v11_pre_0381;
create function atum_private.agent_sweep_claim_v11(p_owner uuid,p_agent uuid,p_assistant uuid,p_executor uuid,p_execution_home text,
  p_lease_token uuid,p_lease_expires timestamptz,p_authority jsonb,p_input jsonb,p_queue boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  if exists(select 1 from atum_private.agent_sweep_state where agent=p_agent and native_job_active)
    and not exists(select 1 from atum_private.cloud_occurrences where agent=p_agent and sweep_claim_request=(p_input->>'requestId')::uuid)
    and not exists(select 1 from atum_private.agent_job_arms a join atum_private.agent_jobs j
      on j.job_id=a.job_id and j.definition_revision=a.definition_revision and j.definition_digest=a.definition_digest
      where a.agent=p_agent and a.id=(p_input->>'requestId')::uuid) then
    raise exception 'matrix_denied' using detail='stale_sweep_arm';
  end if;
  perform atum_private.agent_sweep_job_admit(p_agent,p_executor,p_lease_token,p_input);
  return atum_private.agent_sweep_claim_v11_pre_0381(p_owner,p_agent,p_assistant,p_executor,p_execution_home,
    p_lease_token,p_lease_expires,p_authority,p_input,p_queue);
end $fn$;

create function atum_private.agent_sweep_job_bind() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if new.kind in ('followup_sweep','warmup_nudge') then
    update atum_private.agent_job_arms set state='fired',occurrence=new.id,terminal_outcome='queued',updated_at=clock_timestamp()
      where id=new.sweep_claim_request and agent=new.agent and state='claimed'
        and executor=new.executor and lease_token=new.lease_token
        and occurrence_at_ms=new.occurrence_at_ms
        and job_id='as_'||replace(new.agent::text,'-','');
    if exists(select 1 from atum_private.agent_sweep_state where agent=new.agent and native_job_active)
      and not found then raise exception 'matrix_denied' using detail='stale_sweep_arm'; end if;
  end if;
  return new;
end $fn$;
create trigger native_sweep_job_bind after insert on atum_private.cloud_occurrences
  for each row execute function atum_private.agent_sweep_job_bind();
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
  v_window:=case when j.source_schedule_kind in ('once','sweep') then 120000 else 7200000 end;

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
      and a.trigger_kind=v_trigger and (a.state in ('armed','claimed')
        or j.source_kind='sweep' and a.state='fired')) then return; end if;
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
      where (j.source_kind<>'sweep' or (j.enabled and j.deleted_at is null
        and candidate.definition_revision=j.definition_revision and candidate.definition_digest=j.definition_digest))
        and candidate.agent=a.principal and candidate.occurrence_at_ms<=floor(extract(epoch from clock_timestamp())*1000)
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
revoke all on function atum_private.agent_sweep_job_project(uuid),
atum_private.agent_sweep_job_trigger(),
atum_private.agent_sweep_job_admit(uuid,uuid,uuid,jsonb),
atum_private.agent_sweep_job_bind(),
atum.cloud_controller_agent_job_reconcile_pre_0381(uuid,uuid,text,jsonb),
atum.cloud_controller_agent_job_reconcile(uuid,uuid,text,jsonb),
atum_private.agent_sweep_claim(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean),
atum_private.agent_sweep_claim_pre_0381(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean),
atum_private.agent_sweep_claim_v11(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean),
atum_private.agent_sweep_claim_v11_pre_0381(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent_job_reconcile(uuid,uuid,text,jsonb) to service_role;

alter function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) rename to cloud_controller_occurrence_pre_0381;
create function atum.cloud_controller_occurrence(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
begin
  if p_input->>'operation'='claim' and p_input->>'scheduleId' like 'as\_%' escape '\' then
    raise exception 'matrix_denied' using detail='sweep_admission_required';
  end if;
  return atum.cloud_controller_occurrence_pre_0381(p_controller,p_credential_digest,p_executor,p_input);
end $fn$;
revoke all on function atum.cloud_controller_occurrence_pre_0381(uuid,text,uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) to service_role;
commit;
