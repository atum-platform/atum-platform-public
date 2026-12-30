-- Drain recorded sessions after withdrawal or an interrupted rotation. Never enumerate
-- the device: a predecessor session on the same device can still be authorized.
begin;

-- Only durable audience/binding denials. A transient runtime or placement failure
-- alone must not turn an otherwise eligible agent's live session into a revocation.
create function atum_private.company_s2_session_withdraw_reason(p_agent uuid) returns text
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select case
    when not atum_private.company_s2_audience_live(p_agent) then 'audience_off'
    when not exists (select 1 from atum.principals a
      where a.id = p_agent and a.kind = 'agent' and a.state = 'active') then 'agent_inactive'
    when not exists (select 1 from atum_private.company_runtime_cutovers c
      join atum_private.company_workspaces w on w.principal = c.company and w.retired_at is null
      join atum.principals o on o.id = c.company and o.kind = 'organization' and o.state = 'active'
      where c.agent = p_agent) then 'company_retired'
    when exists (select 1 from atum_private.company_runtime_cutovers c where c.agent = p_agent and c.kind = 'member')
      and not exists (select 1 from atum_private.company_runtime_cutovers c
        join atum_private.company_private_cos_bindings pb
          on pb.company = c.company and pb.agent = c.agent and pb.membership_incarnation = c.membership_incarnation
        join atum_private.company_private_cos_pairs pr
          on pr.company = pb.company and pr.member = pb.member
          and pr.membership_incarnation = pb.membership_incarnation and pr.state = 'ready'
        join atum_private.company_memberships m
          on m.company = pb.company and m.member = pb.member and m.state = 'active'
          and m.admission_epoch is not distinct from pr.membership_epoch
        where c.agent = p_agent) then 'pair_retired'
  end
$$;

create function atum.company_s2_session_withdrawal_claim(p_after uuid, p_limit integer) returns jsonb
language plpgsql volatile security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_agent uuid;
  v_last uuid;
  v_seen integer := 0;
  v_busy integer := 0;
  v_reason text;
  v_ids jsonb;
  v_items jsonb := '[]';
begin
  if p_limit is null or p_limit not between 1 and 32 then raise exception 'matrix_invalid'; end if;
  for v_agent in
    select x.agent from atum_private.company_s2_matrix_sessions x
    where x.state in ('issuing', 'live', 'revoking') and (p_after is null or x.agent > p_after)
    group by x.agent
    having bool_or(x.state = 'revoking') or atum_private.company_s2_session_withdraw_reason(x.agent) is not null
    order by x.agent limit p_limit
  loop
    -- Advance even past busy agents and issuing-only withdrawals.
    v_last := v_agent;
    v_seen := v_seen + 1;
    if not pg_try_advisory_xact_lock(hashtextextended('company-s2-session:' || v_agent::text, 655)) then
      v_busy := v_busy + 1;
      continue;
    end if;

    -- Recheck under the 0655 lock before its unconditional revoke_begin.
    -- For an eligible agent only drain IDs already superseded by rotation.
    v_reason := atum_private.company_s2_session_withdraw_reason(v_agent);
    if v_reason is not null then
      perform atum.company_s2_sessions_revoke_begin(v_agent);
    end if;
    select coalesce(jsonb_agg(s.mas_session_id order by s.created_at, s.id), '[]') into v_ids
    from (select id, mas_session_id, created_at from atum_private.company_s2_matrix_sessions
      where agent = v_agent and state = 'revoking' order by created_at, id limit 64) s;
    if jsonb_array_length(v_ids) > 0 then
      v_items := v_items || jsonb_build_array(jsonb_build_object('agent', v_agent, 'reason', v_reason, 'revoke', v_ids));
    end if;
  end loop;
  return jsonb_build_object('schemaVersion', 1, 'items', v_items,
    'next', case when v_seen = p_limit then v_last end, 'busy', v_busy);
end
$$;

create function atum.company_s2_session_withdrawal_pending() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('schemaVersion', 1,
    'revoking', count(*) filter (where state = 'revoking'),
    'withdrawableAgents', count(distinct agent) filter (where state in ('issuing', 'live')
      and atum_private.company_s2_session_withdraw_reason(agent) is not null),
    'oldestRevokingAt', min(coalesce(issued_at, created_at)) filter (where state = 'revoking'))
  from atum_private.company_s2_matrix_sessions where state <> 'revoked'
$$;

revoke all on function atum_private.company_s2_session_withdraw_reason(uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.company_s2_session_withdrawal_claim(uuid, integer),
  atum.company_s2_session_withdrawal_pending() from public, anon, authenticated, service_role;
grant execute on function atum.company_s2_session_withdrawal_claim(uuid, integer),
  atum.company_s2_session_withdrawal_pending() to service_role;
notify pgrst, 'reload schema';
commit;
