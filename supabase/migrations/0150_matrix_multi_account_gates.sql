-- From one account to many (public launch G4-20 and G4-22, stream DA;
-- runbook docs/operations/matrix-domain-authority.md, "Recovery and activation gates").
--
-- What this changes. DA owns agents, executors, leases and invocations. No principal,
-- handle or ledger table or function changes; provisioning adds app-proxy principals
-- only through the existing atum.matrix_assign_participant.
--   * atum_private.matrix_executor_begin (0146): replaced. Its body is 0146's except for
--     two bounds. Every new executor row, whether an enrollment or the revoked tombstone
--     a DELETE of a never-enrolled UUID leaves, and every re-issued session of an active
--     executor counts against its owner. Revoking an existing executor is never bounded,
--     so withdrawal, retirement, disconnect cleanup and compensation always proceed.
--   * atum_private.matrix_owner_bound: new. The one place the per-owner bounds live, on
--     the existing atum.check_rate_limit facility (0008, 0023). A refusal raises
--     matrix_rate_limited with SQLSTATE PT429 and the seconds to wait in DETAIL.
--   * atum_private.matrix_app_proxy_reservations, atum.matrix_app_proxy_provision_begin
--     and atum.matrix_app_proxy_provision_finish: new. An app proxy's MAS identity was
--     operator-only (0139), the last owner-only gate on the Matrix path. It is now
--     provisioned for its owner the way first sign-in (0144) provisions the default
--     agent: one random reserved account per owner and app, bound through the unchanged
--     atum.matrix_assign_participant, and only while the owner holds their own ready,
--     consented link to an eligible app. Operator provisioning (matrix_assign_app_proxy)
--     stays for special cases.
-- The rollback is supabase/rollbacks/0150_matrix_multi_account_gates.down.sql.
--
-- New functions name pg_temp last: an empty search_path still searches the caller's
-- temporary schema first for type names (0142 explains).

-- ── Per-owner bounds ────────────────────────────────────────────────────────────────────
-- Launch defaults, sized for the largest legitimate account: 50 agents plus a few app
-- proxies enrolled on a new Mac within the hour, each running executor re-issuing its
-- one-hour session about hourly, and a sign-out that withdraws enrollments which never
-- reached the server. A refused request changes nothing (the refusal rolls back its
-- transaction), so a client retries after Retry-After with the same executor.
create function atum_private.matrix_owner_bound(p_owner uuid, p_kind text) returns void
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare
  bound record;
  verdict record;
  known boolean := false;
  retry integer := 0;
begin
  if p_owner is null then raise exception 'matrix_invalid'; end if;
  for bound in select b.window_seconds, b.limit_count from (values
      ('create', 3600, 60), ('create', 86400, 240),
      ('tombstone', 3600, 60), ('tombstone', 86400, 200),
      ('rotate', 3600, 300)) as b(kind, window_seconds, limit_count)
    where b.kind = p_kind
  loop
    known := true;
    select * into verdict from atum.check_rate_limit(
      'matrix-executor-' || p_kind || '-' || bound.window_seconds::text || ':' || p_owner::text,
      bound.limit_count, bound.window_seconds);
    if not verdict.allowed then retry := greatest(retry, verdict.retry_after_seconds); end if;
  end loop;
  if not known then raise exception 'matrix_invalid'; end if;
  if retry > 0 then
    raise exception 'matrix_rate_limited' using errcode = 'PT429', detail = retry::text;
  end if;
end $$;
revoke all on function atum_private.matrix_owner_bound(uuid, text) from public, anon, authenticated;
grant execute on function atum_private.matrix_owner_bound(uuid, text) to service_role;

