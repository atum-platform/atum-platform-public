begin;

-- atum.cloud-group/1 platform authority. The controller supplies only the frozen
-- request body. Shell reads Synapse and passes verified facts to these
-- service-role-only RPCs. Decision rows are the contract's idempotency store,
-- not a second general-purpose invocation ledger.

create table atum_private.cloud_group_rooms (
  room text primary key check (room ~ '^!.+' and length(room) <= 1024),
  audience_epoch bigint not null default 0 check (audience_epoch >= 0),
  observed_stream_position bigint check (observed_stream_position >= 0),
  facts_stream_position bigint check (facts_stream_position >= 0),
  observed_stream_token text check (observed_stream_token is null or length(observed_stream_token) between 1 and 4096),
  facts_stream_token text check (facts_stream_token is null or length(facts_stream_token) between 1 and 4096),
  updated_at timestamptz not null default clock_timestamp()
);

create table atum_private.cloud_group_membership_events (
  room text not null references atum_private.cloud_group_rooms(room) on delete restrict,
  event text not null check (event ~ '^\$.+' and length(event) <= 1024),
  matrix_user text not null check (matrix_user ~ '^@[^:[:space:]]+:[^[:space:]]+$' and length(matrix_user) <= 1024),
  membership text not null check (membership in ('join','invite','leave','ban','knock')),
  stream_position bigint check (stream_position >= 0),
  advances_epoch boolean not null,
  observed_at timestamptz not null default clock_timestamp(),
  primary key (room,event)
);

create table atum_private.cloud_group_event_invocations (
  room text not null check (room ~ '^!.+' and length(room) <= 1024),
  event text not null check (event ~ '^\$.+' and length(event) <= 1024),
  agent uuid not null references atum.principals(id) on delete restrict,
  invocation uuid not null unique,
  created_at timestamptz not null default clock_timestamp(),
  primary key (room,event,agent)
);

create table atum_private.cloud_group_runs (
  invocation uuid primary key,
  room text not null,
  event text not null,
  owner uuid not null references atum.principals(id) on delete restrict,
  agent uuid not null references atum.principals(id) on delete restrict,
  profile_claimed text not null check (profile_claimed in ('full','reply_only')),
  invocation_profile text not null check (invocation_profile in ('full','reply_only')),
  claim_epoch bigint not null check (claim_epoch >= 0),
  tainted boolean not null default false,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  foreign key (invocation)
    references atum_private.cloud_group_event_invocations(invocation) on delete restrict
);

create table atum_private.cloud_group_decisions (
  request_key text primary key check (length(request_key) between 1 and 4096),
  kind text not null check (kind in ('claim','fence','publish')),
  invocation uuid not null,
  decision jsonb not null check (jsonb_typeof(decision) = 'object'),
  created_at timestamptz not null default clock_timestamp()
);
create index cloud_group_decisions_invocation on atum_private.cloud_group_decisions(invocation,kind);

-- The group invocation is contract identity, while `fence` is the canonical
-- execution token and must remain free to rotate on expiry/requeue. Link the
-- two in a separate column only when the canonical row is first inserted.
alter table atum.matrix_invocations add column cloud_group_invocation uuid
  references atum_private.cloud_group_runs(invocation) on delete restrict;
create unique index matrix_invocations_cloud_group_invocation_key
  on atum.matrix_invocations(cloud_group_invocation) where cloud_group_invocation is not null;

create function atum_private.cloud_group_invocation_link() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare admitted uuid;
begin
  select r.invocation into admitted from atum_private.cloud_group_runs r
    where r.room=new.room and r.event=new.event and r.agent=new.agent and r.owner=new.owner;
  if admitted is not null then new.cloud_group_invocation:=admitted; end if;
  return new;
end $$;
create trigger cloud_group_invocation_link
  before insert on atum.matrix_invocations
  for each row execute function atum_private.cloud_group_invocation_link();

alter table atum_private.cloud_group_rooms enable row level security;
alter table atum_private.cloud_group_membership_events enable row level security;
alter table atum_private.cloud_group_event_invocations enable row level security;
alter table atum_private.cloud_group_runs enable row level security;
alter table atum_private.cloud_group_decisions enable row level security;
revoke all on atum_private.cloud_group_rooms,atum_private.cloud_group_membership_events,
  atum_private.cloud_group_event_invocations,atum_private.cloud_group_runs,
  atum_private.cloud_group_decisions from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.cloud_group_freshness(p_freshness jsonb) returns text
language plpgsql immutable security definer set search_path=pg_catalog,pg_temp as $$
declare observed bigint; facts bigint;
begin
  if atum_private.json_keys_exact(p_freshness,array['source']) and p_freshness->>'source'='authoritative' then
    return 'fresh';
  end if;
  if not atum_private.json_keys_exact(p_freshness,array['source','observedStreamPosition','factsStreamPosition'])
      or p_freshness->>'source'<>'projected' then raise exception 'matrix_invalid'; end if;
  if p_freshness->'observedStreamPosition'='null'::jsonb or p_freshness->'factsStreamPosition'='null'::jsonb then
    return 'unknown';
  end if;
  observed:=atum_private.json_int(p_freshness->'observedStreamPosition',0,9007199254740991);
  facts:=atum_private.json_int(p_freshness->'factsStreamPosition',0,9007199254740991);
  if observed is null or facts is null then raise exception 'matrix_invalid'; end if;
  return case when facts>=observed then 'fresh' else 'lagging' end;
