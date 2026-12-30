-- N4-N6 review: keep an activated agent's native sweep arm live.
--
-- 1. Native agents reach agent_sweep_claim only through a claimed arm, and 0381 arms a sweep only
--    while agent_sweep_state.active_occurrence is null. The existing expiry recovery
--    (agent_sweep_recover_expired, 0316) runs only inside a claim, so an occurrence that expired
--    before settlement (controller lost mid-run, claim never taken) left active_occurrence set with
--    no arm and no claim to clear it: sweeps stopped for that agent. jobs/fire claim now runs that
--    same recovery first, under the same sweep-state lock, for activated agents only.
-- 2. A claim-time defer left the arm claimed at its old instant. jobs/fire returns the earliest due
--    arm, so a deferred sweep (cap, funding, owner activity, missing zone) was handed back on every
--    tick and every routine arm due after it starved. A native defer now cancels that arm and moves
--    the matching due pointer to the defer's notBefore, exactly as a dispatch-time defer already
--    does through agent_sweep_cancel_claim; the state trigger re-arms at that instant, which is also
--    the instant the next admission records, so 0381's arm/occurrence binding still holds.
-- 3. Run now on a native routine: the manual arm cancels the scheduled arm, and claiming the manual
--    occurrence re-arms that scheduled instant with the identical 0380 key, which ignores state.
--    The claim died on a unique violation, so Run now never ran. A cancelled arm is now revived.
begin;
set local lock_timeout='10s';

create function atum_private.agent_sweep_native_defer(p_executor uuid,p_input jsonb,p_result jsonb)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent uuid; arm atum_private.agent_job_arms; s atum_private.agent_sweep_state; v_at timestamptz;
begin
  if p_input->>'operation' is distinct from 'claim' or p_result->>'decision' is distinct from 'defer'
    or not atum_private.json_uuid(p_input->'requestId') or not atum_private.json_uuid(p_input->'leaseToken')
    or jsonb_typeof(p_result->'notBefore') is distinct from 'number' then return; end if;
  select e.agent into v_agent from atum_private.cloud_enrollments e where e.executor=p_executor;
  if v_agent is null then return; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||v_agent::text,316));
  select * into arm from atum_private.agent_job_arms where id=(p_input->>'requestId')::uuid and agent=v_agent
    and job_id='as_'||replace(v_agent::text,'-','') and state='claimed' and executor=p_executor
    and lease_token=(p_input->>'leaseToken')::uuid for update;
  if not found then return; end if;
  select * into s from atum_private.agent_sweep_state where agent=v_agent and native_job_active for update;
  if not found then return; end if;
  -- Never hand the same instant straight back: a defer always moves the arm forward.
  v_at:=greatest(to_timestamp((p_result->>'notBefore')::bigint/1000.0),clock_timestamp()+interval '30 seconds');
  update atum_private.agent_job_arms set state='cancelled',updated_at=clock_timestamp() where id=arm.id;
  -- The arm instant is least(next_due_at, warmup_next_due_at) (0381). Move every pointer at that
  -- instant, so equal normal and warm-up dues cannot re-arm the deferred instant immediately.
  if arm.occurrence_at_ms=floor(extract(epoch from s.next_due_at)*1000)::bigint
    or arm.occurrence_at_ms=floor(extract(epoch from s.warmup_next_due_at)*1000)::bigint then
    update atum_private.agent_sweep_state set
      next_due_at=case when arm.occurrence_at_ms=floor(extract(epoch from next_due_at)*1000)::bigint
        then greatest(next_due_at,v_at) else next_due_at end,
      warmup_next_due_at=case when arm.occurrence_at_ms=floor(extract(epoch from warmup_next_due_at)*1000)::bigint
        then greatest(warmup_next_due_at,v_at) else warmup_next_due_at end,
      updated_at=clock_timestamp() where agent=v_agent;
  else
    -- A stale arm: re-project from current state without moving any due pointer.
    perform atum_private.agent_sweep_job_project(v_agent);
  end if;
end $$;

alter function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb) rename to cloud_controller_agent_sweep_pre_0385;
create function atum.cloud_controller_agent_sweep(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  result:=atum.cloud_controller_agent_sweep_pre_0385(p_controller,p_credential_digest,p_executor,p_input);
  perform atum_private.agent_sweep_native_defer(p_executor,p_input,result);
  return result;
end $$;
alter function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint) rename to cloud_controller_agent_sweep_v2_pre_0385;
create function atum.cloud_controller_agent_sweep_v2(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb,
  p_admitted_sources jsonb,p_gate_revision bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  result:=atum.cloud_controller_agent_sweep_v2_pre_0385(p_controller,p_credential_digest,p_executor,p_input,
    p_admitted_sources,p_gate_revision);
  perform atum_private.agent_sweep_native_defer(p_executor,p_input,result);
  return result;
end $$;

alter function atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb) rename to cloud_controller_agent_job_fire_pre_0385;
create function atum.cloud_controller_agent_job_fire(p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare a atum.assistants;
begin
  if jsonb_typeof(p_input)='object' and p_input->>'operation'='claim' then
    a:=atum_private.cloud_controller_assistant(p_controller,p_executor,p_credential_digest);
    if exists(select 1 from atum_private.agent_sweep_state where agent=a.principal and native_job_active) then
      perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||a.principal::text,316));
      -- Existing 0316 semantics: expired claimed -> missed; expired dispatched -> settled uncertain.
      -- Its state update re-arms through the 0381 trigger.
      perform atum_private.agent_sweep_recover_expired(a.principal);
    end if;
  end if;
  return atum.cloud_controller_agent_job_fire_pre_0385(p_controller,p_executor,p_credential_digest,p_input);
end $fn$;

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
  -- The arm key (0380) ignores state. Run now cancels the scheduled arm, and claiming the manual
  -- occurrence restores that same scheduled instant: revive the cancelled arm instead of colliding.
  insert into atum_private.agent_job_arms(owner,assistant,agent,job_id,definition_revision,
    definition_digest,execution_generation,occurrence_at_ms,trigger_kind,catchup_window_ms,state)
  values(j.owner,j.assistant,j.agent,j.job_id,j.definition_revision,j.definition_digest,
    j.execution_generation,v_at,v_trigger,v_window,'armed')
  on conflict(agent,job_id,definition_revision,definition_digest,execution_generation,occurrence_at_ms,trigger_kind)
  do update set state='armed',executor=null,lease_token=null,claim_expires_at=null,occurrence=null,
    terminal_outcome=null,sweep_admission=null,sweep_home_id=null,sweep_home_epoch=null,
    catchup_window_ms=excluded.catchup_window_ms,updated_at=clock_timestamp()
  where atum_private.agent_job_arms.state='cancelled';
end $fn$;

revoke all on function atum_private.agent_sweep_native_defer(uuid,jsonb,jsonb),
  atum_private.agent_job_arm_reconcile(text),
  atum.cloud_controller_agent_sweep_pre_0385(uuid,text,uuid,jsonb),
  atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb),
  atum.cloud_controller_agent_sweep_v2_pre_0385(uuid,text,uuid,jsonb,jsonb,bigint),
  atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint),
  atum.cloud_controller_agent_job_fire_pre_0385(uuid,uuid,text,jsonb),
  atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb) to service_role;
grant execute on function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint) to service_role;
grant execute on function atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb) to service_role;
commit;