-- 0146's enrollment, with the two bounds marked 0150. Nothing else differs.
create or replace function atum_private.matrix_executor_begin(p_owner uuid,p_executor uuid,p_action text,p_app uuid,p_version uuid,
  p_agent uuid) returns jsonb
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare a atum.matrix_agents; e atum.matrix_executors; v_action text; v_op uuid:=gen_random_uuid(); v_state text; c jsonb;
begin
  if p_executor is null or p_action not in ('enroll','revoke') or p_action is null
    or (p_app is not null and p_agent is not null) then raise exception 'matrix_invalid'; end if;
  if p_app is not null and p_action='enroll' then
    c:=atum.matrix_app_proxy_context(p_owner,p_app);
    if p_action='enroll' and (c is null or p_version is null or c->>'appVersionId'<>p_version::text)
      then raise exception 'matrix_denied'; end if;
  end if;
  select state into v_state from atum.principals where id=p_owner and kind='human' for share;
  if not found or (p_action='enroll' and v_state<>'active') then raise exception 'matrix_denied'; end if;
  if p_app is null then
    select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
      where x.id=p_executor and x.owner=p_owner and m.app_id is null;
    if a.principal is null then
      a:=atum_private.matrix_local_agent(p_owner,p_agent);
    elsif p_agent is not null and p_agent<>a.principal then raise exception 'matrix_denied';
    else
      perform 1 from atum.matrix_agents where principal=a.principal for share;
      if p_action='enroll' and not exists(select 1 from atum.assistants
        where principal=a.principal and owner_principal=p_owner and status='active') then raise exception 'matrix_denied'; end if;
    end if;
    if a.principal is null then raise exception 'matrix_denied'; end if;
  else
    select * into a from atum.matrix_agents where owner=p_owner and app_id=p_app for share;
    if not found then raise exception 'matrix_denied'; end if;
    if p_action='enroll' and a.installation_id::text is distinct from c->>'installationId'
      then raise exception 'matrix_denied'; end if;
  end if;
  perform 1 from atum.principals where id=a.principal and (state='active' or p_action='revoke') for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- A durable revoked tombstone prevents a late enrollment after cancellation.
  insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,app_version,link_epoch)
    values(p_executor,p_owner,'ATUM_AGENT_'||gen_random_uuid(),v_op,
      case when p_action='enroll' then 'creating' else 'revoked' end,
      a.principal,
      case when p_action='enroll' then (c->>'appVersionId')::uuid end,
      case when p_action='enroll' then (c->>'linkEpoch')::integer end)
    on conflict(id) do nothing;
  if found then
    v_action:=case when p_action='enroll' then 'create' else 'done' end;
    -- 0150: a new row, enrolled or a never-enrolled tombstone, counts against its owner.
    perform atum_private.matrix_owner_bound(p_owner,case when p_action='enroll' then 'create' else 'tombstone' end);
  end if;
  select * into e from atum.matrix_executors where id=p_executor for update;
  if e.owner<>p_owner or e.agent<>a.principal then raise exception 'matrix_denied'; end if;
  if v_action is null then
    if p_action='revoke' then
      v_action:=case when e.state='revoked' then 'done' when e.session_id is null then 'pending' else 'revoke' end;
      if e.state<>'revoked' then
        update atum.matrix_executors set state='revoking',updated_at=clock_timestamp() where id=p_executor;
      end if;
    elsif e.state='active' then
      if p_app is not null and (e.app_version is distinct from p_version
        or e.link_epoch is distinct from (c->>'linkEpoch')::integer) then raise exception 'matrix_denied'; end if;
      -- 0150: re-issuing an active executor's MAS session counts against its owner.
      perform atum_private.matrix_owner_bound(p_owner,'rotate');
      v_action:='rotate';
      update atum.matrix_executors set state='rotating',operation_id=v_op,updated_at=clock_timestamp() where id=p_executor;
    elsif e.state in ('revoked','revoking') then raise exception 'matrix_denied';
    else raise exception 'matrix_pending'; end if;
  end if;
  select * into e from atum.matrix_executors where id=p_executor;
  return jsonb_build_object('action',v_action,'operationId',e.operation_id,'sessionId',e.session_id,
    'deviceId',e.device,'agentPrincipal',a.principal,'masUser',a.mas_user,'userId',a.matrix_user,'issuer',a.issuer) ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('appId',p_app,
      'installationId',a.installation_id,'appVersionId',e.app_version,'linkEpoch',e.link_epoch) end;
