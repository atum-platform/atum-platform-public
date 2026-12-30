-- Public launch G4-09·ID: propagate a canonical MAS participant's observed lock into
-- the existing principal authority. 0153 owns durable executor/lease withdrawal.
-- No status cache, unlock/restore, polling service or public moderation endpoint.
-- These are service-only reads and an exact-binding CAS, not new admission authority.
begin;

-- Existing executors resolve only through their exact owner/agent binding. Enrollment
-- may also read the canonical target of a not-yet-created executor, before the network
-- status check and mutating begin: an outage must not leave an unknown create behind.
create function atum.matrix_executor_mas_binding(p_owner uuid, p_executor uuid,
  p_agent uuid default null, p_app uuid default null, p_enroll boolean default false)
returns jsonb language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare a atum.matrix_agents; e atum.matrix_executors; target uuid;
begin
  if p_owner is null or p_executor is null or p_enroll is null
    or (p_agent is not null and p_app is not null)
    or (not p_enroll and p_agent is not null) then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=p_executor;
  if found then
    if e.owner<>p_owner then raise exception 'matrix_denied'; end if;
    target:=e.agent;
  elsif not p_enroll then raise exception 'matrix_denied';
  end if;
  if target is not null then
    select * into a from atum.matrix_agents where principal=target and owner=p_owner for share;
  elsif p_app is not null then
    select * into a from atum.matrix_agents where owner=p_owner and app_id=p_app for share;
  else
    a:=atum_private.matrix_local_agent(p_owner,p_agent);
  end if;
  if a.principal is null or a.app_id is distinct from p_app
    or (p_agent is not null and a.principal<>p_agent)
    or not exists(select 1 from atum.principal_identities where principal=p_owner and issuer=a.issuer)
    then raise exception 'matrix_denied'; end if;
  if a.app_id is null and not exists(select 1 from atum.assistants
    where principal=a.principal and owner_principal=p_owner and status='active')
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and state='active'
    and kind=case when a.app_id is null then 'agent' else 'app' end for share;
  if not found then raise exception 'matrix_denied'; end if;
  if target is not null then
    -- Principal/binding before executor, as in admission. Recheck the initial pointer
    -- after acquiring the canonical locks; never return a stale or replaced binding.
    select * into e from atum.matrix_executors where id=p_executor and owner=p_owner for share;
    if not found or e.agent<>a.principal or e.state not in ('creating','rotating','active')
      or (not p_enroll and (e.state<>'active' or e.expires_at is null or e.expires_at<=clock_timestamp()))
      then raise exception 'matrix_denied'; end if;
  end if;
  return jsonb_build_object('issuer',a.issuer,'masUser',a.mas_user,'agentPrincipal',a.principal,'appId',a.app_id);
end $$;

-- The app turn request names a provider fence, not an executor. Resolve its MAS-bound
-- proxy through that existing owner/app/invocation tuple; the external provider itself
-- is not a MAS participant and is never a suspension target. Provider begin still owns
-- the current-version/link, request-hash and one-send admission checks.
create function atum.matrix_app_provider_mas_binding(p_owner uuid,p_app uuid,p_invocation uuid)
returns jsonb language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare ex uuid; result jsonb;
begin
  if p_owner is null or p_app is null or p_invocation is null then raise exception 'matrix_invalid'; end if;
  select i.executor into ex from atum.matrix_invocations i join atum.matrix_agents a
    on a.principal=i.agent and a.owner=i.owner
    where i.fence=p_invocation and i.owner=p_owner and a.app_id=p_app
      and i.state='dispatched' and i.provider_dispatched_at is null and i.expires_at>clock_timestamp();
  if not found then raise exception 'matrix_denied'; end if;
  result:=atum.matrix_executor_mas_binding(p_owner,ex,null,p_app,false);
  -- The fence's agent is rechecked against the exact executor-derived canonical target.
  if not exists(select 1 from atum.matrix_invocations where fence=p_invocation and owner=p_owner
    and executor=ex and agent=(result->>'agentPrincipal')::uuid) then raise exception 'matrix_denied'; end if;
  return result;
end $$;

-- A trusted operator status read names exactly the tuple returned by the read seam.
-- Lock owner -> binding -> agent principal -> executors (0153), never executor first.
-- A stale tuple cannot suspend a replacement, another owner, a human or an unbound row.
create function atum.matrix_suspend_mas_participant(p_owner uuid,p_agent uuid,p_issuer text,p_mas_user text)
returns boolean language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare a atum.matrix_agents;
begin
  if p_owner is null or p_agent is null or p_issuer is null or length(p_issuer) not between 1 and 2048
    or p_mas_user is null or length(p_mas_user) not between 1 and 255 then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner=p_owner and principal=p_agent
    and issuer=p_issuer and mas_user=p_mas_user for share;
  if not found or not exists(select 1 from atum.principal_identities where principal=p_owner and issuer=p_issuer)
    or exists(select 1 from atum.principal_identities where issuer=p_issuer and subject=p_mas_user)
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal
    and kind=case when a.app_id is null then 'agent' else 'app' end for update;
  if not found then raise exception 'matrix_denied'; end if;
  update atum.principals set state='suspended' where id=a.principal and state<>'suspended';
  return true;
end $$;

revoke all on function atum.matrix_executor_mas_binding(uuid,uuid,uuid,uuid,boolean),
  atum.matrix_app_provider_mas_binding(uuid,uuid,uuid),
  atum.matrix_suspend_mas_participant(uuid,uuid,text,text) from public,anon,authenticated;
grant execute on function atum.matrix_executor_mas_binding(uuid,uuid,uuid,uuid,boolean),
  atum.matrix_app_provider_mas_binding(uuid,uuid,uuid),
  atum.matrix_suspend_mas_participant(uuid,uuid,text,text) to service_role;
commit;
