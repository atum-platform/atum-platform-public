-- Independent Matrix-domain authority. No auth.users FK, passwords, tokens,
-- messages, money movement or existing-account migration. Service-only APIs.
begin;

create table atum.principals (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('human','agent','app','organization')),
  state text not null default 'active' check (state in ('active','suspended')),
  created_at timestamptz not null default now()
);
create table atum.principal_identities (
  issuer text not null check (length(issuer) between 1 and 2048),
  subject text not null check (length(subject) between 1 and 1024),
  principal uuid not null references atum.principals(id),
  primary key (issuer,subject), unique(principal)
);
-- MAS participant binding, not a second assistant definition/room registry.
create table atum.matrix_agents (
  owner uuid primary key references atum.principals(id),
  principal uuid not null unique references atum.principals(id),
  issuer text not null,
  mas_user text not null check (length(mas_user) between 1 and 255),
  matrix_user text not null check (matrix_user ~ '^@[^:]+:.+$' and length(matrix_user)<=1024),
  unique(issuer,mas_user), unique(issuer,matrix_user), check(owner<>principal)
);
create table atum.matrix_executors (
  id uuid primary key,
  owner uuid not null references atum.matrix_agents(owner),
  device text not null unique,
  session_id text,
  operation_id uuid not null,
  state text not null check(state in ('creating','rotating','active','revoking','revoked')),
  expires_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index matrix_executors_owner_idx on atum.matrix_executors(owner);
create table atum.matrix_invocations (
  room text not null, event text not null,
  agent uuid not null references atum.principals(id),
  owner uuid not null references atum.principals(id),
  executor uuid not null references atum.matrix_executors(id),
  request_hash text not null check(request_hash ~ '^[a-f0-9]{64}$'),
  sender_device text not null, agent_device text not null,
  fence uuid not null, state text not null check(state in ('claimed','dispatched','completed')),
  expires_at timestamptz not null,
  transaction_id uuid, published_event text,
  created_at timestamptz not null default now(),
  primary key(room,event,agent)
);
create index matrix_invocations_owner_idx on atum.matrix_invocations(owner);
create index matrix_invocations_executor_idx on atum.matrix_invocations(executor);
create index matrix_invocations_agent_idx on atum.matrix_invocations(agent);

alter table atum.principals enable row level security;
alter table atum.principal_identities enable row level security;
alter table atum.matrix_agents enable row level security;
alter table atum.matrix_executors enable row level security;
alter table atum.matrix_invocations enable row level security;
revoke all on atum.principals,atum.principal_identities,atum.matrix_agents,
  atum.matrix_executors,atum.matrix_invocations from public,anon,authenticated;
grant select,insert,update on atum.principals,atum.principal_identities,atum.matrix_agents,
  atum.matrix_executors,atum.matrix_invocations to service_role;

create function atum.matrix_resolve_principal(p_issuer text,p_subject text) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare v_id uuid; v_state text; v_kind text;
begin
  if p_issuer is null or length(p_issuer) not between 1 and 2048 or p_subject is null
    or length(p_subject) not between 1 and 1024 then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer,p_subject)::text,132));
  if exists(select 1 from atum.matrix_agents where issuer=p_issuer and mas_user=p_subject)
    then raise exception 'matrix_denied'; end if;
  select principal into v_id from atum.principal_identities where issuer=p_issuer and subject=p_subject;
  if v_id is null then
    insert into atum.principals(kind) values('human') returning id into v_id;
    insert into atum.principal_identities values(p_issuer,p_subject,v_id);
  end if;
  select state,kind into v_state,v_kind from atum.principals where id=v_id for share;
  if v_state<>'active' or v_kind<>'human' then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('issuer',p_issuer,'subject',p_subject,'principal',v_id);
end $$;

-- Operator-only provisioning: exact MAS account verified externally, no automatic
-- email linking or anonymous self-service. Exact replay is harmless.
create function atum.matrix_assign_agent(p_owner uuid,p_issuer text,p_mas_user text,p_matrix_user text) returns uuid
language plpgsql security invoker set search_path='' as $$
declare v_id uuid; a atum.matrix_agents;
begin
  if p_mas_user is null or length(p_mas_user) not between 1 and 255 or p_matrix_user is null
    or p_matrix_user !~ '^@[^:]+:.+$' or length(p_matrix_user)>1024 then raise exception 'matrix_invalid'; end if;
  -- Pinned MAS sub is its user ID. Serialize with human resolution so an agent
  -- cannot acquire a second human principal, even if its MAS login is enabled.
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(p_issuer,p_mas_user)::text,132));
  if exists(select 1 from atum.principal_identities where issuer=p_issuer and subject=p_mas_user)
    then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' and i.issuer=p_issuer for update of p;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner=p_owner;
  if found then
    if a.issuer<>p_issuer or a.mas_user<>p_mas_user or a.matrix_user<>p_matrix_user then raise exception 'matrix_conflict'; end if;
    return a.principal;
  end if;
  insert into atum.principals(kind) values('agent') returning id into v_id;
  insert into atum.matrix_agents values(p_owner,v_id,p_issuer,p_mas_user,p_matrix_user);
  return v_id;
end $$;