end $$;
revoke all on function atum_private.matrix_executor_begin(uuid,uuid,text,uuid,uuid,uuid) from public, anon, authenticated;
grant execute on function atum_private.matrix_executor_begin(uuid,uuid,text,uuid,uuid,uuid) to service_role;

-- ── An app proxy's identity, provisioned for its owner ─────────────────────────────────
-- As first sign-in (0144) and agent creation (0146):
--   1. matrix_app_proxy_provision_begin checks the owner's own ready link and reserves one
--      random, unguessable MAS username per owner and app. A retry reuses it.
--   2. The platform creates that MAS user through its operator client, named as the app.
--   3. matrix_app_proxy_provision_finish binds only the reserved account, through the
--      unchanged matrix_assign_participant, which re-checks the ready link, keeps the
--      account from ever becoming a human principal, and refuses a different binding.
-- At most one reservation, and so one MAS account, per owner and registered app.
create table atum_private.matrix_app_proxy_reservations (
  owner uuid not null references atum.principals (id) on delete restrict,
  app_id uuid not null references atum.apps (id) on delete restrict,
  username text not null unique check (username ~ '^agent-[0-9a-f]{20}$'),
  created_at timestamptz not null default now(),
  primary key (owner, app_id)
);
alter table atum_private.matrix_app_proxy_reservations enable row level security;
revoke all on atum_private.matrix_app_proxy_reservations from public, anon, authenticated, service_role;

create function atum.matrix_app_proxy_provision_begin(p_owner uuid, p_app uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum.matrix_agents;
  v_username text;
begin
  if p_owner is null or p_app is null then raise exception 'matrix_invalid'; end if;
  -- Verified per-user ownership, never a bypass: an active owner's own ready, consented,
  -- provider-acknowledged link to an eligible, uncohorted app. The same projection gates
  -- every proxy enrollment and invocation.
  if atum.matrix_app_proxy_context(p_owner, p_app) is null then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner = p_owner and app_id = p_app;
  if found then
    return jsonb_build_object('state', 'bound', 'agentPrincipal', a.principal, 'matrixUser', a.matrix_user);
  end if;
  insert into atum_private.matrix_app_proxy_reservations (owner, app_id, username)
    values (p_owner, p_app, 'agent-' || encode(extensions.gen_random_bytes(10), 'hex'))
    on conflict (owner, app_id) do nothing;
  select username into v_username from atum_private.matrix_app_proxy_reservations
    where owner = p_owner and app_id = p_app;
  return jsonb_build_object('state', 'create', 'username', v_username);
end $$;

create function atum.matrix_app_proxy_provision_finish(p_owner uuid, p_app uuid, p_issuer text, p_mas_user text,
  p_matrix_user text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.matrix_app_proxy_reservations;
  a atum.matrix_agents;
  v_agent uuid;
begin
  select * into r from atum_private.matrix_app_proxy_reservations where owner = p_owner and app_id = p_app;
  -- Only the account reserved for this owner and app can be bound, whatever the caller passes.
  if not found or p_matrix_user is null or p_matrix_user not like '@' || r.username || ':%'
    or length(p_matrix_user) > 1024 or p_mas_user is null or length(p_mas_user) not between 1 and 255
  then
    raise exception 'matrix_invalid';
  end if;
  v_agent := atum.matrix_assign_participant(p_owner, p_issuer, p_mas_user, p_matrix_user, p_app);
  select * into a from atum.matrix_agents where principal = v_agent and owner = p_owner and app_id = p_app;
  if not found then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('state', 'bound', 'agentPrincipal', a.principal, 'matrixUser', a.matrix_user);
end $$;

revoke all on function atum.matrix_app_proxy_provision_begin(uuid, uuid),
  atum.matrix_app_proxy_provision_finish(uuid, uuid, text, text, text) from public, anon, authenticated;
grant execute on function atum.matrix_app_proxy_provision_begin(uuid, uuid),
  atum.matrix_app_proxy_provision_finish(uuid, uuid, text, text, text) to service_role;
