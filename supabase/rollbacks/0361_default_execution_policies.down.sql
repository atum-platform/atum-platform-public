-- Stop automatic policy creation/fan-out. Saved policies remain valid 0224
-- authority and are deliberately retained; deleting them would discard owner
-- choices and could move live execution.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regprocedure('atum_private.matrix_execution_policy_ensure(uuid,uuid)') is null
    or not exists(select 1 from pg_trigger where tgname='matrix_execution_policy_default_device')
    or not exists(select 1 from pg_trigger where tgname='matrix_execution_policy_default_executor') then
    raise exception '0361 rollback refused: migration is not fully applied';
  end if;
end
$guard$;

drop trigger matrix_execution_policy_default_executor on atum.matrix_executors;
drop trigger matrix_execution_policy_default_device on atum_private.device_services;
drop trigger matrix_execution_policy_default_agent on atum.matrix_agents;
drop trigger matrix_execution_policy_default_assistant on atum.assistants;
drop function atum_private.matrix_execution_policy_backfill();
drop function atum_private.matrix_execution_policy_executor_default();
drop function atum_private.matrix_execution_policy_device_default();
drop function atum_private.matrix_execution_policy_agent_default();
drop function atum_private.matrix_execution_policy_assistant_default();
drop function atum_private.matrix_execution_policy_ensure(uuid,uuid);

-- Restore 0302's placement-aware gate exactly. 0361 only changed cloud
-- admission-refusal precedence; saved policies themselves remain authoritative.
create or replace function atum_private.matrix_execution_policy_lease_gate(
  p_owner uuid,p_agent uuid,p_executor uuid,p_input jsonb,p_readiness jsonb
) returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare home_destination text; destination text; l atum_private.matrix_executor_leases;
begin
  home_destination:=atum_private.agent_home_execution_destination(p_owner,p_agent);
  if home_destination is null then
    return atum_private.matrix_execution_policy_lease_gate_pre_0302(
      p_owner,p_agent,p_executor,p_input,p_readiness);
  end if;
  if p_input->>'operation'='release' then return null; end if;
  destination:=atum_private.matrix_execution_destination(p_owner,p_agent,p_executor);
  if not atum_private.agent_home_executor_matches(p_owner,p_agent,p_executor) then
    select * into l from atum_private.matrix_executor_leases
      where owner=p_owner and agent=p_agent and executor=p_executor for update;
    if found then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
    end if;
    return jsonb_build_object('held',false,'reason','not_preferred');
  end if;
  return null;
end $$;

commit;
