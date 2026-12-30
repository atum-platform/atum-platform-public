-- Many Hermes agents per person (atum-app docs/plans/2026-09-26-semi-public-readiness.md, 4.1).
--
-- 0139 already keys atum.matrix_agents by agent principal. Two things still held a person
-- to one Hermes agent: the partial unique index matrix_agents_local_owner, and local
-- executors that named no agent. This migration:
--   * lifts that index. The canonical assistant row already marks one default agent per
--     person (assistants_principal_default_key) and carries its lifecycle (active, retired);
--   * ties every executor to its agent. Today's local executors all belong to their
--     owner's one local agent, so the backfill is exact;
--   * lets enrollment and result recovery name the agent, through new functions beside
--     the existing ones. The existing ones keep their signatures and mean the person's
--     default agent, so today's clients behave as before. Invocations and the lease take
--     the agent from the executor, so their inputs do not change;
--   * adds creation, with one reserved MAS account per request as first sign-in (0144)
--     reserves one per person, and retirement.
-- The rollback, which refuses once anyone has a second local agent, is
-- supabase/rollbacks/0146_matrix_many_local_agents.down.sql.
--
-- New functions name pg_temp last: an empty search_path still searches the caller's
-- temporary schema first for type names (0142 explains).

-- 0141's trigger gave every new binding a default assistant, app proxies included, so an
-- app proxy for someone with an assistant could not be created at all. None exists.
do $$ begin
  if exists (select 1 from atum.assistants s join atum.matrix_agents m on m.principal = s.principal
    where m.app_id is not null) then
    raise exception '0146: an app proxy has an assistant row; resolve it before upgrading';
  end if;
end $$;

-- ── Every executor names its agent ─────────────────────────────────────────────────────
alter table atum.matrix_executors drop constraint matrix_executors_app_binding;
update atum.matrix_executors e set agent = m.principal
  from atum.matrix_agents m
  where e.agent is null and m.owner = e.owner and m.app_id is null;
alter table atum.matrix_executors alter column agent set not null;
-- A local executor has no app version. App executors keep theirs: their enrollment,
-- invocation and fence paths compare it with the approved version. The check itself can
-- no longer tell an app executor from a local one (only the agent's binding can), so a
-- direct service-role write is trusted here, as for every other column.
alter table atum.matrix_executors add constraint matrix_executors_app_binding check (
  (app_version is null and link_epoch is null)
  or (app_version is not null and link_epoch is not null and link_epoch > 0));
drop index atum.matrix_executors_agent_idx;
create index matrix_executors_agent_idx on atum.matrix_executors (agent);

-- ── Many local agents per person ───────────────────────────────────────────────────────
drop index atum.matrix_agents_local_owner;

-- The person's default local agent when p_agent is null, otherwise that local agent. Only
-- an agent whose assistant is active is returned. Share-locks the binding, as its callers
-- did. Returns nulls when there is none.
create function atum_private.matrix_local_agent(p_owner uuid, p_agent uuid)
returns atum.matrix_agents language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare a atum.matrix_agents;
begin
  select m.* into a from atum.matrix_agents m
    join atum.assistants s on s.principal = m.principal and s.owner_principal = m.owner
    where m.owner = p_owner and m.app_id is null and s.status = 'active'
      and case when p_agent is null then s.is_default else m.principal = p_agent end
    for share of m;
  return a;
end $$;
revoke all on function atum_private.matrix_local_agent(uuid, uuid) from public, anon, authenticated;
grant execute on function atum_private.matrix_local_agent(uuid, uuid) to service_role;

-- The first local agent a person gets is their default assistant, "Trợ lý" (shown as
-- Atum). Later agents get their own named assistants at creation. App proxies are not
-- assistants.
create or replace function atum_private.matrix_default_assistant() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if new.app_id is null and not exists (
    select 1 from atum.assistants where owner_principal = new.owner and is_default) then
    insert into atum.assistants (owner_principal, principal, identity_id, display_name, is_default)
      values (new.owner, new.principal, gen_random_uuid(), 'Trợ lý', true);
  end if;
  return new;
end $$;

-- One roster entry: the assistant's owner projection, its principal and Matrix user.
create function atum_private.matrix_agent_entry(p_owner uuid, p_agent uuid)
returns jsonb language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select atum_private.assistant_owner_projection(s)
    || jsonb_build_object('principal', s.principal, 'matrixUser', m.matrix_user)
  from atum.assistants s
  join atum.matrix_agents m on m.principal = s.principal and m.owner = s.owner_principal
  where s.owner_principal = p_owner and s.principal = p_agent and m.app_id is null;
$$;
revoke all on function atum_private.matrix_agent_entry(uuid, uuid) from public, anon, authenticated, service_role;

-- ── Existing authority, now per agent ──────────────────────────────────────────────────
-- Assigning a person's agent (first sign-in and operator provisioning) binds their
-- default agent. Created agents have their own path below.
create or replace function atum.matrix_assign_participant(p_owner uuid,p_issuer text,p_mas_user text,p_matrix_user text,p_app uuid) returns uuid
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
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
  if p_app is null then
    select m.* into a from atum.matrix_agents m join atum.assistants s
      on s.principal=m.principal and s.owner_principal=m.owner
      where m.owner=p_owner and m.app_id is null and s.is_default;
  else
    select * into a from atum.matrix_agents where owner=p_owner and app_id=p_app;
  end if;
  if found then
    if a.issuer<>p_issuer or a.mas_user<>p_mas_user or a.matrix_user<>p_matrix_user then raise exception 'matrix_conflict'; end if;
    return a.principal;
  end if;
  insert into atum.principals(kind) values(case when p_app is null then 'agent' else 'app' end) returning id into v_id;
  insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,app_id,installation_id)
    values(p_owner,v_id,p_issuer,p_mas_user,p_matrix_user,p_app,(c->>'installationId')::uuid);
  return v_id;
