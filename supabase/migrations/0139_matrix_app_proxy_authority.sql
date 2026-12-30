-- App proxies extend the existing Matrix participant/executor/invocation
-- authority. No second identity service, queue, room store or provider transport.
begin;

alter table atum.matrix_executors drop constraint matrix_executors_owner_fkey;
alter table atum.matrix_agents drop constraint matrix_agents_pkey;
alter table atum.matrix_agents drop constraint matrix_agents_principal_key;
alter table atum.matrix_agents add primary key(principal);
alter table atum.matrix_agents
  add column app_id uuid references atum.apps(id),
  add column installation_id uuid unique,
  add constraint matrix_agents_app_binding check(num_nonnulls(app_id,installation_id) in (0,2)),
  add constraint matrix_agents_installation_fk foreign key(installation_id,app_id,owner)
    references atum.app_installations(id,app_id,principal),
  add constraint matrix_agents_principal_owner unique(principal,owner);
create unique index matrix_agents_local_owner on atum.matrix_agents(owner) where app_id is null;
create unique index matrix_agents_app_owner on atum.matrix_agents(owner,app_id) where app_id is not null;
alter table atum.matrix_executors
  add constraint matrix_executors_owner_fkey foreign key(owner) references atum.principals(id),
  add column agent uuid,
  add column app_version uuid references atum.app_versions(id),
  add column link_epoch integer,
  add constraint matrix_executors_participant_fk foreign key(agent,owner) references atum.matrix_agents(principal,owner),
  add constraint matrix_executors_app_binding check(
    (agent is null and app_version is null and link_epoch is null)
    or (agent is not null and ((app_version is not null and link_epoch is not null and link_epoch>0)
      or (app_version is null and link_epoch is null and state in ('revoked','revoking')))));
create index matrix_executors_agent_idx on atum.matrix_executors(agent) where agent is not null;
alter table atum.matrix_invocations
  add column app_version uuid references atum.app_versions(id),
  add column link_epoch integer,
  add constraint matrix_invocations_app_binding check(
    (app_version is null and link_epoch is null) or (app_version is not null and link_epoch is not null and link_epoch>0));

-- Reuse the canonical identity lock and connection readiness projection. A null
-- result denies new authority but lets a late MAS finish record its known session
-- for revocation. Shared readers coexist; identity mutations serialize here.
create function atum.matrix_app_proxy_context(p_owner uuid,p_app uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare c jsonb; v uuid;
begin
  if p_owner is null or p_app is null then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock_shared(atum_private.app_owner_lock_key('identity',p_app,null,p_owner));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then return null; end if;
  select app.active_version_id into v from atum.apps app
    join atum.app_versions version on version.id=app.active_version_id and version.app_id=app.id
    join atum.app_launch_eligible_apps eligibility on eligibility.app_id=app.id
    where app.id=p_app and app.status='active' and version.status='approved'
      and version.conformance_status='passed' and not eligibility.cohort_gated
    for share of app,version,eligibility;
  if not found then return null; end if;
  c:=atum.matrix_app_connection_state(p_owner,p_app);
  if c->>'state' is distinct from 'linked' or c->>'available' is distinct from 'true'
    or c->>'readiness' is distinct from 'ready' then return null; end if;
  return jsonb_build_object('appId',p_app,'appVersionId',v,
    'installationId',c->>'installation_id','linkEpoch',(c->>'link_epoch')::integer);
end $$;

create function atum.matrix_assign_participant(p_owner uuid,p_issuer text,p_mas_user text,p_matrix_user text,p_app uuid) returns uuid
language plpgsql security invoker set search_path='' as $$
declare v_id uuid; a atum.matrix_agents; c jsonb;
begin
  if p_mas_user is null or length(p_mas_user) not between 1 and 255 or p_matrix_user is null
    or p_matrix_user !~ '^@[^:]+:.+$' or length(p_matrix_user)>1024 then raise exception 'matrix_invalid'; end if;
  if p_app is not null then
    c:=atum.matrix_app_proxy_context(p_owner,p_app);
    if c is null then raise exception 'matrix_denied'; end if;
  end if;
  -- Pinned MAS sub is its user ID. Serialize with human resolution so an agent
  -- cannot acquire a second human principal, even if its MAS login is enabled.
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer,p_mas_user)::text,132));
  if exists(select 1 from atum.principal_identities where issuer=p_issuer and subject=p_mas_user)
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' and i.issuer=p_issuer for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner=p_owner and app_id is not distinct from p_app;
  if found then
    if a.issuer<>p_issuer or a.mas_user<>p_mas_user or a.matrix_user<>p_matrix_user then raise exception 'matrix_conflict'; end if;
    return a.principal;
  end if;
  insert into atum.principals(kind) values(case when p_app is null then 'agent' else 'app' end) returning id into v_id;
  insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,app_id,installation_id)
    values(p_owner,v_id,p_issuer,p_mas_user,p_matrix_user,p_app,(c->>'installationId')::uuid);
  return v_id;
