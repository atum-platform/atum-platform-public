-- Rollback of 0150_matrix_multi_account_gates.sql. Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0150_matrix_multi_account_gates.down.sql
-- It restores 0146's atum_private.matrix_executor_begin verbatim, so executor creation,
-- session re-issue and never-enrolled tombstones are unbounded again, and it removes
-- self-service app-proxy provisioning. Nothing is refused and no binding is lost:
--   * app proxies already bound stay bound; they are ordinary participant bindings, as
--     operator provisioning (matrix_assign_app_proxy) creates;
--   * a reservation that never bound is forgotten, and its MAS account stays unused;
--   * per-owner counters in atum.rate_limits expire within a day on their own.

drop function atum.matrix_app_proxy_provision_finish(uuid, uuid, text, text, text);
drop function atum.matrix_app_proxy_provision_begin(uuid, uuid);
drop table atum_private.matrix_app_proxy_reservations;

-- 0146 verbatim.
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
  if found then v_action:=case when p_action='enroll' then 'create' else 'done' end; end if;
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

drop function atum_private.matrix_owner_bound(uuid, text);