end $$;

-- Enrollment. An existing executor keeps the agent it was created for; a new one serves
-- the named agent, or the person's default agent. A retired agent's executors can still be
-- revoked, never enrolled or rotated. matrix_executor_begin and the participant function
-- keep their signatures and mean the default agent; matrix_agent_executor_begin names one.
create function atum_private.matrix_executor_begin(p_owner uuid,p_executor uuid,p_action text,p_app uuid,p_version uuid,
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
create or replace function atum.matrix_participant_executor_begin(p_owner uuid,p_executor uuid,p_action text,p_app uuid,p_version uuid)
returns jsonb language sql security invoker set search_path = pg_catalog, pg_temp as $$
  select atum_private.matrix_executor_begin(p_owner,p_executor,p_action,p_app,p_version,null);
$$;
create function atum.matrix_agent_executor_begin(p_owner uuid,p_agent uuid,p_executor uuid,p_action text)
returns jsonb language sql security invoker set search_path = pg_catalog, pg_temp as $$
  select atum_private.matrix_executor_begin(p_owner,p_executor,p_action,null,null,p_agent);
$$;

-- The binding comes from the executor. A retired agent's pending enrollment is recorded
-- for revocation and never activated.
create or replace function atum.matrix_executor_finish(p_owner uuid,p_executor uuid,p_operation uuid,p_session text,p_expires timestamptz) returns boolean
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare e atum.matrix_executors; a atum.matrix_agents; v_active boolean; c jsonb;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9]+$' or length(p_session)>255 or p_expires is null
    or p_expires<=clock_timestamp() or p_expires>clock_timestamp()+interval '3605 seconds' then raise exception 'matrix_invalid'; end if;
  select binding.* into a from atum.matrix_executors x join atum.matrix_agents binding
    on binding.owner=x.owner and binding.principal=x.agent
    where x.id=p_executor and x.owner=p_owner;
  if not found then raise exception 'matrix_denied'; end if;
  if a.app_id is not null then c:=atum.matrix_app_proxy_context(p_owner,a.app_id); end if;
  -- Same lock order as begin; never hold executor then wait on app authority.
  select state='active' into v_active from atum.principals where id=p_owner for share;
  perform 1 from atum.principals p where p.id=a.principal and p.state='active' for share;
  v_active:=coalesce(v_active,false) and found;
  if a.app_id is null then
    v_active:=v_active and exists(select 1 from atum.assistants
      where principal=a.principal and owner_principal=p_owner and status='active');
  end if;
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

