begin;

-- Resolve the verified human owner's active primary (is_default) cloud Hermes assistant
-- for /api/mcp/agent-learning. Uniqueness of (owner_principal) where is_default is
-- enforced by assistants_principal_default_key (0141_matrix_agent_continuity.sql).
create function atum.owner_mcp_primary_assistant(p_owner uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object(
    'owner', r.owner,
    'agent', r.agent,
    'runtime', r.runtime,
    'audience', r.audience,
    'state', r.state,
    'desired', r.desired,
    'computer', r.computer,
    'incarnation', r.incarnation,
    'generation', r.generation
  )
  from atum.principals owner
  join atum.assistants s
    on s.owner_principal = owner.id
   and s.is_default = true
   and s.status = 'active'
  join atum.principals agent
    on agent.id = s.principal
   and agent.kind = 'agent'
   and agent.state = 'active'
  join atum.matrix_agents m
    on m.owner = owner.id
   and m.principal = s.principal
   and m.app_id is null
  join atum_private.agent_runtime r
    on r.owner = owner.id
   and r.agent = s.principal
   and r.runtime = 'hermes'
   and r.audience = 'owner'
  join atum_private.cloud_enrollments e
    on e.owner = owner.id
   and e.agent = s.principal
   and e.kind = 'cloud'
   and e.state = 'active'
   and e.trust = 'trusted'
  where owner.id = p_owner
    and owner.kind = 'human'
    and owner.state = 'active'
    and r.computer is not null
    and r.incarnation is not null
  for share of owner, s, agent, m, r, e
$$;

revoke all on function atum.owner_mcp_primary_assistant(uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
grant execute on function atum.owner_mcp_primary_assistant(uuid) to service_role;

commit;
