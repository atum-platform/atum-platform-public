-- 0385 adds no rows or columns; restoring the 0382/0381 entry points is always clean.
begin;
drop function atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb);
alter function atum.cloud_controller_agent_job_fire_pre_0385(uuid,uuid,text,jsonb) rename to cloud_controller_agent_job_fire;
grant execute on function atum.cloud_controller_agent_job_fire(uuid,uuid,text,jsonb) to service_role;
drop function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint);
alter function atum.cloud_controller_agent_sweep_v2_pre_0385(uuid,text,uuid,jsonb,jsonb,bigint) rename to cloud_controller_agent_sweep_v2;
grant execute on function atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint) to service_role;
drop function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb);
alter function atum.cloud_controller_agent_sweep_pre_0385(uuid,text,uuid,jsonb) rename to cloud_controller_agent_sweep;
grant execute on function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb) to service_role;
drop function atum_private.agent_sweep_native_defer(uuid,jsonb,jsonb);
-- The 0381 arm reconcile, verbatim.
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
commit;