end $$;

create function atum.matrix_participant_executor_begin(p_owner uuid,p_executor uuid,p_action text,p_app uuid,p_version uuid) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare a atum.matrix_agents; e atum.matrix_executors; v_action text; v_op uuid:=gen_random_uuid(); v_state text; c jsonb;
begin
  if p_executor is null or p_action not in ('enroll','revoke') or p_action is null then raise exception 'matrix_invalid'; end if;
  if p_app is not null and p_action='enroll' then
    c:=atum.matrix_app_proxy_context(p_owner,p_app);
    if p_action='enroll' and (c is null or p_version is null or c->>'appVersionId'<>p_version::text)
      then raise exception 'matrix_denied'; end if;
  end if;
  select state into v_state from atum.principals where id=p_owner and kind='human' for share;
  if not found or (p_action='enroll' and v_state<>'active') then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner=p_owner and app_id is not distinct from p_app for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_app is not null and p_action='enroll' and a.installation_id::text is distinct from c->>'installationId'
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and (state='active' or p_action='revoke') for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- A durable revoked tombstone prevents a late enrollment after cancellation.
  insert into atum.matrix_executors(id,owner,device,operation_id,state,agent,app_version,link_epoch)
    values(p_executor,p_owner,'ATUM_AGENT_'||gen_random_uuid(),v_op,
      case when p_action='enroll' then 'creating' else 'revoked' end,
      case when p_app is not null then a.principal end,
      case when p_action='enroll' then (c->>'appVersionId')::uuid end,
      case when p_action='enroll' then (c->>'linkEpoch')::integer end)
    on conflict(id) do nothing;
  if found then v_action:=case when p_action='enroll' then 'create' else 'done' end; end if;
  select * into e from atum.matrix_executors where id=p_executor for update;
  if e.owner<>p_owner or e.agent is distinct from (case when p_app is not null then a.principal end) then raise exception 'matrix_denied'; end if;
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

create or replace function atum.matrix_executor_finish(p_owner uuid,p_executor uuid,p_operation uuid,p_session text,p_expires timestamptz) returns boolean
language plpgsql security invoker set search_path='' as $$
declare e atum.matrix_executors; a atum.matrix_agents; v_active boolean; c jsonb;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9]+$' or length(p_session)>255 or p_expires is null
    or p_expires<=clock_timestamp() or p_expires>clock_timestamp()+interval '3605 seconds' then raise exception 'matrix_invalid'; end if;
  select binding.* into a from atum.matrix_executors x join atum.matrix_agents binding
    on binding.owner=x.owner and (binding.principal=x.agent or (x.agent is null and binding.app_id is null))
    where x.id=p_executor and x.owner=p_owner;
  if not found then raise exception 'matrix_denied'; end if;
  if a.app_id is not null then c:=atum.matrix_app_proxy_context(p_owner,a.app_id); end if;
  -- Same lock order as begin; never hold executor then wait on app authority.
  select state='active' into v_active from atum.principals where id=p_owner for share;
  perform 1 from atum.principals p where p.id=a.principal and p.state='active' for share;
  v_active:=coalesce(v_active,false) and found;
  select * into e from atum.matrix_executors where id=p_executor for update;
  if not found or e.owner<>p_owner or e.operation_id<>p_operation then raise exception 'matrix_denied'; end if;
  if a.app_id is not null then
    v_active:=v_active and c is not null and e.app_version::text=c->>'appVersionId'
      and e.link_epoch::text=c->>'linkEpoch' and a.installation_id::text=c->>'installationId';
  end if;
  if e.session_id is not null and e.session_id<>p_session then raise exception 'matrix_conflict'; end if;
  if e.state='active' and v_active and e.expires_at=p_expires then return true; end if;
  if e.state='revoked' then return false; end if;
  if e.state in ('creating','rotating') and v_active then
    update atum.matrix_executors set state='active',session_id=p_session,expires_at=p_expires,updated_at=clock_timestamp() where id=p_executor;
    return true;
  end if;
  -- Preserve the late session ID so cancellation can revoke it, never return it
  -- as an active enrollment. Unknown provider outcomes remain pending.
  update atum.matrix_executors set state='revoking',session_id=p_session,updated_at=clock_timestamp() where id=p_executor;
  return false;
