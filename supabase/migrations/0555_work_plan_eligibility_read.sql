begin;

-- The Shell supplies its supported Mac plan set. The request supplies only the agent.
create or replace function atum.device_service_work_plan_eligibility_read(p_owner uuid, p_agent uuid, p_plans text[]) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  eligible boolean;
  can_select boolean;
begin
  perform atum_private.matrix_model_owned_agent(p_owner, p_agent);
  eligible := atum_private.work_agent_eligible(p_owner, p_agent);
  -- Match work_selection_set (0554): only a first choice needs the managed default.
  can_select := exists (
    select 1 from atum_private.matrix_model_choices where owner = p_owner and agent = p_agent
  ) or exists (
    select 1
    from atum_private.matrix_model_policy p join atum_private.matrix_model_catalog c on c.alias='nguyet-thuc' and c.active
    where p.singleton and p.active
  );

  return (
    with connected_facts as (
      select f.provider as plan, f.device_service_id, f.models, f.recorded_at,
             publication.device_service_id is not null as published
      from atum_private.device_services d
      join atum_private.work_subscription_facts f using (device_service_id)
      left join atum_private.device_service_work_t3_mcp publication
        on publication.device_service_id = d.device_service_id
        and publication.expires_at_ms > floor(extract(epoch from statement_timestamp()) * 1000)
      where eligible and d.owner_principal = p_owner and d.state = 'active'
        and f.provider = any(p_plans)
        and atum_private.work_subscription_status(d.device_service_id, f.provider) in ('connected', 'stale')
    ), preferred_models as (
      select distinct on (f.plan, m.value->>'id') f.plan,
        m.value->>'id' as id, m.value->>'displayName' as display_name
      from connected_facts f cross join lateral jsonb_array_elements(f.models) m
      where can_select and f.published
      order by f.plan, m.value->>'id', f.recorded_at desc, f.device_service_id
    ), model_lists as (
      select plan, jsonb_agg(jsonb_build_object('id', id, 'displayName', display_name) order by id) as models
      from preferred_models group by plan
    )
    select jsonb_build_object('plans', coalesce(jsonb_agg(jsonb_build_object(
      'plan', p.plan,
      'status', case
        when not eligible then 'unavailable'
        when m.models is not null then 'selectable'
        when exists (select 1 from connected_facts f where f.plan = p.plan) then 'unavailable'
        else 'connect'
      end,
      'models', coalesce(m.models, '[]'::jsonb)
    ) order by p.ordinality), '[]'::jsonb))
    from unnest(p_plans) with ordinality p(plan, ordinality)
    left join model_lists m on m.plan = p.plan
  );
end $$;

revoke all on function atum.device_service_work_plan_eligibility_read(uuid, uuid, text[])
  from public, anon, authenticated, ledger_service, atum_drive_ingress;
grant execute on function atum.device_service_work_plan_eligibility_read(uuid, uuid, text[]) to service_role;

commit;