-- A local invocation belongs to the agent its executor serves, while that agent is active.
create or replace function atum.matrix_participant_invocation(p_owner uuid,p_input jsonb,p_app uuid,p_version uuid) returns jsonb
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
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
  if p_app is null then
    select m.* into a from atum.matrix_executors x join atum.matrix_agents m on m.principal=x.agent and m.owner=x.owner
      join atum.assistants s on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
      where x.id=ex and x.owner=p_owner and m.app_id is null for share of m;
  else
    select * into a from atum.matrix_agents where owner=p_owner and app_id=p_app for share;
  end if;
  if not found then raise exception 'matrix_denied'; end if;
  if p_app is not null and a.installation_id::text is distinct from c->>'installationId'
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind=case when p_app is null then 'agent' else 'app' end and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner for share;
  if not found or e.state<>'active' or e.expires_at<=clock_timestamp() or e.expires_at is null then raise exception 'matrix_denied'; end if;
  if e.agent<>a.principal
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

-- Recovery. matrix_invocation_result keeps meaning the default agent;
-- matrix_agent_invocation_result names the agent whose reply it recovers. It is a read of
-- the person's own history, so it still answers for a retired agent's past turns.
create function atum_private.matrix_invocation_result(p_owner uuid, p_room text, p_event text, p_request_hash text,p_app uuid,
  p_agent uuid)
returns jsonb language plpgsql stable security invoker set search_path = pg_catalog, pg_temp as $$
declare result jsonb; v_agent uuid;
begin
  if p_room is null or p_room !~ '^!.+' or length(p_room)>1024
    or p_event is null or p_event !~ '^\$.+' or length(p_event)>1024
    or p_request_hash is null or p_request_hash !~ '^[a-f0-9]{64}$'
    or (p_app is not null and p_agent is not null)
    then raise exception 'matrix_invalid'; end if;
  if not exists(select 1 from atum.principals where id=p_owner and kind='human' and state='active')
    then raise exception 'matrix_denied'; end if;
  if p_app is null then
    v_agent:=coalesce(p_agent,(select m.principal from atum.matrix_agents m join atum.assistants s
      on s.principal=m.principal and s.owner_principal=m.owner
      where m.owner=p_owner and m.app_id is null and s.is_default));
  end if;
  select jsonb_strip_nulls(jsonb_build_object(
    'state',i.state,'owner',i.owner,'roomId',i.room,'eventId',i.event,'requestHash',i.request_hash,
    'invocationId',i.fence,'senderDevice',i.sender_device,'agentUserId',a.matrix_user,
    'agentDevice',i.agent_device,'transactionId',i.transaction_id,'publishedEvent',i.published_event)) ||
    case when p_app is null then '{}'::jsonb else jsonb_build_object('capability','app-turn','appId',p_app,
      'installationId',a.installation_id,'appVersionId',i.app_version,'linkEpoch',i.link_epoch) end
    into result from atum.matrix_invocations i join atum.matrix_agents a on a.principal=i.agent
    where i.owner=p_owner and a.owner=p_owner and i.room=p_room and i.event=p_event and i.request_hash=p_request_hash
      and case when p_app is null then a.app_id is null and a.principal=v_agent else a.app_id=p_app end;
  return coalesce(result,'{"state":"unknown"}'::jsonb);
end $$;
revoke all on function atum_private.matrix_invocation_result(uuid,text,text,text,uuid,uuid) from public, anon, authenticated;
grant execute on function atum_private.matrix_invocation_result(uuid,text,text,text,uuid,uuid) to service_role;
create or replace function atum.matrix_participant_invocation_result(p_owner uuid,p_room text,p_event text,p_request_hash text,p_app uuid)
returns jsonb language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select atum_private.matrix_invocation_result(p_owner,p_room,p_event,p_request_hash,p_app,null);
$$;
create function atum.matrix_agent_invocation_result(p_owner uuid,p_agent uuid,p_room text,p_event text,p_request_hash text)
returns jsonb language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select atum_private.matrix_invocation_result(p_owner,p_room,p_event,p_request_hash,null,p_agent);
$$;