end $$;

create function atum.matrix_participant_invocation(p_owner uuid,p_input jsonb,p_app uuid,p_version uuid) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare e atum.matrix_executors; a atum.matrix_agents; i atum.matrix_invocations;
  op text:=p_input->>'operation'; rid text:=p_input->>'roomId'; eid text:=p_input->>'eventId';
  h text:=p_input->>'requestHash'; sender text:=p_input->>'senderDevice'; ex uuid; c jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('claim','dispatch','complete','published')
    or rid is null or rid !~ '^!.+' or length(rid)>1024 or eid is null or eid !~ '^\$.+' or length(eid)>1024
    or h is null or h !~ '^[a-f0-9]{64}$' or sender is null or length(sender) not between 1 and 255
    or p_input->>'executorId' is null
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','roomId','eventId','requestHash','senderDevice','executorId','invocationId','publishedEvent'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  if p_app is not null then
    c:=atum.matrix_app_proxy_context(p_owner,p_app);
    if c is null or p_version is null or c->>'appVersionId'<>p_version::text then raise exception 'matrix_denied'; end if;
  end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner=p_owner and app_id is not distinct from p_app for share;
  if not found then raise exception 'matrix_denied'; end if;
  if p_app is not null and a.installation_id::text is distinct from c->>'installationId'
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind=case when p_app is null then 'agent' else 'app' end and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner for share;
  if not found or e.state<>'active' or e.expires_at<=clock_timestamp() or e.expires_at is null then raise exception 'matrix_denied'; end if;
  if e.agent is distinct from (case when p_app is not null then a.principal end)
    or (p_app is not null and (e.app_version::text is distinct from c->>'appVersionId'
      or e.link_epoch::text is distinct from c->>'linkEpoch')) then raise exception 'matrix_denied'; end if;
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,app_version,link_epoch)
    select rid,eid,a.principal,p_owner,ex,h,sender,e.device,gen_random_uuid(),'claimed',least(e.expires_at,clock_timestamp()+interval '120 seconds'),e.app_version,e.link_epoch
    where op='claim' on conflict do nothing;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal for update;
  if not found or i.owner<>p_owner or i.request_hash<>h
    or i.app_version is distinct from e.app_version or i.link_epoch is distinct from e.link_epoch then raise exception 'matrix_denied'; end if;
  if op='claim' and i.state='claimed' and i.expires_at<=clock_timestamp() then
    update atum.matrix_invocations set executor=ex,sender_device=sender,agent_device=e.device,
      fence=gen_random_uuid(),expires_at=least(e.expires_at,clock_timestamp()+interval '120 seconds')
      where room=rid and event=eid and agent=a.principal returning * into i;
  end if;
  if i.executor<>ex or i.sender_device<>sender or i.agent_device<>e.device or
    (op<>'claim' and (p_input->>'invocationId' is null or p_input->>'invocationId'<>i.fence::text)) then raise exception 'matrix_denied'; end if;
  if op='dispatch' then
    if i.state<>'claimed' or i.expires_at<=clock_timestamp() then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set state='dispatched' where room=rid and event=eid and agent=a.principal;
  elsif op='complete' then
    if i.state not in ('dispatched','completed') then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,gen_random_uuid())
      where room=rid and event=eid and agent=a.principal;
  elsif op='published' then
    if i.state<>'completed' or i.transaction_id is null or p_input->>'publishedEvent' is null
      or p_input->>'publishedEvent' !~ '^\$.+' or length(p_input->>'publishedEvent')>1024
      or (i.published_event is not null and i.published_event<>p_input->>'publishedEvent') then raise exception 'matrix_denied'; end if;
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent' where room=rid and event=eid and agent=a.principal;
  end if;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal;
  return jsonb_strip_nulls(jsonb_build_object('invocationId',i.fence,'state',i.state,'expiresAt',floor(extract(epoch from i.expires_at)*1000),
    'owner',p_owner,'payer',p_owner,'capability',case when p_app is null then 'local-hermes-turn' else 'app-turn' end,'executorId',ex,'agentPrincipal',a.principal,
    'agentDevice',e.device,'roomId',rid,'eventId',eid,'requestHash',h,'senderDevice',sender,
    'transactionId',i.transaction_id,'publishedEvent',i.published_event)) ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end;