create function atum.matrix_executor_begin(p_owner uuid,p_executor uuid,p_action text) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare a atum.matrix_agents; e atum.matrix_executors; v_action text; v_op uuid:=gen_random_uuid(); v_state text;
begin
  if p_executor is null or p_action not in ('enroll','revoke') or p_action is null then raise exception 'matrix_invalid'; end if;
  select state into v_state from atum.principals where id=p_owner and kind='human' for share;
  if not found or (p_action='enroll' and v_state<>'active') then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner=p_owner for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and (state='active' or p_action='revoke') for share;
  if not found then raise exception 'matrix_denied'; end if;
  -- A durable revoked tombstone prevents a late enrollment after cancellation.
  insert into atum.matrix_executors(id,owner,device,operation_id,state)
    values(p_executor,p_owner,'ATUM_AGENT_'||gen_random_uuid(),v_op,
      case when p_action='enroll' then 'creating' else 'revoked' end)
    on conflict(id) do nothing;
  if found then v_action:=case when p_action='enroll' then 'create' else 'done' end; end if;
  select * into e from atum.matrix_executors where id=p_executor for update;
  if e.owner<>p_owner then raise exception 'matrix_denied'; end if;
  if v_action is null then
    if p_action='revoke' then
      v_action:=case when e.state='revoked' then 'done' when e.session_id is null then 'pending' else 'revoke' end;
      if e.state<>'revoked' then
        update atum.matrix_executors set state='revoking',updated_at=clock_timestamp() where id=p_executor;
      end if;
    elsif e.state='active' then
      v_action:='rotate';
      update atum.matrix_executors set state='rotating',operation_id=v_op,updated_at=clock_timestamp() where id=p_executor;
    elsif e.state in ('revoked','revoking') then raise exception 'matrix_denied';
    else raise exception 'matrix_pending'; end if;
  end if;
  select * into e from atum.matrix_executors where id=p_executor;
  return jsonb_build_object('action',v_action,'operationId',e.operation_id,'sessionId',e.session_id,
    'deviceId',e.device,'agentPrincipal',a.principal,'masUser',a.mas_user,'userId',a.matrix_user,'issuer',a.issuer);
end $$;

create function atum.matrix_executor_finish(p_owner uuid,p_executor uuid,p_operation uuid,p_session text,p_expires timestamptz) returns boolean
language plpgsql security invoker set search_path='' as $$
declare e atum.matrix_executors; v_active boolean;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9]+$' or length(p_session)>255 or p_expires is null
    or p_expires<=clock_timestamp() or p_expires>clock_timestamp()+interval '3605 seconds' then raise exception 'matrix_invalid'; end if;
  -- Same lock order as begin: principal, agent principal, executor.
  select state='active' into v_active from atum.principals where id=p_owner for share;
  perform 1 from atum.principals p join atum.matrix_agents a on a.principal=p.id
    where a.owner=p_owner and p.state='active' for share of p;
  v_active:=coalesce(v_active,false) and found;
  select * into e from atum.matrix_executors where id=p_executor for update;
  if not found or e.owner<>p_owner or e.operation_id<>p_operation then raise exception 'matrix_denied'; end if;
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

create function atum.matrix_executor_revoked(p_owner uuid,p_executor uuid,p_session text) returns void
language plpgsql security invoker set search_path='' as $$
begin
  update atum.matrix_executors set state='revoked',expires_at=null,updated_at=clock_timestamp()
    where id=p_executor and owner=p_owner and state in ('revoking','revoked') and session_id=p_session;
  if not found then raise exception 'matrix_denied'; end if;
end $$;

create function atum.matrix_invocation(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security invoker set search_path='' as $$
declare e atum.matrix_executors; a atum.matrix_agents; i atum.matrix_invocations;
  op text:=p_input->>'operation'; rid text:=p_input->>'roomId'; eid text:=p_input->>'eventId';
  h text:=p_input->>'requestHash'; sender text:=p_input->>'senderDevice'; ex uuid;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or op is null or op not in ('claim','dispatch','complete','published')
    or rid is null or rid !~ '^!.+' or length(rid)>1024 or eid is null or eid !~ '^\$.+' or length(eid)>1024
    or h is null or h !~ '^[a-f0-9]{64}$' or sender is null or length(sender) not between 1 and 255
    or p_input->>'executorId' is null
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in
      ('operation','roomId','eventId','requestHash','senderDevice','executorId','invocationId','publishedEvent'))
    then raise exception 'matrix_invalid'; end if;
  ex:=(p_input->>'executorId')::uuid;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.matrix_agents where owner=p_owner for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals where id=a.principal and kind='agent' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into e from atum.matrix_executors where id=ex and owner=p_owner for share;
  if not found or e.state<>'active' or e.expires_at<=clock_timestamp() or e.expires_at is null then raise exception 'matrix_denied'; end if;
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at)
    select rid,eid,a.principal,p_owner,ex,h,sender,e.device,gen_random_uuid(),'claimed',least(e.expires_at,clock_timestamp()+interval '120 seconds')
    where op='claim' on conflict do nothing;
  select * into i from atum.matrix_invocations where room=rid and event=eid and agent=a.principal for update;
  if not found or i.owner<>p_owner or i.request_hash<>h then raise exception 'matrix_denied'; end if;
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
    'owner',p_owner,'payer',p_owner,'capability','local-hermes-turn','executorId',ex,'agentPrincipal',a.principal,
    'agentDevice',e.device,'roomId',rid,'eventId',eid,'requestHash',h,'senderDevice',sender,
    'transactionId',i.transaction_id,'publishedEvent',i.published_event));
end $$;

revoke all on function atum.matrix_resolve_principal(text,text),atum.matrix_assign_agent(uuid,text,text,text),
  atum.matrix_executor_begin(uuid,uuid,text),atum.matrix_executor_finish(uuid,uuid,uuid,text,timestamptz),
  atum.matrix_executor_revoked(uuid,uuid,text),atum.matrix_invocation(uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.matrix_resolve_principal(text,text),atum.matrix_assign_agent(uuid,text,text,text),
  atum.matrix_executor_begin(uuid,uuid,text),atum.matrix_executor_finish(uuid,uuid,uuid,text,timestamptz),
  atum.matrix_executor_revoked(uuid,uuid,text),atum.matrix_invocation(uuid,jsonb) to service_role;

commit;