-- The lease is per agent: the agent is the one the executor serves, while it is active.
create or replace function atum.matrix_executor_lease(p_owner uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  e atum.matrix_executors;
  a atum.matrix_agents;
  l atum_private.matrix_executor_leases;
  op text := p_input->>'operation';
  ex uuid;
  v_now timestamptz := clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' or op is null or op not in ('acquire', 'release')
    or coalesce(p_input->>'executorId', '') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or exists (select 1 from jsonb_object_keys(p_input) k where k not in ('operation', 'executorId'))
  then
    raise exception 'matrix_invalid';
  end if;
  ex := (p_input->>'executorId')::uuid;

  -- The same checks as matrix_participant_invocation for a local assistant.
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select m.* into a from atum.matrix_executors x
    join atum.matrix_agents m on m.principal = x.agent and m.owner = x.owner
    join atum.assistants s on s.principal = m.principal and s.owner_principal = m.owner and s.status = 'active'
    where x.id = ex and x.owner = p_owner and m.app_id is null
    for share of m;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id = a.principal and kind = 'agent' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id = ex and owner = p_owner for share;
  if not found or e.state <> 'active' or e.expires_at is null or e.expires_at <= v_now or e.agent <> a.principal then
    raise exception 'matrix_denied';
  end if;

  if op = 'release' then
    delete from atum_private.matrix_executor_leases where agent = a.principal and executor = ex;
    return jsonb_build_object('held', false);
  end if;

  -- One statement decides: two executors acquiring at once cannot both hold the lease.
  insert into atum_private.matrix_executor_leases as held_lease (agent, owner, executor, device, acquired_at, expires_at)
    values (a.principal, p_owner, ex, e.device, v_now, least(e.expires_at, v_now + interval '90 seconds'))
    on conflict (agent) do update set
      owner = excluded.owner, executor = excluded.executor, device = excluded.device,
      acquired_at = case when held_lease.executor = excluded.executor then held_lease.acquired_at else excluded.acquired_at end,
      expires_at = excluded.expires_at
    where held_lease.executor = excluded.executor or held_lease.expires_at <= v_now
    returning * into l;

  if not found then
    select * into l from atum_private.matrix_executor_leases where agent = a.principal;
    return jsonb_build_object('held', false, 'until', floor(extract(epoch from l.expires_at) * 1000));
  end if;

  return jsonb_build_object('held', true, 'executorId', ex,
    'acquiredAt', floor(extract(epoch from l.acquired_at) * 1000),
    'expiresAt', floor(extract(epoch from l.expires_at) * 1000));
end $$;

-- First sign-in reports the person's default agent.
create or replace function atum.matrix_agent_provision_begin(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  a atum.matrix_agents;
  v_username text;
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select m.* into a from atum.matrix_agents m join atum.assistants s
    on s.principal = m.principal and s.owner_principal = m.owner
    where m.owner = p_owner and m.app_id is null and s.is_default;
  if found then
    return jsonb_build_object('state', 'bound', 'agentPrincipal', a.principal, 'matrixUser', a.matrix_user);
  end if;
  insert into atum_private.matrix_agent_reservations (owner, username)
    values (p_owner, 'agent-' || encode(extensions.gen_random_bytes(10), 'hex'))
    on conflict (owner) do nothing;
  select username into v_username from atum_private.matrix_agent_reservations where owner = p_owner;
  return jsonb_build_object('state', 'create', 'username', v_username);
end $$;

-- The roster: active agents, default first, then in order of creation, with the Matrix
-- user each one answers as.
create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.assistants; result jsonb := '[]';
begin
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  for a in select s.* from atum.assistants s join atum.principals p on p.id=s.principal and p.state='active'
    where s.owner_principal=p_owner and s.status='active' order by s.is_default desc,s.created_at,s.id loop
    a := atum_private.matrix_owned_assistant(p_owner,a.id);
    result := result || jsonb_build_array(atum_private.assistant_owner_projection(a)
      || jsonb_build_object('principal',a.principal,'matrixUser',
        (select matrix_user from atum.matrix_agents where principal=a.principal and owner=p_owner)));
  end loop;
  return result;
end $$;

-- ── Creating an agent ──────────────────────────────────────────────────────────────────
-- As first sign-in (0144), but once per request instead of once per person:
--   1. matrix_agent_create_begin reserves a random, unguessable MAS username for the
--      request and records its name. A retry of the request reuses both.
--   2. The platform creates that MAS user through its operator client.
--   3. matrix_agent_create_finish binds only the reserved account, as a non-default local
--      agent with its own named assistant.
-- Creating needs the person's default agent first, so the first local agent is always
-- the default. At most 50 requests per person bound the MAS accounts anyone can create.
create table atum_private.matrix_agent_create_requests (
  owner uuid not null references atum.principals (id) on delete restrict,
  request uuid not null,
  username text not null unique check (username ~ '^agent-[0-9a-f]{20}$'),
  display_name text not null,
  agent uuid unique references atum.principals (id) on delete restrict,
  created_at timestamptz not null default now(),
  primary key (owner, request)
);
alter table atum_private.matrix_agent_create_requests enable row level security;
revoke all on atum_private.matrix_agent_create_requests from public, anon, authenticated, service_role;

create function atum.matrix_agent_create_begin(p_owner uuid, p_request uuid, p_name text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.matrix_agent_create_requests;
  v_name text := btrim(p_name);
begin
  -- The assistant name rule (0100) for a non-default assistant, checked before any MAS
  -- account exists for it.
  if p_request is null or v_name is null or char_length(v_name) not between 1 and 40
    or v_name ~ '[\x00-\x1F\x7F]' or lower(v_name) in ('moon', 'ben', 'andy', 'taylor', 'admin', 'atum')
  then
    raise exception 'matrix_invalid';
  end if;
  -- The advisory lock first, as in finish (and 0132, 0139), then row share locks.
  perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:' || p_owner::text, 146));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if (atum_private.matrix_local_agent(p_owner, null)).principal is null then raise exception 'matrix_denied'; end if;
  select * into r from atum_private.matrix_agent_create_requests where owner = p_owner and request = p_request;
  if found then
    if r.display_name <> v_name then raise exception 'matrix_conflict'; end if;
    if r.agent is not null then
      return jsonb_build_object('state', 'bound', 'agent', atum_private.matrix_agent_entry(p_owner, r.agent));
    end if;
    return jsonb_build_object('state', 'create', 'username', r.username, 'displayName', r.display_name);
  end if;
  if (select count(*) from atum_private.matrix_agent_create_requests where owner = p_owner) >= 50 then
    raise exception 'matrix_quota' using errcode = 'PT409';
  end if;
  insert into atum_private.matrix_agent_create_requests (owner, request, username, display_name)
    values (p_owner, p_request, 'agent-' || encode(extensions.gen_random_bytes(10), 'hex'), v_name)
    returning * into r;
  return jsonb_build_object('state', 'create', 'username', r.username, 'displayName', r.display_name);
end $$;

create function atum.matrix_agent_create_finish(p_owner uuid, p_request uuid, p_issuer text, p_mas_user text, p_matrix_user text)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.matrix_agent_create_requests;
  v_agent uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended('matrix-agent-create:' || p_owner::text, 146));
  select * into r from atum_private.matrix_agent_create_requests where owner = p_owner and request = p_request for update;
  -- Only the account reserved for this request can be bound, whatever the caller passes.
  if not found or p_matrix_user is null or p_matrix_user not like '@' || r.username || ':%'
    or length(p_matrix_user) > 1024 or p_mas_user is null or length(p_mas_user) not between 1 and 255
  then
    raise exception 'matrix_invalid';
  end if;
  if r.agent is not null then
    if not exists (select 1 from atum.matrix_agents where principal = r.agent and issuer = p_issuer
      and mas_user = p_mas_user and matrix_user = p_matrix_user) then raise exception 'matrix_conflict'; end if;
    return jsonb_build_object('state', 'bound', 'agent', atum_private.matrix_agent_entry(p_owner, r.agent));
  end if;
  -- As every Matrix participant (0132, 0139): serialize with human resolution so the
  -- agent's MAS account cannot also become a human principal.
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer, p_mas_user)::text, 132));
  if exists (select 1 from atum.principal_identities where issuer = p_issuer and subject = p_mas_user) then
    raise exception 'matrix_denied';
  end if;
  perform 1 from atum.principals p join atum.principal_identities i on i.principal = p.id
    where p.id = p_owner and p.kind = 'human' and p.state = 'active' and i.issuer = p_issuer for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  if (atum_private.matrix_local_agent(p_owner, null)).principal is null then raise exception 'matrix_denied'; end if;
  insert into atum.principals (kind) values ('agent') returning id into v_agent;
  -- The person already has a default assistant, so the trigger adds none for this agent.
  insert into atum.matrix_agents (owner, principal, issuer, mas_user, matrix_user)
    values (p_owner, v_agent, p_issuer, p_mas_user, p_matrix_user);
  -- clock_timestamp: the roster lists agents in the order they were created.
  insert into atum.assistants (owner_principal, principal, identity_id, display_name, is_default, created_at)
    values (p_owner, v_agent, gen_random_uuid(), r.display_name, false, clock_timestamp());
  update atum_private.matrix_agent_create_requests set agent = v_agent where owner = p_owner and request = p_request;
  return jsonb_build_object('state', 'bound', 'agent', atum_private.matrix_agent_entry(p_owner, v_agent));
