-- A phone-created assistant is one durable operation: platform identity,
-- portable definition, cloud enrollment and one controller-created Matrix room.
-- Existing authorities still perform each effect; this table only binds their
-- idempotent request identities and the controller's canonical room result.
begin;

create table atum_private.mobile_agent_lifecycle_requests (
  owner uuid not null references atum.principals(id) on delete restrict,
  request uuid not null,
  input_hash text not null check (input_hash ~ '^[a-f0-9]{64}$'),
  display_name text not null,
  owner_device text not null check (owner_device ~ '^[!-~]{1,255}$'),
  disclosure_version integer not null check (disclosure_version >= 1),
  agent uuid references atum.principals(id) on delete restrict,
  assistant uuid references atum.assistants(id) on delete restrict,
  enrollment uuid unique references atum_private.cloud_enrollments(id) on delete restrict,
  room_id text unique check (room_id is null or length(room_id) between 2 and 1024
    and room_id ~ '^![!-~]+$'),
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  primary key(owner,request),
  check ((agent is null and assistant is null and enrollment is null and room_id is null)
    or (agent is not null and assistant is not null)),
  check (enrollment is not null or room_id is null)
);
alter table atum_private.mobile_agent_lifecycle_requests enable row level security;
revoke all on atum_private.mobile_agent_lifecycle_requests
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum.mobile_agent_lifecycle_capability(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare disclosure integer; access jsonb; reason text;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select version into disclosure from atum_private.cloud_disclosures
    where kind='cloud' and active order by version desc limit 1;
  access:=atum.cloud_entitlement(p_owner);
  if disclosure is null then reason:='not_offered';
  elsif coalesce(access->>'effective','none')='none' then reason:=coalesce(access->>'reason','entitlement_required');
  elsif (select count(*) from atum_private.matrix_agent_create_requests where owner=p_owner)>=50 then reason:='limit';
  elsif not exists(select 1 from atum_private.cloud_controllers c where c.active and c.retired_at is null
      and (select count(*) from atum_private.cloud_enrollments e where e.controller=c.id
        and e.state not in ('revoking','revoked'))<c.capacity) then reason:='capacity_unavailable';
  end if;
  return jsonb_strip_nulls(jsonb_build_object('profile','atum.agent-lifecycle/1',
    'available',reason is null,'disclosureVersion',disclosure,'reason',reason));
end $$;

create function atum.mobile_agent_lifecycle_begin(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare request_id uuid; name text; owner_device text; disclosure integer; fingerprint text;
  row atum_private.mobile_agent_lifecycle_requests;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
      is distinct from array['disclosureVersion','displayName','ownerDevice','requestId']::text[]
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'disclosureVersion')<>'number'
    or (p_input->>'disclosureVersion') !~ '^[1-9][0-9]{0,8}$'
  then raise exception 'matrix_invalid'; end if;
  request_id:=(p_input->>'requestId')::uuid;
  name:=btrim(p_input->>'displayName'); owner_device:=p_input->>'ownerDevice';
  disclosure:=(p_input->>'disclosureVersion')::integer;
  if name is null or char_length(name) not between 1 and 40 or name ~ '[\x00-\x1F\x7F]'
    or owner_device is null or owner_device !~ '^[!-~]{1,255}$'
    or not exists(select 1 from atum_private.cloud_disclosures
      where kind='cloud' and active and version=disclosure)
  then raise exception 'matrix_invalid'; end if;
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  fingerprint:=encode(extensions.digest(convert_to(jsonb_build_object(
    'displayName',name,'ownerDevice',owner_device,'disclosureVersion',disclosure)::text,'utf8'),'sha256'),'hex');
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle:'||p_owner::text||':'||request_id::text,232));
  select * into row from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and request=request_id for update;
  if found then
    if row.input_hash<>fingerprint then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  else
    insert into atum_private.mobile_agent_lifecycle_requests(
      owner,request,input_hash,display_name,owner_device,disclosure_version)
    values(p_owner,request_id,fingerprint,name,owner_device,disclosure) returning * into row;
  end if;
  return jsonb_build_object('requestId',row.request,'displayName',row.display_name,
    'ownerDevice',row.owner_device,'disclosureVersion',row.disclosure_version,
    'agentPrincipal',row.agent,'assistantId',row.assistant,'enrollmentId',row.enrollment);
end $$;

create function atum.mobile_agent_lifecycle_resume(p_owner uuid,p_request uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.mobile_agent_lifecycle_requests;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found or p_request is null then raise exception 'matrix_denied'; end if;
  select * into row from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and request=p_request;
  if not found then raise exception 'matrix_not_found'; end if;
  return jsonb_build_object('requestId',row.request,'displayName',row.display_name,
    'ownerDevice',row.owner_device,'disclosureVersion',row.disclosure_version,
    'agentPrincipal',row.agent,'assistantId',row.assistant,'enrollmentId',row.enrollment);
end $$;

create function atum.mobile_agent_lifecycle_bind_agent(
  p_owner uuid,p_request uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.mobile_agent_lifecycle_requests; assistant_id uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle:'||p_owner::text||':'||p_request::text,232));
  select * into row from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and request=p_request for update;
  if not found then raise exception 'matrix_not_found'; end if;
  select a.id into assistant_id from atum_private.matrix_agent_create_requests r
    join atum.matrix_agents m on m.owner=r.owner and m.principal=r.agent and m.app_id is null
    join atum.assistants a on a.owner_principal=m.owner and a.principal=m.principal
    where r.owner=p_owner and r.request=p_request and r.agent=p_agent
      and a.status='active' and not a.is_default;
  if assistant_id is null then raise exception 'matrix_denied'; end if;
  if row.agent is not null and (row.agent<>p_agent or row.assistant<>assistant_id)
    then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  update atum_private.mobile_agent_lifecycle_requests set agent=p_agent,assistant=assistant_id,
    updated_at=clock_timestamp() where owner=p_owner and request=p_request returning * into row;
  return atum.mobile_agent_lifecycle_resume(p_owner,p_request);
end $$;

create function atum.mobile_agent_lifecycle_bind_enrollment(
  p_owner uuid,p_request uuid,p_enrollment uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.mobile_agent_lifecycle_requests; enrollment atum_private.cloud_enrollments;
begin
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle:'||p_owner::text||':'||p_request::text,232));
  select * into row from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and request=p_request for update;
  select * into enrollment from atum_private.cloud_enrollments where id=p_enrollment for share;
  if row.agent is null or enrollment.id is null or enrollment.owner<>p_owner
    or enrollment.agent<>row.agent or enrollment.kind<>'cloud' or enrollment.request_id<>p_request
    then raise exception 'matrix_denied'; end if;
  if row.enrollment is not null and row.enrollment<>p_enrollment
    then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  update atum_private.mobile_agent_lifecycle_requests set enrollment=p_enrollment,
    updated_at=clock_timestamp() where owner=p_owner and request=p_request;
  return atum.mobile_agent_lifecycle_resume(p_owner,p_request);
end $$;

create function atum.mobile_agent_lifecycle_snapshot(p_owner uuid,p_request uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare row atum_private.mobile_agent_lifecycle_requests; assistant atum.assistants;
  matrix_agent atum.matrix_agents; enrollment atum_private.cloud_enrollments; projected jsonb;
  lifecycle_state text:='creating_identity';
begin
  perform 1 from atum.principals p where p.id=p_owner and p.kind='human' and p.state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into row from atum_private.mobile_agent_lifecycle_requests
    where owner=p_owner and request=p_request;
  if not found then raise exception 'matrix_not_found'; end if;
  if row.agent is not null then
    select * into assistant from atum.assistants where id=row.assistant and owner_principal=p_owner
      and principal=row.agent and status='active';
    select * into matrix_agent from atum.matrix_agents where owner=p_owner and principal=row.agent
      and app_id is null;
    if assistant.id is null or matrix_agent.principal is null then raise exception 'matrix_denied'; end if;
    projected:=atum_private.assistant_owner_projection(assistant)
      || jsonb_build_object('principal',row.agent,'matrixUser',matrix_agent.matrix_user,
        'answering',matrix_agent.answering_mode);
    lifecycle_state:='creating_runtime';
  end if;
  if row.enrollment is not null then
    select * into enrollment from atum_private.cloud_enrollments where id=row.enrollment
      and owner=p_owner and agent=row.agent and kind='cloud';
    if enrollment.id is null then raise exception 'matrix_denied'; end if;
    lifecycle_state:=case when row.room_id is null then 'creating_room'
      when matrix_agent.answering_mode='cloud'
        and enrollment.state='active' and enrollment.trust='trusted'
        and coalesce((atum_private.cloud_enrollment_json(enrollment)->>'conversationReady')::boolean,false)
        then 'ready' else 'starting' end;
  end if;
  return jsonb_strip_nulls(jsonb_build_object('profile','atum.agent-lifecycle/1',
    'requestId',row.request,'state',lifecycle_state,'assistant',projected,
    'enrollment',case when enrollment.id is null then null else atum_private.cloud_enrollment_json(enrollment) end,
    'roomId',row.room_id));
end $$;

create function atum.cloud_controller_agent_lifecycle_room(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_room text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_enrollment atum_private.cloud_enrollments;
  v_row atum_private.mobile_agent_lifecycle_requests;
begin
  if p_room is null or length(p_room) not between 2 and 1024 or p_room !~ '^![!-~]+$'
    then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle-executor:'||p_executor::text,232));
  select * into v_enrollment from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud'
      and state not in ('revoking','revoked') for share;
  if not found then raise exception 'matrix_denied'; end if;
  select lifecycle.* into v_row from atum_private.mobile_agent_lifecycle_requests lifecycle
    where lifecycle.enrollment=v_enrollment.id and lifecycle.owner=v_enrollment.owner
      and lifecycle.agent=v_enrollment.agent for update;
  if not found then raise exception 'matrix_denied'; end if;
  if v_row.room_id is not null and v_row.room_id<>p_room
    then raise exception 'matrix_conflict' using errcode='PT409'; end if;
  if v_row.room_id is null then
    update atum_private.mobile_agent_lifecycle_requests set room_id=p_room,
      updated_at=clock_timestamp() where owner=v_row.owner and request=v_row.request;
    -- Assignment polling must observe that conversationBootstrap changed to false.
    update atum_private.cloud_enrollments set updated_at=clock_timestamp()
      where id=v_enrollment.id;
  end if;
  return jsonb_build_object('profile','atum.controller-agent-lifecycle/1','roomId',p_room);
end $$;

-- Preserve every field of 0169's controller projection and add only the
-- provider-owned bootstrap bit for a still-roomless mobile lifecycle request.
create or replace function atum.cloud_controller_assignments(
  p_controller uuid,p_credential_digest text,p_after bigint default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_after is not null and p_after<0 then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(item order by change_id),'[]'::jsonb) into result from (
    select e.change_id,jsonb_strip_nulls(jsonb_build_object(
      'changeId',e.change_id,'executorId',e.executor,'enrollmentId',e.id,
      'kind',e.kind,'ownerPrincipal',e.owner,'_ownerIssuer',coalesce(b.issuer,m.issuer),
      '_ownerMasUser',coalesce(b.subject,oi.subject),'agentPrincipal',e.agent,
      'agentUserId',m.matrix_user,'deviceId',x.device,'enrollmentState',e.state,
      'trust',e.trust,'disclosureVersion',e.disclosure_version,
      'ownerDevice',e.owner_device,'conversationBootstrap',
        case when lifecycle.request is not null and lifecycle.room_id is null then true end,
      'handoffUntil',case when e.handoff_until is null then null
        else floor(extract(epoch from e.handoff_until)*1000) end)) item
    from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      left join atum.matrix_agents m on m.principal=e.agent and m.owner=e.owner
      left join atum_private.cloud_owner_reader_bindings b on b.enrollment=e.id
      left join atum.principal_identities oi on oi.principal=e.owner and oi.issuer=m.issuer
      left join atum_private.mobile_agent_lifecycle_requests lifecycle on lifecycle.enrollment=e.id
    where e.controller=p_controller and (p_after is null or e.change_id>p_after)
      and (e.state<>'revoked' or e.updated_at>clock_timestamp()-interval '24 hours')
    order by e.change_id limit 100
  ) rows;
  return jsonb_build_object('assignments',result,
    'cursor','c'||coalesce((result->-1->>'changeId')::bigint,p_after,0),'pollAfterMs',5000);
end $$;

revoke all on function atum.mobile_agent_lifecycle_capability(uuid),
  atum.mobile_agent_lifecycle_begin(uuid,jsonb),
  atum.mobile_agent_lifecycle_resume(uuid,uuid),
  atum.mobile_agent_lifecycle_bind_agent(uuid,uuid,uuid),
  atum.mobile_agent_lifecycle_bind_enrollment(uuid,uuid,uuid),
  atum.mobile_agent_lifecycle_snapshot(uuid,uuid),
  atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)
  from public,anon,authenticated;
grant execute on function atum.mobile_agent_lifecycle_capability(uuid),
  atum.mobile_agent_lifecycle_begin(uuid,jsonb),
  atum.mobile_agent_lifecycle_resume(uuid,uuid),
  atum.mobile_agent_lifecycle_bind_agent(uuid,uuid,uuid),
  atum.mobile_agent_lifecycle_bind_enrollment(uuid,uuid,uuid),
  atum.mobile_agent_lifecycle_snapshot(uuid,uuid),
  atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)
  to service_role;
revoke all on function atum.cloud_controller_assignments(uuid,text,bigint)
  from public,anon,authenticated;
grant execute on function atum.cloud_controller_assignments(uuid,text,bigint) to service_role;

commit;
