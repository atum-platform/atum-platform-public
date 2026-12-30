-- Read-only ownership projection for the trusted chat-host operator.
begin;

create function atum.invite_guard_agent_owners() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce(jsonb_object_agg(a.matrix_user, h.matrix_user order by a.matrix_user), '{}'::jsonb)
  from atum.matrix_agents a
  join atum_private.human_matrix_users h on h.principal = a.owner and h.issuer = a.issuer
  join atum.principals participant on participant.id = a.principal
  where a.issuer = 'https://auth.atumplatform.com/'
    and a.matrix_user ~ '^@agent-[0-9a-f]{20}:atumplatform[.]com$'
    and h.matrix_user ~ '^@[a-z0-9._=/-]{1,255}:atumplatform[.]com$'
    and h.matrix_user !~ '^@(agent|app)-'
    -- Per-owner app proxies also use @agent-* IDs (0150).
    and participant.kind in ('agent', 'app') and participant.state = 'active'
    -- Retiring a named assistant leaves its Matrix principal active (0146).
    and not exists (select 1 from atum.assistants s
      where s.principal = a.principal and s.status = 'retired')
    and exists (select 1 from atum.principals p
      where p.id = a.owner and p.kind = 'human' and p.state = 'active')
$$;

revoke all on function atum.invite_guard_agent_owners() from public, anon, authenticated, service_role;
grant execute on function atum.invite_guard_agent_owners() to atum_ratelimit_preparer;

commit;
