-- Harness-only overlay: 0238's rollback/reapply replaces the public lease body
-- underneath the already-applied 0284 wrapper. Restore that reviewed wrapper
-- before final-state suites run; production lineage still gets it from 0284.
create or replace function atum.matrix_executor_lease(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare r jsonb; v_agent uuid; v_generation bigint;
begin
  r:=atum_private.matrix_executor_lease_pre_0284(p_owner,p_input);
  if r->>'held'='true' and p_input->'protocol'='2'::jsonb and not (r ? 'selection') then
    select x.agent into v_agent from atum.matrix_executors x
      where x.id=(p_input->>'executorId')::uuid and x.owner=p_owner;
    if v_agent is null then return r; end if;
    if not exists(select 1 from atum_private.cloud_lease_generations where agent=v_agent) then
      insert into atum_private.cloud_lease_generations(agent,generation)
        values(v_agent,1) on conflict(agent) do nothing;
    end if;
    select generation into v_generation from atum_private.cloud_lease_generations where agent=v_agent;
    r:=r||jsonb_build_object('selection',jsonb_build_object(
      'generation',v_generation,'reason','owner_policy','yield',false));
  end if;
  return r;
end $fn$;