end $$;

-- ── Retiring an agent ──────────────────────────────────────────────────────────────────
-- Final, as for every assistant (0085, 0105). The agent leaves the roster, its executors
-- stop at once and its lease is released. The result lists up to 8 executors with a MAS
-- session to revoke, which the platform does through the executor route, and how many
-- are known in all; repeating the call continues (as matrix_app_proxy_revocations does).
-- Its Matrix account, rooms and keys remain. The default agent is never retired.
create function atum.matrix_agent_retire(p_owner uuid, p_assistant uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare s atum.assistants;
begin
  perform 1 from atum.principals p join atum.principal_identities i on i.principal = p.id
    where p.id = p_owner and p.kind = 'human' and p.state = 'active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  select * into s from atum.assistants where id = p_assistant and owner_principal = p_owner for update;
  if not found or not exists (select 1 from atum.matrix_agents where principal = s.principal
    and owner = p_owner and app_id is null) then
    raise exception 'matrix_not_found';
  end if;
  if s.is_default then raise exception 'matrix_invalid'; end if;
  if s.status = 'active' then
    update atum.assistants set status = 'retired', lifecycle_revision = lifecycle_revision + 1, updated_at = now()
      where id = s.id;
    update atum.matrix_executors set state = 'revoking', expires_at = null, updated_at = clock_timestamp()
      where agent = s.principal and state not in ('revoking', 'revoked');
    delete from atum_private.matrix_executor_leases where agent = s.principal;
  end if;
  return jsonb_build_object('id', s.id, 'status', 'retired',
    'executors', coalesce((select jsonb_agg(id order by id) from (select id from atum.matrix_executors
      where agent = s.principal and state = 'revoking' and session_id is not null order by id limit 8) batch), '[]'::jsonb),
    'knownPending', (select count(*) from atum.matrix_executors
      where agent = s.principal and state = 'revoking' and session_id is not null));
end $$;

revoke all on function atum.matrix_agent_executor_begin(uuid,uuid,uuid,text),
  atum.matrix_agent_invocation_result(uuid,uuid,text,text,text),
  atum.matrix_agent_create_begin(uuid,uuid,text),
  atum.matrix_agent_create_finish(uuid,uuid,text,text,text),
  atum.matrix_agent_retire(uuid,uuid) from public, anon, authenticated;
grant execute on function atum.matrix_agent_executor_begin(uuid,uuid,uuid,text),
  atum.matrix_agent_invocation_result(uuid,uuid,text,text,text),
  atum.matrix_agent_create_begin(uuid,uuid,text),
  atum.matrix_agent_create_finish(uuid,uuid,text,text,text),
  atum.matrix_agent_retire(uuid,uuid) to service_role;
