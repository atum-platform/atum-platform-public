-- Read-only identity seam for a MAS-introspected personal agent access token.
-- Reuse 0465's assistant/identity projection and 0449's human-owner boundary.
-- Hermes agents: the verified subject plus a live Hermes runtime and an active placement session.
-- S2 Matrix device ids are not derivable (moves mint ATUM_S2_<hex>, signup ATUM_HERMES_<uuid>),
-- so no device string is compared there. Legacy controller agents keep the exact
-- matrix_executors device check. No new credential or authority table.
begin;
create function atum.owner_chats_agent_binding(p_issuer text,p_subject text,p_device text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  -- 0132's unique (issuer,mas_user) binds the verified subject, never request IDs.
  -- 0141's canonical assistant binds that agent to its immutable owner.
  select jsonb_build_object('owner',a.owner,'agent',a.principal,
    'issuer',a.issuer,'masUser',a.mas_user,'ownerMasUser',oi.subject)
  into result
  from atum.matrix_agents a
  join atum.principals agent on agent.id=a.principal and agent.kind='agent' and agent.state='active'
  join atum.principals owner on owner.id=a.owner and owner.kind='human' and owner.state='active'
  join atum.assistants s on s.principal=a.principal and s.owner_principal=a.owner and s.status='active'
  join atum.principal_identities oi on oi.principal=a.owner and oi.issuer=a.issuer
  where a.issuer=p_issuer and a.mas_user=p_subject and a.app_id is null
    and (
      exists(select 1 from atum_private.agent_runtime r
        join atum_private.agent_runtime_placements p on p.agent=r.agent and p.owner=r.owner and p.computer=r.computer
        where r.agent=a.principal and r.owner=a.owner and r.runtime='hermes'
          and r.state='active' and r.desired='running' and p.state='active'
          and p.session_id is not null and p.sealed_session is not null and p.session_expires_at>clock_timestamp()
          -- The MAS-verified token still names exactly one device (currentMatrixDevice); its id is
          -- not compared because S2 provisioning and moves mint different device ids.
          and nullif(p_device,'') is not null
        for share of r,p)
      or (
        not exists(select 1 from atum_private.agent_runtime r where r.agent=a.principal
          and (r.runtime<>'controller' or r.state<>'active' or r.desired<>'running'))
        and exists(select 1 from atum.matrix_executors e where e.agent=a.principal
          and e.owner=a.owner and e.device=p_device and e.state='active' for share of e)
      )
    )
  for share of a,agent,owner,s,oi;
  if result is null then raise exception 'matrix_denied' using errcode='42501'; end if;
  return result;
end $$;
revoke all on function atum.owner_chats_agent_binding(text,text,text) from public,anon,authenticated;
grant execute on function atum.owner_chats_agent_binding(text,text,text) to service_role;
commit;