end $$;

create function atum_private.cloud_group_members_valid(p_members jsonb) returns boolean
language sql immutable security definer set search_path=pg_catalog,pg_temp as $$
  select case when jsonb_typeof(p_members)='array' then jsonb_array_length(p_members)<=100
    and not exists(select 1 from jsonb_array_elements(p_members) m
      where not coalesce(atum_private.json_keys_exact(m,array['userId','membership','kind']),false)
        or not coalesce(atum_private.json_text(m->'userId','^@[^:[:space:]]+:[^[:space:]]+$',1024),false)
        or coalesce(m->>'membership','') not in ('join','invite','leave','ban','knock')
        or coalesce(m->>'kind','') not in ('owner_agent','app_bot','other_agent','human'))
    else false end
$$;

create function atum_private.cloud_group_capabilities_valid(p_capabilities jsonb) returns boolean
language sql immutable security definer set search_path=pg_catalog,pg_temp as $$
  select case when coalesce(atum_private.json_keys_exact(p_capabilities,array[
      'memoryRead','memoryWrite','files','terminal','code','web','browser','google','devices',
      'sessionSearch','ownerChats','skills','cron','mcp','messaging','delegation']),false) then
    not exists(select 1 from jsonb_each(p_capabilities) capability where jsonb_typeof(capability.value)<>'boolean')
    else false end
$$;

create function atum_private.cloud_group_profile(p_members jsonb,p_complete boolean,p_freshness jsonb) returns text
language plpgsql immutable security definer set search_path=pg_catalog,pg_temp as $$
declare others integer;
begin
  if p_complete is null or not atum_private.cloud_group_members_valid(p_members) then raise exception 'matrix_invalid'; end if;
  perform atum_private.cloud_group_freshness(p_freshness);
  select count(*) into others from jsonb_array_elements(p_members) m
    where m->>'membership' in ('join','invite') and m->>'kind' in ('human','other_agent');
  return case when p_complete and atum_private.cloud_group_freshness(p_freshness)='fresh' and others=0
    then 'full' else 'reply_only' end;
end $$;

create function atum_private.cloud_group_capabilities(p_enabled boolean) returns jsonb
language sql immutable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object(
    'memoryRead',p_enabled,'memoryWrite',p_enabled,'files',p_enabled,'terminal',p_enabled,
    'code',p_enabled,'web',p_enabled,'browser',p_enabled,'google',p_enabled,'devices',p_enabled,
    'sessionSearch',p_enabled,'ownerChats',p_enabled,'skills',p_enabled,'cron',p_enabled,
    'mcp',p_enabled,'messaging',p_enabled,'delegation',p_enabled)
$$;

create function atum_private.cloud_group_binding(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_agent_user text
) returns atum_private.cloud_enrollments
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; a atum.matrix_agents; x atum.matrix_executors;
begin
  if p_credential_digest !~ '^[a-f0-9]{64}$'
      or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied';
  end if;
  select * into e from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud' and state='active' and trust='trusted' for share;
  select * into x from atum.matrix_executors where id=p_executor and owner=e.owner and agent=e.agent and kind='cloud' for share;
  select * into a from atum.matrix_agents where owner=e.owner and principal=e.agent and app_id is null for share;
  if e.id is null or x.id is null or a.principal is null or a.matrix_user is distinct from p_agent_user then
    raise exception 'matrix_denied';
  end if;
  return e;
end $$;

