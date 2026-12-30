begin;
create or replace function atum_private.agent_runtime_google_refusal(p_owner uuid,p_agent uuid) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.google_main_agent(p_owner,p_agent) then return 'not_eligible'; end if;
  if exists(select 1 from atum_private.provider_connections pc
      left join atum_private.provider_connection_policy pp on pp.provider=pc.provider
      where pc.owner=p_owner and pc.state='connected' and pp.google_data is distinct from 'allowed')
    then return 'not_eligible'; end if;
  if coalesce((select s.gates from atum_private.agent_source_gates s where s.owner=p_owner),
      atum_private.agent_source_gate_default())->>'google' is distinct from 'true' then return 'not_eligible'; end if;
  return null;
end $$;

drop table atum_private.agent_runtime_google_fences;
drop table atum_private.google_model_routes;
commit;
