-- One external send per existing Matrix invocation; no second job or chat store.
begin;
alter table atum.matrix_invocations add column provider_dispatched_at timestamptz,
  add constraint matrix_provider_dispatch_binding check(provider_dispatched_at is null
    or (app_version is not null and state in ('dispatched','completed')));
create unique index matrix_invocations_fence_key on atum.matrix_invocations(fence);

create function atum.matrix_app_provider_begin(p_owner uuid,p_app uuid,p_version uuid,p_invocation uuid,p_request_hash text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare c jsonb; a atum.matrix_agents; e atum.matrix_executors; i atum.matrix_invocations; subject text;
begin
  if p_owner is null or p_app is null or p_version is null or p_invocation is null
    or p_request_hash is null or p_request_hash !~ '^[a-f0-9]{64}$' then raise exception 'matrix_invalid'; end if;
  c:=atum.matrix_app_proxy_context(p_owner,p_app);
  if c is null or c->>'appVersionId'<>p_version::text then raise exception 'matrix_denied'; end if;
  -- A v2 shared-history declaration is not permission to send a v1 request.
  perform 1 from atum.apps where id=p_app and room_context_profile='atum.turn-room/1';
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner=p_owner and app_id=p_app for share;
  if not found or a.installation_id::text is distinct from c->>'installationId' then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind='app' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into i from atum.matrix_invocations where fence=p_invocation and owner=p_owner and agent=a.principal;
  if not found then raise exception 'matrix_denied'; end if;
  -- Match enrollment/invocation lock order: current app/owner, executor, invocation.
  select * into e from atum.matrix_executors where id=i.executor and owner=p_owner for share;
  if not found or e.state<>'active' or e.expires_at is null or e.expires_at<=clock_timestamp()
    or e.agent is distinct from a.principal or e.app_version is distinct from p_version
    or e.link_epoch::text is distinct from c->>'linkEpoch' then raise exception 'matrix_denied'; end if;
  select * into i from atum.matrix_invocations where fence=p_invocation and owner=p_owner and agent=a.principal for update;
  if not found or i.state<>'dispatched' or i.provider_dispatched_at is not null or i.expires_at<=clock_timestamp()
    or i.executor<>e.id or i.agent_device<>e.device or i.request_hash<>p_request_hash
    or i.app_version is distinct from e.app_version or i.link_epoch is distinct from e.link_epoch
    then raise exception 'matrix_denied'; end if;
  -- Identity tables deliberately deny direct service-role reads. Reuse their
  -- existing scoped read boundary under the identity lock already held above.
  c:=atum.matrix_app_connection_state(p_owner,p_app);
  subject:=c->>'pairwise_subject';
  if c->>'state' is distinct from 'linked' or subject is null
    or c->>'installation_id' is distinct from a.installation_id::text
    or c->>'link_epoch' is distinct from e.link_epoch::text then raise exception 'matrix_denied'; end if;
  update atum.matrix_invocations set provider_dispatched_at=clock_timestamp() where fence=p_invocation;
  -- No Matrix identifiers or account/profile/history data are projected.
  return jsonb_build_object('subjectId',subject,'installationId',a.installation_id,'linkEpoch',e.link_epoch,
    'validForMs',floor(extract(epoch from (least(i.expires_at,e.expires_at)-clock_timestamp()))*1000));
end $$;
revoke all on function atum.matrix_app_provider_begin(uuid,uuid,uuid,uuid,text) from public,anon,authenticated;
grant execute on function atum.matrix_app_provider_begin(uuid,uuid,uuid,uuid,text) to service_role;
commit;