end $$;

create function atum.matrix_participant_invocation_result(p_owner uuid, p_room text, p_event text, p_request_hash text,p_app uuid)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare result jsonb;
begin
  if p_room is null or p_room !~ '^!.+' or length(p_room)>1024
    or p_event is null or p_event !~ '^\$.+' or length(p_event)>1024
    or p_request_hash is null or p_request_hash !~ '^[a-f0-9]{64}$'
    then raise exception 'matrix_invalid'; end if;
  if not exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active')
    then raise exception 'matrix_denied'; end if;
  select jsonb_strip_nulls(jsonb_build_object(
    'state',i.state,'owner',i.owner,'roomId',i.room,'eventId',i.event,'requestHash',i.request_hash,
    'invocationId',i.fence,'senderDevice',i.sender_device,'agentUserId',a.matrix_user,
    'agentDevice',i.agent_device,'transactionId',i.transaction_id,'publishedEvent',i.published_event)) ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('capability','app-turn','appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end
    into result from atum.matrix_invocations i join atum.matrix_agents a on a.principal=i.agent
    where i.owner=p_owner and a.owner=p_owner and a.app_id is not distinct from p_app and i.room=p_room and i.event=p_event and i.request_hash=p_request_hash;
  return coalesce(result,'{"state":"unknown"}'::jsonb);
end $$;

-- Existing API signatures remain thin Hermes-scoped adapters.
create or replace function atum.matrix_assign_agent(p_owner uuid,p_issuer text,p_mas_user text,p_matrix_user text)
returns uuid language sql security invoker set search_path='' as $$
  select atum.matrix_assign_participant(p_owner,p_issuer,p_mas_user,p_matrix_user,null);
$$;
create function atum.matrix_assign_app_proxy(p_owner uuid,p_app uuid,p_issuer text,p_mas_user text,p_matrix_user text)
returns uuid language sql security invoker set search_path='' as $$
  select atum.matrix_assign_participant(p_owner,p_issuer,p_mas_user,p_matrix_user,p_app);
$$;
create or replace function atum.matrix_executor_begin(p_owner uuid,p_executor uuid,p_action text)
returns jsonb language sql security invoker set search_path='' as $$
  select atum.matrix_participant_executor_begin(p_owner,p_executor,p_action,null,null);
$$;
create function atum.matrix_app_executor_begin(p_owner uuid,p_app uuid,p_version uuid,p_executor uuid,p_action text)
returns jsonb language sql security invoker set search_path='' as $$
  select atum.matrix_participant_executor_begin(p_owner,p_executor,p_action,p_app,p_version);
$$;
create or replace function atum.matrix_invocation(p_owner uuid,p_input jsonb)
returns jsonb language sql security invoker set search_path='' as $$
  select atum.matrix_participant_invocation(p_owner,p_input,null,null);
$$;
create function atum.matrix_app_invocation(p_owner uuid,p_app uuid,p_input jsonb,p_version uuid)
returns jsonb language sql security invoker set search_path='' as $$
  select atum.matrix_participant_invocation(p_owner,p_input,p_app,p_version);
$$;
create or replace function atum.matrix_invocation_result(p_owner uuid,p_room text,p_event text,p_request_hash text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select atum.matrix_participant_invocation_result(p_owner,p_room,p_event,p_request_hash,null);
$$;
create function atum.matrix_app_invocation_result(p_owner uuid,p_app uuid,p_room text,p_event text,p_request_hash text)
returns jsonb language sql stable security invoker set search_path='' as $$
  select atum.matrix_participant_invocation_result(p_owner,p_room,p_event,p_request_hash,p_app);
$$;

-- Every canonical unlink/retirement/reconnect changes this same installation.
-- Fence in its transaction; never pretend a SQL flag revoked a MAS credential.
create function atum_private.fence_matrix_app_executors() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  update atum.matrix_executors e set state='revoking',expires_at=null,updated_at=clock_timestamp()
    from atum.matrix_agents a where a.installation_id=new.id and e.agent=a.principal
      and e.state not in ('revoking','revoked');
  return new;
end $$;
create trigger matrix_app_executors_withdrawn after update of link_epoch,status,principal on atum.app_installations
  for each row when(old.link_epoch is distinct from new.link_epoch or old.status is distinct from new.status
    or old.principal is distinct from new.principal)
  execute function atum_private.fence_matrix_app_executors();
revoke all on function atum_private.fence_matrix_app_executors() from public,anon,authenticated,service_role;

create function atum_private.fence_matrix_app_version() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  update atum.matrix_executors e set state='revoking',expires_at=null,updated_at=clock_timestamp()
    from atum.matrix_agents a where a.app_id=new.id and e.agent=a.principal
      and e.state not in ('revoking','revoked');
  return new;
end $$;
create trigger matrix_app_version_withdrawn after update of active_version_id,status on atum.apps
  for each row when(old.active_version_id is distinct from new.active_version_id
    or old.status is distinct from new.status)
  execute function atum_private.fence_matrix_app_version();
revoke all on function atum_private.fence_matrix_app_version() from public,anon,authenticated,service_role;

create function atum.matrix_app_proxy_revocations(p_owner uuid,p_app uuid) returns jsonb
language sql stable security invoker set search_path='' as $$
  with pending as (
    select e.id,e.session_id
    from atum.matrix_executors e join atum.matrix_agents a on a.principal=e.agent
    where a.owner=p_owner and a.app_id=p_app and e.state='revoking'
  ) select jsonb_build_object(
    'executors',coalesce((select jsonb_agg(id order by id) from
      (select id from pending where session_id is not null order by id limit 8) batch),'[]'::jsonb),
    'knownPending',count(*) filter(where session_id is not null),
    'unknownPending',count(*) filter(where session_id is null)) from pending;
$$;

revoke all on function atum.matrix_app_proxy_context(uuid,uuid),
  atum.matrix_assign_participant(uuid,text,text,text,uuid),
  atum.matrix_assign_app_proxy(uuid,uuid,text,text,text),
  atum.matrix_participant_executor_begin(uuid,uuid,text,uuid,uuid),
  atum.matrix_app_executor_begin(uuid,uuid,uuid,uuid,text),
  atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid),
  atum.matrix_app_invocation(uuid,uuid,jsonb,uuid),
  atum.matrix_participant_invocation_result(uuid,text,text,text,uuid),
  atum.matrix_app_invocation_result(uuid,uuid,text,text,text),
  atum.matrix_app_proxy_revocations(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_app_proxy_context(uuid,uuid),
  atum.matrix_assign_participant(uuid,text,text,text,uuid),
  atum.matrix_assign_app_proxy(uuid,uuid,text,text,text),
  atum.matrix_participant_executor_begin(uuid,uuid,text,uuid,uuid),
  atum.matrix_app_executor_begin(uuid,uuid,uuid,uuid,text),
  atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid),
  atum.matrix_app_invocation(uuid,uuid,jsonb,uuid),
  atum.matrix_participant_invocation_result(uuid,text,text,text,uuid),
  atum.matrix_app_invocation_result(uuid,uuid,text,text,text),
  atum.matrix_app_proxy_revocations(uuid,uuid) to service_role;
commit;