-- Authoritative Matrix classification. Unknown identities are human; only
-- platform registries can classify an agent or app bot.
create function atum.cloud_group_classify(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_agent_user text,p_owner_user text,p_users jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; item jsonb; result jsonb:='[]'::jsonb; uid text; kind text;
begin
  e:=atum_private.cloud_group_binding(p_controller,p_executor,p_credential_digest,p_agent_user);
  if p_owner_user !~ '^@[^:[:space:]]+:[^[:space:]]+$' or jsonb_typeof(p_users)<>'array'
      or jsonb_array_length(p_users)>110 then raise exception 'matrix_invalid'; end if;
  for item in select value from jsonb_array_elements(p_users) loop
    uid:=item#>>'{}';
    if uid is null or uid !~ '^@[^:[:space:]]+:[^[:space:]]+$' or length(uid)>1024 then raise exception 'matrix_invalid'; end if;
    kind:=case
      when uid=p_owner_user then 'owner'
      when exists(select 1 from atum.matrix_agents m where m.owner=e.owner and m.matrix_user=uid) then 'owner_agent'
      when exists(select 1 from atum_private.app_bots b where b.matrix_user=uid) then 'app_bot'
      when exists(select 1 from atum.matrix_agents m where m.matrix_user=uid) then 'other_agent'
      else 'human' end;
    result:=result||jsonb_build_array(jsonb_build_object('userId',uid,'kind',kind));
  end loop;
  -- `usualCapabilities` is only the pre-group upper bound. Model, tool,
  -- connector, home and execution-policy gates remain authoritative, and the
  -- controller MUST execute the profile/capability set returned by claim rather
  -- than this classification value.
  return jsonb_build_object('ownerPrincipal',e.owner,'agentPrincipal',e.agent,
    'users',result,'usualCapabilities',atum_private.cloud_group_capabilities(true));
end $$;

create function atum.cloud_group_epoch_read(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_agent_user text,p_room text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; epoch bigint;
begin
  e:=atum_private.cloud_group_binding(p_controller,p_executor,p_credential_digest,p_agent_user);
  if p_room !~ '^!.+' or length(p_room)>1024 then raise exception 'matrix_invalid'; end if;
  insert into atum_private.cloud_group_rooms(room) values(p_room) on conflict(room) do nothing;
  select audience_epoch into epoch from atum_private.cloud_group_rooms where room=p_room;
  return jsonb_build_object('audienceEpoch',epoch,'observedStreamToken',
    (select observed_stream_token from atum_private.cloud_group_rooms where room=p_room));
end $$;

-- Synapse membership events are the epoch source. Every first-seen join or
-- invite other than the owner and answering agent increments once. Stream
-- positions/tokens are retained for the projected freshness rule even though
-- the current Shell path uses a direct authoritative read.
create function atum.cloud_group_audience_observe(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_agent_user text,p_owner_user text,
  p_room text,p_events jsonb,p_observed_stream_position bigint,p_facts_stream_position bigint,
  p_observed_stream_token text,p_facts_stream_token text
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; item jsonb; inserted integer; advances boolean; epoch bigint; previous_membership text;
begin
  e:=atum_private.cloud_group_binding(p_controller,p_executor,p_credential_digest,p_agent_user);
  if p_room !~ '^!.+' or length(p_room)>1024 or p_owner_user !~ '^@[^:[:space:]]+:[^[:space:]]+$'
      or jsonb_typeof(p_events)<>'array' or jsonb_array_length(p_events)>500
      or p_observed_stream_position<0 or p_facts_stream_position<0
      or length(coalesce(p_observed_stream_token,''))>4096 or length(coalesce(p_facts_stream_token,''))>4096
  then raise exception 'matrix_invalid'; end if;
  insert into atum_private.cloud_group_rooms(room) values(p_room) on conflict(room) do nothing;
  perform 1 from atum_private.cloud_group_rooms where room=p_room for update;
  for item in select value from jsonb_array_elements(p_events) loop
    if not atum_private.json_keys_exact(item,array['eventId','userId','membership','streamPosition'])
        or coalesce(item->>'eventId','') !~ '^\$.+' or length(item->>'eventId')>1024
        or coalesce(item->>'userId','') !~ '^@[^:[:space:]]+:[^[:space:]]+$' or length(item->>'userId')>1024
        or coalesce(item->>'membership','') not in ('join','invite','leave','ban','knock')
        or (item->'streamPosition'<>'null'::jsonb
          and atum_private.json_int(item->'streamPosition',0,9007199254740991) is null)
    then raise exception 'matrix_invalid'; end if;
    select membership into previous_membership from atum_private.cloud_group_membership_events
      where room=p_room and matrix_user=item->>'userId' order by observed_at desc,event desc limit 1;
    advances:=previous_membership is distinct from item->>'membership' and item->>'membership' in ('join','invite')
      and item->>'userId' not in (p_owner_user,p_agent_user);
    insert into atum_private.cloud_group_membership_events(room,event,matrix_user,membership,stream_position,advances_epoch)
      values(p_room,item->>'eventId',item->>'userId',item->>'membership',
        case when item->'streamPosition'='null'::jsonb then null else (item->>'streamPosition')::bigint end,advances)
      on conflict(room,event) do nothing;
    get diagnostics inserted=row_count;
    if inserted=1 and advances then
      update atum_private.cloud_group_rooms set audience_epoch=audience_epoch+1 where room=p_room;
    end if;
  end loop;
  update atum_private.cloud_group_rooms set
    observed_stream_position=case when p_observed_stream_position is null then observed_stream_position
      else greatest(coalesce(observed_stream_position,p_observed_stream_position),p_observed_stream_position) end,
    facts_stream_position=case when p_facts_stream_position is null then facts_stream_position
      else greatest(coalesce(facts_stream_position,p_facts_stream_position),p_facts_stream_position) end,
    observed_stream_token=coalesce(p_observed_stream_token,observed_stream_token),
    facts_stream_token=coalesce(p_facts_stream_token,facts_stream_token),updated_at=clock_timestamp()
    where room=p_room returning audience_epoch into epoch;
  return jsonb_build_object('audienceEpoch',epoch,'freshness',
    case when p_observed_stream_position is not null and p_facts_stream_position is not null
      then jsonb_build_object('source','projected','observedStreamPosition',p_observed_stream_position,
        'factsStreamPosition',p_facts_stream_position)
      else jsonb_build_object('source','authoritative') end);
end $$;

create function atum_private.cloud_group_claim_candidate(
  p_request jsonb,p_facts jsonb,p_capabilities jsonb,p_event_already_invoked boolean,
  p_membership_read_at bigint,p_decided_at bigint
) returns jsonb
language plpgsql immutable security definer set search_path=pg_catalog,pg_temp as $$
declare reason text; addressed text; profile text;
begin
  if not atum_private.json_keys_exact(p_facts,array['roomId','eventId','agentUserId','encrypted','agentMembership',
      'ownerMembership','senderKind','senderVerified','eventKind','mentionsAgent','mentionsOtherOwnAgent','mentionsRoom',
      'replyTarget','eventAlreadyInvoked','members','audienceComplete','audienceEpoch','freshness'])
      or jsonb_typeof(p_facts->'encrypted')<>'boolean'
      or coalesce(p_facts->>'agentMembership','') not in ('join','invite','leave','ban','knock')
      or coalesce(p_facts->>'ownerMembership','') not in ('join','invite','leave','ban','knock')
      or coalesce(p_facts->>'senderKind','') not in ('owner','owner_agent','app_bot','other_agent','human')
      or jsonb_typeof(p_facts->'senderVerified')<>'boolean'
      or coalesce(p_facts->>'eventKind','') not in ('text','edit','reaction','redaction','thread','file','notice')
      or jsonb_typeof(p_facts->'mentionsAgent')<>'boolean'
      or jsonb_typeof(p_facts->'mentionsOtherOwnAgent')<>'boolean'
      or jsonb_typeof(p_facts->'mentionsRoom')<>'boolean'
      or coalesce(p_facts->>'replyTarget','') not in ('none','self','own_agent','other_agent','app_bot','person')
      or jsonb_typeof(p_facts->'eventAlreadyInvoked')<>'boolean'
      or not atum_private.cloud_group_members_valid(p_facts->'members')
      or jsonb_typeof(p_facts->'audienceComplete')<>'boolean'
      or atum_private.json_int(p_facts->'audienceEpoch',0,9007199254740991) is null
      or not atum_private.cloud_group_capabilities_valid(p_capabilities)
  then raise exception 'matrix_invalid'; end if;
  perform atum_private.cloud_group_freshness(p_facts->'freshness');
  reason:=case
    when p_event_already_invoked then 'event_already_invoked'
    when coalesce((p_facts->>'encrypted')::boolean,false) then 'encrypted_room'
    when p_facts->>'agentMembership'<>'join' then 'agent_not_member'
    when p_facts->>'ownerMembership'<>'join' then 'owner_not_member'
    when coalesce((p_facts->>'senderVerified')::boolean,false)=false then 'sender_unverified'
    when p_facts->>'senderKind' in ('owner_agent','app_bot','other_agent') then 'agent_sender'
    when p_facts->>'senderKind'<>'owner' then 'sender_not_owner'
    when p_facts->>'eventKind'<>'text' then 'not_text'
    else null end;
  addressed:=case when coalesce((p_facts->>'mentionsAgent')::boolean,false) then 'mention'
    when coalesce((p_facts->>'mentionsOtherOwnAgent')::boolean,false)=false and p_facts->>'replyTarget'='self' then 'reply'
    else null end;
  if reason is null and addressed is null then reason:='not_addressed'; end if;
  if reason is not null then
    return jsonb_build_object('admitted',false,'silent',true,'reason',reason,
      'invocationId',p_request->>'invocationId','membershipReadAt',p_membership_read_at,
      'decidedAt',p_decided_at,'freshness',p_facts->'freshness');
  end if;
  profile:=atum_private.cloud_group_profile(p_facts->'members',coalesce((p_facts->>'audienceComplete')::boolean,false),p_facts->'freshness');
  return jsonb_build_object('admitted',true,'addressedBy',addressed,'profile',profile,
    'flags',case when profile='full' then '{"shared_room":false,"reply_only":false,"pet_surface":false}'::jsonb
      else '{"shared_room":true,"reply_only":true,"pet_surface":false}'::jsonb end,
    'capabilities',case when profile='full' then p_capabilities else atum_private.cloud_group_capabilities(false) end,
    'claimEpoch',(p_facts->>'audienceEpoch')::bigint,'invocationId',p_request->>'invocationId',
    'membershipReadAt',p_membership_read_at,'decidedAt',p_decided_at,'freshness',p_facts->'freshness');
end $$;

create function atum.cloud_group_claim(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_request jsonb,p_facts jsonb,
  p_capabilities jsonb,p_membership_read_at bigint
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; v_request_key text; winner uuid; candidate jsonb; result jsonb;
  stored_epoch bigint; decided bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if not atum_private.json_keys_exact(p_request,array['invocationId','roomId','eventId','agentUserId'])
      or coalesce(p_request->>'invocationId','') !~ '^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$'
      or coalesce(p_request->>'roomId','') !~ '^!.+' or length(p_request->>'roomId')>1024
      or coalesce(p_request->>'eventId','') !~ '^\$.+' or length(p_request->>'eventId')>1024
      or p_membership_read_at<0 or decided<p_membership_read_at or decided>p_membership_read_at+5000
      or not atum_private.cloud_group_capabilities_valid(p_capabilities)
  then raise exception 'matrix_invalid'; end if;
  perform atum_private.cloud_group_claim_candidate(p_request,p_facts,p_capabilities,false,p_membership_read_at,decided);
  e:=atum_private.cloud_group_binding(p_controller,p_executor,p_credential_digest,p_request->>'agentUserId');
  if p_facts->>'roomId' is distinct from p_request->>'roomId' or p_facts->>'eventId' is distinct from p_request->>'eventId'
      or p_facts->>'agentUserId' is distinct from p_request->>'agentUserId' then raise exception 'matrix_invalid'; end if;
  select audience_epoch into stored_epoch from atum_private.cloud_group_rooms
    where room=p_request->>'roomId' for share;
  if not found or atum_private.json_int(p_facts->'audienceEpoch',0,9007199254740991) is distinct from stored_epoch
    then raise exception 'matrix_denied'; end if;
  v_request_key:=concat_ws(E'\x1f','claim',p_request->>'invocationId',p_request->>'roomId',p_request->>'eventId',p_request->>'agentUserId');
  select invocation into winner from atum_private.cloud_group_event_invocations
    where room=p_request->>'roomId' and event=p_request->>'eventId' and agent=e.agent;
  candidate:=atum_private.cloud_group_claim_candidate(p_request,p_facts,p_capabilities,
    winner is not null and winner<>(p_request->>'invocationId')::uuid,p_membership_read_at,decided);
  -- Ignored traffic owns no event slot. Only an admitted candidate competes for
  -- the one durable trigger-event binding, so a later legitimate claim remains possible.
  if candidate->>'admitted'='true' then
    insert into atum_private.cloud_group_event_invocations(room,event,agent,invocation)
      values(p_request->>'roomId',p_request->>'eventId',e.agent,(p_request->>'invocationId')::uuid)
      on conflict(room,event,agent) do nothing;
    select invocation into winner from atum_private.cloud_group_event_invocations
      where room=p_request->>'roomId' and event=p_request->>'eventId' and agent=e.agent;
    candidate:=atum_private.cloud_group_claim_candidate(p_request,p_facts,p_capabilities,
      winner<>(p_request->>'invocationId')::uuid,p_membership_read_at,decided);
  end if;
  insert into atum_private.cloud_group_decisions(request_key,kind,invocation,decision)
    values(v_request_key,'claim',(p_request->>'invocationId')::uuid,candidate) on conflict(request_key) do nothing;
  select decision into result from atum_private.cloud_group_decisions where request_key=v_request_key;
  if result->>'admitted'='true' then
    insert into atum_private.cloud_group_runs(invocation,room,event,owner,agent,profile_claimed,invocation_profile,claim_epoch)
      values((p_request->>'invocationId')::uuid,p_request->>'roomId',p_request->>'eventId',e.owner,e.agent,
        result->>'profile',result->>'profile',(result->>'claimEpoch')::bigint) on conflict(invocation) do nothing;
  end if;
  return result;
end $$;

create function atum_private.cloud_group_fence_candidate(
  p_request jsonb,p_facts jsonb,p_profile text,p_claim_epoch bigint,p_audience_epoch bigint,p_decided_at bigint
) returns jsonb
language plpgsql immutable security definer set search_path=pg_catalog,pg_temp as $$
declare reason text; rerun text:='none'; fresh text:=atum_private.cloud_group_freshness(p_facts->'freshness');
begin
  if not atum_private.json_keys_exact(p_facts,
      array['roomId','eventId','agentUserId','encrypted','agentMembership','ownerMembership','effect',
        'invocationProfile','claimEpoch','audienceEpoch','freshness'],array['childRunId'])
      or jsonb_typeof(p_facts->'encrypted')<>'boolean'
      or coalesce(p_facts->>'agentMembership','') not in ('join','invite','leave','ban','knock')
      or coalesce(p_facts->>'ownerMembership','') not in ('join','invite','leave','ban','knock')
      or coalesce(p_facts->>'effect','') not in ('memoryRead','memoryWrite','files','terminal','code','web','browser','google','devices',
        'sessionSearch','ownerChats','skills','cron','mcp','messaging','delegation')
      or coalesce(p_facts->>'invocationProfile','') not in ('full','reply_only')
      or atum_private.json_int(p_facts->'claimEpoch',0,9007199254740991) is null
      or atum_private.json_int(p_facts->'audienceEpoch',0,9007199254740991) is null
      or ((p_facts ? 'childRunId') and not atum_private.json_text(p_facts->'childRunId','^[A-Za-z0-9._:-]+$',128))
  then raise exception 'matrix_invalid'; end if;
  perform atum_private.cloud_group_freshness(p_facts->'freshness');
  reason:=case
    when coalesce((p_facts->>'encrypted')::boolean,false) then 'encrypted_room'
    when p_facts->>'agentMembership'<>'join' then 'agent_not_member'
    when p_facts->>'ownerMembership'<>'join' then 'owner_not_member'
    when p_profile='reply_only' then 'profile_reply_only'
    when p_audience_epoch>p_claim_epoch then 'audience_changed'
    when fresh='unknown' then 'membership_unknown'
    when fresh='lagging' then 'membership_lagging'
    else null end;
  if reason is null then
    return jsonb_build_object('verdict','proceed','profile','full','invocationId',p_request->>'invocationId',
      'claimEpoch',p_claim_epoch,'audienceEpoch',p_audience_epoch,'decidedAt',p_decided_at,'freshness',p_facts->'freshness');
  end if;
  if reason in ('audience_changed','membership_unknown','membership_lagging') then rerun:='reply_only'; end if;
  return jsonb_build_object('verdict','halt','reason',reason,'rerun',rerun,'invocationId',p_request->>'invocationId',
    'claimEpoch',p_claim_epoch,'audienceEpoch',p_audience_epoch,'decidedAt',p_decided_at,'freshness',p_facts->'freshness');
end $$;

create function atum.cloud_group_fence(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_request jsonb,p_facts jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; run atum_private.cloud_group_runs; v_request_key text; candidate jsonb; result jsonb;
  epoch bigint; decided bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if not atum_private.json_keys_exact(p_request,
      case when p_request ? 'childRunId' then array['invocationId','roomId','eventId','agentUserId','effect','childRunId']
        else array['invocationId','roomId','eventId','agentUserId','effect'] end)
      or p_request->>'effect' not in ('memoryRead','memoryWrite','files','terminal','code','web','browser','google','devices',
        'sessionSearch','ownerChats','skills','cron','mcp','messaging','delegation')
  then raise exception 'matrix_invalid'; end if;
  e:=atum_private.cloud_group_binding(p_controller,p_executor,p_credential_digest,p_request->>'agentUserId');
  select * into run from atum_private.cloud_group_runs where invocation=(p_request->>'invocationId')::uuid
    and room=p_request->>'roomId' and event=p_request->>'eventId' and owner=e.owner and agent=e.agent for update;
  if not found then raise exception 'matrix_denied'; end if;
  select audience_epoch into epoch from atum_private.cloud_group_rooms where room=run.room;
  if not found then raise exception 'matrix_denied'; end if;
  if p_facts->>'roomId' is distinct from run.room or p_facts->>'eventId' is distinct from run.event
      or p_facts->>'agentUserId' is distinct from p_request->>'agentUserId'
      or p_facts->>'effect' is distinct from p_request->>'effect'
      or atum_private.json_int(p_facts->'audienceEpoch',0,9007199254740991) is distinct from epoch
      or coalesce(p_facts->>'childRunId','') is distinct from coalesce(p_request->>'childRunId','')
  then raise exception 'matrix_invalid'; end if;
  v_request_key:=concat_ws(E'\x1f','fence',p_request->>'invocationId',p_request->>'roomId',p_request->>'eventId',
    p_request->>'agentUserId',p_request->>'effect',coalesce(p_request->>'childRunId',''));
  select decision into result from atum_private.cloud_group_decisions where request_key=v_request_key;
  if result is not null then return result; end if;
  candidate:=atum_private.cloud_group_fence_candidate(p_request,p_facts,run.invocation_profile,run.claim_epoch,epoch,decided);
  if candidate->>'verdict'='proceed' then return candidate; end if;
  insert into atum_private.cloud_group_decisions(request_key,kind,invocation,decision)
    values(v_request_key,'fence',run.invocation,candidate) on conflict(request_key) do nothing;
  select decision into result from atum_private.cloud_group_decisions where request_key=v_request_key;
  if result->>'rerun'='reply_only' then
    update atum_private.cloud_group_runs set invocation_profile='reply_only',tainted=true,updated_at=clock_timestamp()
      where invocation=run.invocation;
  end if;
  return result;
end $$;

-- A failed authoritative membership read is itself a stored fence outcome.
-- This RPC needs no reader facts: it authenticates the invocation, records the
-- closed decision and downgrades the run in the same transaction.
create function atum.cloud_group_membership_unknown(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_request jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; run atum_private.cloud_group_runs; v_request_key text; result jsonb;
  epoch bigint; reason text; rerun text; decided bigint:=floor(extract(epoch from clock_timestamp())*1000);
  freshness jsonb:='{"source":"projected","observedStreamPosition":null,"factsStreamPosition":null}'::jsonb;
begin
  if not atum_private.json_keys_exact(p_request,
      case when p_request ? 'childRunId' then array['invocationId','roomId','eventId','agentUserId','effect','childRunId']
        else array['invocationId','roomId','eventId','agentUserId','effect'] end)
      or p_request->>'effect' not in ('memoryRead','memoryWrite','files','terminal','code','web','browser','google','devices',
        'sessionSearch','ownerChats','skills','cron','mcp','messaging','delegation')
  then raise exception 'matrix_invalid'; end if;
  e:=atum_private.cloud_group_binding(p_controller,p_executor,p_credential_digest,p_request->>'agentUserId');
  select * into run from atum_private.cloud_group_runs where invocation=(p_request->>'invocationId')::uuid
    and room=p_request->>'roomId' and event=p_request->>'eventId' and owner=e.owner and agent=e.agent for update;
  if not found then raise exception 'matrix_denied'; end if;
  select audience_epoch into epoch from atum_private.cloud_group_rooms where room=run.room;
  if not found then epoch:=run.claim_epoch; end if;
  v_request_key:=concat_ws(E'\x1f','fence',p_request->>'invocationId',p_request->>'roomId',p_request->>'eventId',
    p_request->>'agentUserId',p_request->>'effect',coalesce(p_request->>'childRunId',''));
  select decision into result from atum_private.cloud_group_decisions where request_key=v_request_key;
  if result is not null then return result; end if;
  reason:=case when run.invocation_profile='reply_only' then 'profile_reply_only'
    when epoch>run.claim_epoch then 'audience_changed' else 'membership_unknown' end;
  rerun:=case when reason in ('audience_changed','membership_unknown') then 'reply_only' else 'none' end;
  result:=jsonb_build_object('verdict','halt','reason',reason,'rerun',rerun,
    'invocationId',run.invocation,'claimEpoch',run.claim_epoch,'audienceEpoch',epoch,
    'decidedAt',decided,'freshness',freshness);
  insert into atum_private.cloud_group_decisions(request_key,kind,invocation,decision)
    values(v_request_key,'fence',run.invocation,result) on conflict(request_key) do nothing;
  select decision into result from atum_private.cloud_group_decisions where request_key=v_request_key;
  if result->>'rerun'='reply_only' then
    update atum_private.cloud_group_runs set invocation_profile='reply_only',tainted=true,updated_at=clock_timestamp()
      where invocation=run.invocation;
  end if;
  return result;
end $$;

create function atum_private.cloud_group_publish_candidate(
  p_request jsonb,p_facts jsonb,p_profile text,p_claim_epoch bigint,p_audience_epoch bigint,
  p_membership_read_at bigint,p_decided_at bigint
) returns jsonb
language plpgsql immutable security definer set search_path=pg_catalog,pg_temp as $$
declare used text:=p_request->>'profileUsed'; live_profile text; tainted boolean:=p_audience_epoch>p_claim_epoch;
  base jsonb:=jsonb_build_object('invocationId',p_request->>'invocationId','claimEpoch',p_claim_epoch,
    'audienceEpoch',p_audience_epoch,'membershipReadAt',p_membership_read_at,'decidedAt',p_decided_at,
    'freshness',p_facts->'freshness','tainted',p_audience_epoch>p_claim_epoch,
    'profileClaimed',p_profile,'profileUsed',p_request->>'profileUsed');
begin
  if not atum_private.json_keys_exact(p_facts,array['roomId','eventId','agentUserId','encrypted','agentMembership',
      'ownerMembership','profileClaimed','profileUsed','members','audienceComplete','claimEpoch','audienceEpoch','freshness'])
      or jsonb_typeof(p_facts->'encrypted')<>'boolean'
      or coalesce(p_facts->>'agentMembership','') not in ('join','invite','leave','ban','knock')
      or coalesce(p_facts->>'ownerMembership','') not in ('join','invite','leave','ban','knock')
      or coalesce(p_facts->>'profileClaimed','') not in ('full','reply_only')
      or coalesce(p_facts->>'profileUsed','') not in ('full','reply_only')
      or not atum_private.cloud_group_members_valid(p_facts->'members')
      or jsonb_typeof(p_facts->'audienceComplete')<>'boolean'
      or atum_private.json_int(p_facts->'claimEpoch',0,9007199254740991) is null
      or atum_private.json_int(p_facts->'audienceEpoch',0,9007199254740991) is null
  then raise exception 'matrix_invalid'; end if;
  perform atum_private.cloud_group_freshness(p_facts->'freshness');
  if coalesce((p_facts->>'encrypted')::boolean,false) then return base||'{"verdict":"withhold","reason":"encrypted_room","rerun":"none"}'::jsonb; end if;
  if p_facts->>'agentMembership'<>'join' then return base||'{"verdict":"withhold","reason":"agent_not_member","rerun":"none"}'::jsonb; end if;
  if p_facts->>'ownerMembership'<>'join' then return base||'{"verdict":"withhold","reason":"owner_not_member","rerun":"none"}'::jsonb; end if;
  live_profile:=atum_private.cloud_group_profile(p_facts->'members',coalesce((p_facts->>'audienceComplete')::boolean,false),p_facts->'freshness');
  if used='full' and p_profile='reply_only' then
    return base||jsonb_build_object('verdict','withhold','reason','profile_exceeds_claim','rerun','none','profileAtPublish',live_profile);
  end if;
  if used='full' and (tainted or live_profile='reply_only') then
    return base||jsonb_build_object('verdict','withhold','reason','profile_downgraded','rerun','reply_only','profileAtPublish',live_profile);
  end if;
  return base||jsonb_build_object('verdict','publish','profileAtPublish',live_profile);
end $$;

create function atum.cloud_group_publish(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_request jsonb,p_facts jsonb,p_membership_read_at bigint
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; run atum_private.cloud_group_runs; v_request_key text; candidate jsonb; result jsonb;
  epoch bigint; decided bigint:=floor(extract(epoch from clock_timestamp())*1000);
begin
  if not atum_private.json_keys_exact(p_request,array['invocationId','roomId','eventId','agentUserId','profileUsed'])
      or p_request->>'profileUsed' not in ('full','reply_only') or p_membership_read_at<0
      or decided<p_membership_read_at or decided>p_membership_read_at+5000 then raise exception 'matrix_invalid'; end if;
  e:=atum_private.cloud_group_binding(p_controller,p_executor,p_credential_digest,p_request->>'agentUserId');
  select * into run from atum_private.cloud_group_runs where invocation=(p_request->>'invocationId')::uuid
    and room=p_request->>'roomId' and event=p_request->>'eventId' and owner=e.owner and agent=e.agent for update;
  if not found then raise exception 'matrix_denied'; end if;
  select audience_epoch into epoch from atum_private.cloud_group_rooms where room=run.room;
  if not found then raise exception 'matrix_denied'; end if;
  if p_facts->>'roomId' is distinct from run.room or p_facts->>'eventId' is distinct from run.event
      or p_facts->>'agentUserId' is distinct from p_request->>'agentUserId'
      or p_facts->>'profileUsed' is distinct from p_request->>'profileUsed'
      or atum_private.json_int(p_facts->'audienceEpoch',0,9007199254740991) is distinct from epoch
  then raise exception 'matrix_invalid'; end if;
  v_request_key:=concat_ws(E'\x1f','publish',p_request->>'invocationId',p_request->>'roomId',p_request->>'eventId',
    p_request->>'agentUserId',p_request->>'profileUsed');
  select decision into result from atum_private.cloud_group_decisions where request_key=v_request_key;
  if result is not null then return result; end if;
  candidate:=atum_private.cloud_group_publish_candidate(p_request,p_facts,run.invocation_profile,run.claim_epoch,epoch,
    p_membership_read_at,decided);
  insert into atum_private.cloud_group_decisions(request_key,kind,invocation,decision)
    values(v_request_key,'publish',run.invocation,candidate) on conflict(request_key) do nothing;
  select decision into result from atum_private.cloud_group_decisions where request_key=v_request_key;
  if result->>'rerun'='reply_only' then
    update atum_private.cloud_group_runs set invocation_profile='reply_only',tainted=true,updated_at=clock_timestamp()
      where invocation=run.invocation;
  end if;
  return result;
end $$;

comment on function atum.cloud_group_claim(uuid,uuid,text,jsonb,jsonb,jsonb,bigint) is
  'atum.cloud-group/1 claim decision. No hashing: the bounded request fields form the unique decision key directly.';
comment on function atum.cloud_group_fence(uuid,uuid,text,jsonb,jsonb) is
  'atum.cloud-group/1 authority-effect fence. Halts atomically move the invocation to reply_only.';
comment on function atum.cloud_group_membership_unknown(uuid,uuid,text,jsonb) is
  'atum.cloud-group/1 failed-reader fence. Stores membership_unknown and atomically moves the invocation to reply_only.';
comment on function atum.cloud_group_publish(uuid,uuid,text,jsonb,jsonb,bigint) is
  'atum.cloud-group/1 publish gate. Full output is withheld after taint and rerun keeps the invocation id.';

revoke all on function atum_private.cloud_group_freshness(jsonb),atum_private.cloud_group_members_valid(jsonb),
  atum_private.cloud_group_capabilities_valid(jsonb),atum_private.cloud_group_profile(jsonb,boolean,jsonb),
  atum_private.cloud_group_capabilities(boolean),
  atum_private.cloud_group_binding(uuid,uuid,text,text),atum_private.cloud_group_claim_candidate(jsonb,jsonb,jsonb,boolean,bigint,bigint),
  atum_private.cloud_group_fence_candidate(jsonb,jsonb,text,bigint,bigint,bigint),
  atum_private.cloud_group_publish_candidate(jsonb,jsonb,text,bigint,bigint,bigint,bigint),
  atum_private.cloud_group_invocation_link()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_group_classify(uuid,uuid,text,text,text,jsonb),
  atum.cloud_group_epoch_read(uuid,uuid,text,text,text),
  atum.cloud_group_audience_observe(uuid,uuid,text,text,text,text,jsonb,bigint,bigint,text,text),
  atum.cloud_group_claim(uuid,uuid,text,jsonb,jsonb,jsonb,bigint),
  atum.cloud_group_fence(uuid,uuid,text,jsonb,jsonb),
  atum.cloud_group_membership_unknown(uuid,uuid,text,jsonb),
  atum.cloud_group_publish(uuid,uuid,text,jsonb,jsonb,bigint)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_group_classify(uuid,uuid,text,text,text,jsonb),
  atum.cloud_group_epoch_read(uuid,uuid,text,text,text),
  atum.cloud_group_audience_observe(uuid,uuid,text,text,text,text,jsonb,bigint,bigint,text,text),
  atum.cloud_group_claim(uuid,uuid,text,jsonb,jsonb,jsonb,bigint),
  atum.cloud_group_fence(uuid,uuid,text,jsonb,jsonb),
  atum.cloud_group_membership_unknown(uuid,uuid,text,jsonb),
  atum.cloud_group_publish(uuid,uuid,text,jsonb,jsonb,bigint) to service_role;

commit;
