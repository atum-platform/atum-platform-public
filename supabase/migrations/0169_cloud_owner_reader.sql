-- Owner-reader authority. A reader is an owner-scoped Matrix device only; it has
-- no agent principal and cannot enter any lease, invocation, identity or file path.
begin;

create table atum_private.cloud_owner_reader_bindings (
  enrollment uuid primary key references atum_private.cloud_enrollments(id) on delete restrict,
  issuer text not null check (length(issuer) between 1 and 2048),
  subject text not null check (length(subject) between 1 and 1024)
);
create table atum_private.cloud_owner_reader_requests (
  owner uuid not null references atum.principals(id) on delete restrict,
  request_id uuid not null,
  request_hash text not null check (request_hash ~ '^[a-f0-9]{64}$'),
  issuer text not null check (length(issuer) between 1 and 2048),
  enrollment uuid not null references atum_private.cloud_enrollments(id) on delete restrict,
  primary key (owner,request_id)
);
alter table atum_private.cloud_owner_reader_bindings enable row level security;
alter table atum_private.cloud_owner_reader_requests enable row level security;
revoke all on atum_private.cloud_owner_reader_bindings,atum_private.cloud_owner_reader_requests from public,anon,authenticated,service_role;

-- Native composition supplies only the introspected issuer. The subject is looked
-- up from the owner's principal identity in this transaction, never copied from JSON.
create function atum.cloud_owner_reader_enrollment_create(p_owner uuid,p_issuer text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_request uuid; v_hash text; v_device text; v_version integer; v_controller uuid; v_executor uuid:=gen_random_uuid();
  v_subject text; e atum_private.cloud_enrollments; access jsonb; receipt atum_private.cloud_owner_reader_requests;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'kind'<>'owner_reader'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F-]{36}$'
    or coalesce(p_input->>'ownerDevice','') !~ '^[!-~]{1,255}$'
    or coalesce(p_input->>'disclosureVersion','') !~ '^[1-9][0-9]*$'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','kind','ownerDevice','disclosureVersion'))
  then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid; v_hash:=encode(extensions.digest(p_input::text,'sha256'),'hex');
  v_device:=p_input->>'ownerDevice'; v_version:=(p_input->>'disclosureVersion')::integer;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into receipt from atum_private.cloud_owner_reader_requests where owner=p_owner and request_id=v_request for update;
  if found then
    if receipt.request_hash<>v_hash or receipt.issuer<>p_issuer then raise exception 'matrix_conflict'; end if;
    select * into e from atum_private.cloud_enrollments where id=receipt.enrollment for share;
    if not found or e.owner<>p_owner or e.kind<>'owner_reader' then raise exception 'matrix_denied'; end if;
    return jsonb_build_object('enrollment',atum_private.cloud_enrollment_json(e));
  end if;
  select subject into v_subject from atum.principal_identities where principal=p_owner and issuer=p_issuer for share;
  if v_subject is null then raise exception 'matrix_denied'; end if;
  if exists(select 1 from atum_private.cloud_enrollments where owner=p_owner and request_id=v_request) then
    raise exception 'matrix_conflict';
  end if;
  select * into e from atum_private.cloud_enrollments where owner=p_owner and kind='owner_reader' and state not in ('revoking','revoked') for update;
  if found then
    insert into atum_private.cloud_owner_reader_requests(owner,request_id,request_hash,issuer,enrollment)
      values(p_owner,v_request,v_hash,p_issuer,e.id);
    return jsonb_build_object('enrollment',atum_private.cloud_enrollment_json(e));
  end if;
  access:=atum.cloud_entitlement(p_owner);
  if coalesce(access->>'effective','none')='none' then raise exception 'matrix_denied' using detail='entitlement_required'; end if;
  if not exists(select 1 from atum_private.cloud_disclosures d where d.kind='owner_reader' and d.active and d.version=v_version)
  then raise exception 'matrix_denied' using detail='consent_required'; end if;
  select c.id into v_controller from atum_private.cloud_controllers c where c.active and c.retired_at is null
    and (select count(*) from atum_private.cloud_enrollments x where x.controller=c.id and x.state not in ('revoking','revoked')) < c.capacity
    order by c.created_at,c.id limit 1 for share skip locked;
  if v_controller is null or not pg_try_advisory_xact_lock(hashtextextended('cloud-controller-capacity:'||v_controller::text,0))
  then raise exception 'matrix_capacity' using detail='capacity_unavailable'; end if;
  if (select count(*) from atum_private.cloud_enrollments x where x.controller=v_controller and x.state not in ('revoking','revoked'))
      >= (select capacity from atum_private.cloud_controllers where id=v_controller)
  then raise exception 'matrix_capacity' using detail='capacity_unavailable'; end if;
  perform atum_private.matrix_owner_bound(p_owner,'create');
  insert into atum.matrix_executors(id,owner,agent,kind,device,operation_id,state)
    values(v_executor,p_owner,null,'owner_reader','ATUM_COMPANION_'||v_executor,gen_random_uuid(),'creating');
  insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,owner_device,state)
    values(p_owner,null,'owner_reader',v_executor,v_controller,v_request,v_hash,v_version,v_device,'provisioning') returning * into e;
  insert into atum_private.cloud_owner_reader_bindings(enrollment,issuer,subject) values(e.id,p_issuer,v_subject);
  insert into atum_private.cloud_owner_reader_requests(owner,request_id,request_hash,issuer,enrollment) values(p_owner,v_request,v_hash,p_issuer,e.id);
  insert into atum_private.cloud_consent_epochs(owner,kind,disclosure_version) values(p_owner,'owner_reader',v_version)
    on conflict(owner,kind) do update set disclosure_version=excluded.disclosure_version,
      epoch=atum_private.cloud_consent_epochs.epoch+case when atum_private.cloud_consent_epochs.disclosure_version<>excluded.disclosure_version then 1 else 0 end,
      accepted_at=clock_timestamp();
  return jsonb_build_object('enrollment',atum_private.cloud_enrollment_json(e));
end $$;

create or replace function atum.cloud_controller_mas_binding(p_controller uuid,p_executor uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; a atum.matrix_agents; b atum_private.cloud_owner_reader_bindings; oi atum.principal_identities;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found or e.state in ('revoking','revoked') then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for share;
  if x.id is null then raise exception 'matrix_denied'; end if;
  if e.kind='owner_reader' then
    select * into b from atum_private.cloud_owner_reader_bindings where enrollment=e.id;
    select * into oi from atum.principal_identities where principal=e.owner and issuer=b.issuer and subject=b.subject for share;
    if b.enrollment is null or oi.principal is null then raise exception 'matrix_denied'; end if;
    return jsonb_build_object('kind','owner_reader','issuer',b.issuer,'masUser',b.subject,'ownerMasUser',b.subject,
      'ownerPrincipal',e.owner,'agentPrincipal',null,'deviceId',x.device);
  end if;
  select * into a from atum.matrix_agents where owner=e.owner and principal=e.agent and app_id is null for share;
  select * into oi from atum.principal_identities where principal=e.owner and issuer=a.issuer for share;
  if a.principal is null or oi.principal is null then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('kind','cloud','issuer',a.issuer,'masUser',a.mas_user,'ownerMasUser',oi.subject,
    'ownerPrincipal',e.owner,'agentPrincipal',a.principal,'userId',a.matrix_user,'deviceId',x.device);
end $$;

create or replace function atum.cloud_controller_assignments(p_controller uuid,p_credential_digest text,p_after bigint default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_after is not null and p_after<0 then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(item order by change_id),'[]'::jsonb) into result from (
    select e.change_id,jsonb_strip_nulls(jsonb_build_object('changeId',e.change_id,'executorId',e.executor,'enrollmentId',e.id,
      'kind',e.kind,'ownerPrincipal',e.owner,'_ownerIssuer',coalesce(b.issuer,m.issuer),'_ownerMasUser',coalesce(b.subject,oi.subject),
      'agentPrincipal',e.agent,'agentUserId',m.matrix_user,'deviceId',x.device,'enrollmentState',e.state,'trust',e.trust,
      'disclosureVersion',e.disclosure_version,'ownerDevice',e.owner_device,
      'handoffUntil',case when e.handoff_until is null then null else floor(extract(epoch from e.handoff_until)*1000) end)) item
    from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      left join atum.matrix_agents m on m.principal=e.agent and m.owner=e.owner
      left join atum_private.cloud_owner_reader_bindings b on b.enrollment=e.id
      left join atum.principal_identities oi on oi.principal=e.owner and oi.issuer=m.issuer
    where e.controller=p_controller and (p_after is null or e.change_id>p_after)
      and (e.state<>'revoked' or e.updated_at>clock_timestamp()-interval '24 hours')
    order by e.change_id limit 100
  ) rows;
  return jsonb_build_object('assignments',result,'cursor','c'||coalesce((result->-1->>'changeId')::bigint,p_after,0),'pollAfterMs',5000);
end $$;

create or replace function atum.cloud_controller_session_begin(p_controller uuid,p_executor uuid,p_credential_digest text,p_operation text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; b atum_private.cloud_owner_reader_bindings; access jsonb; op uuid:=gen_random_uuid();
begin
  if p_operation not in ('create','rotate') or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found then raise exception 'matrix_denied'; end if;
  if e.kind='cloud' then return atum_private.cloud_controller_session_begin_cloud(p_controller,p_executor,p_credential_digest,p_operation); end if;
  if e.state not in ('provisioning','awaiting_trust','active') or (p_operation='rotate' and e.state<>'active') then raise exception 'matrix_denied'; end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,'owner_reader',e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for update;
  select * into b from atum_private.cloud_owner_reader_bindings where enrollment=e.id;
  if x.id is null or b.enrollment is null then raise exception 'matrix_denied'; end if;
  if p_operation='create' then
    update atum_private.cloud_enrollments set session_attempted_at=clock_timestamp(),updated_at=clock_timestamp()
      where id=e.id and session_attempted_at is null and state='provisioning';
    if not found then raise exception 'matrix_pending'; end if;
    return jsonb_build_object('kind','owner_reader','action','create','operationId',x.operation_id,'deviceId',x.device,'masUser',b.subject,'issuer',b.issuer);
  end if;
  if x.state<>'active' or x.session_id is null then raise exception 'matrix_pending'; end if;
  perform atum_private.matrix_owner_bound(e.owner,'rotate');
  update atum.matrix_executors set state='rotating',operation_id=op,updated_at=clock_timestamp() where id=x.id;
  return jsonb_build_object('kind','owner_reader','action','rotate','operationId',op,'sessionId',x.session_id,'deviceId',x.device,'masUser',b.subject,'issuer',b.issuer);
end $$;

-- Preserve the old cloud body under a private name before replacing its public symbol.
-- (A SQL wrapper above calls this installed compatibility copy.)
create or replace function atum_private.cloud_controller_session_begin_cloud(p_controller uuid,p_executor uuid,p_credential_digest text,p_operation text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; b jsonb; access jsonb;
begin
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state not in ('provisioning','awaiting_trust','active') then raise exception 'matrix_denied'; end if;
  access:=atum.cloud_entitlement(e.owner); if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if p_operation='create' then
    update atum_private.cloud_enrollments set session_attempted_at=clock_timestamp(),updated_at=clock_timestamp() where id=e.id and session_attempted_at is null and state='provisioning';
    if not found then raise exception 'matrix_pending'; end if;
    select jsonb_build_object('kind','cloud','action','create','operationId',x.operation_id,'sessionId',x.session_id,'deviceId',x.device,'agentPrincipal',m.principal,'masUser',m.mas_user,'userId',m.matrix_user,'issuer',m.issuer) into b from atum.matrix_executors x join atum.matrix_agents m on m.owner=x.owner and m.principal=x.agent where x.id=e.executor and x.owner=e.owner and x.state='creating' for share;
    if b is null then raise exception 'matrix_pending'; end if; return b;
  end if;
  b:=atum_private.matrix_executor_begin(e.owner,e.executor,'enroll',null,null,e.agent); if b->>'action'<>'rotate' then raise exception 'matrix_denied'; end if;
  return b || jsonb_build_object('kind','cloud');
end $$;

create or replace function atum.cloud_controller_session_finish(p_controller uuid,p_executor uuid,p_credential_digest text,p_operation uuid,p_session text,p_expires timestamptz) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; access jsonb;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9]+$' or length(p_session)>255 or p_expires is null or p_expires<=clock_timestamp() or p_expires>clock_timestamp()+interval '3605 seconds'
    or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found then raise exception 'matrix_denied'; end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' then raise exception 'matrix_denied' using detail=coalesce(access->>'reason','entitlement_required'); end if;
  if not atum_private.cloud_consent_current(e.owner,e.kind,e.disclosure_version) then raise exception 'matrix_denied' using detail='consent_required'; end if;
  if e.kind='cloud' then
    if atum.matrix_executor_finish(e.owner,e.executor,p_operation,p_session,p_expires) then
      update atum_private.cloud_enrollments set state='awaiting_trust',updated_at=clock_timestamp() where id=e.id and state='provisioning';
      return true;
    end if;
    return false;
  end if;
  if p_expires>clock_timestamp()+interval '3600 seconds' then raise exception 'matrix_invalid'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for update;
  if not found or e.session_attempted_at is null or x.operation_id<>p_operation or x.state='revoked' then raise exception 'matrix_denied'; end if;
  if (x.state='creating' and e.state<>'provisioning') or (x.state='rotating' and e.state<>'active') or x.state not in ('creating','rotating') then raise exception 'matrix_denied'; end if;
  if x.session_id is not null and x.session_id<>p_session then raise exception 'matrix_conflict'; end if;
  if x.state in ('creating','rotating') then update atum.matrix_executors set state='active',session_id=p_session,expires_at=p_expires,updated_at=clock_timestamp() where id=x.id; end if;
  -- A rotation refreshes the durable session but must never demote an active reader.
  if e.state='provisioning' then update atum_private.cloud_enrollments set state='awaiting_trust',updated_at=clock_timestamp() where id=e.id; end if;
  return true;
end $$;

create or replace function atum.cloud_controller_session_abandon(p_controller uuid,p_executor uuid,p_credential_digest text,p_operation uuid,p_session text,p_expires timestamptz) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments;
begin
  if p_session is null or length(p_session)>255 or p_session !~ '^[A-Za-z0-9]+$' or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found then raise exception 'matrix_denied'; end if;
  update atum.matrix_executors set session_id=coalesce(session_id,p_session),state='revoking',updated_at=clock_timestamp()
    where id=e.executor and owner=e.owner and operation_id=p_operation;
  if not found then raise exception 'matrix_denied'; end if;
  update atum_private.cloud_enrollments set state='revoking',updated_at=clock_timestamp() where id=e.id;
  if e.kind='cloud' then update atum_private.cloud_model_grants set stopped_at=clock_timestamp() where enrollment=e.id and stopped_at is null; end if;
  return true;
end $$;

create or replace function atum.cloud_enrollment_trust(p_controller uuid,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; access jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'report' not in ('trusted','recovery_needed')
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('report','crossSigned','backupReadable'))
    or jsonb_typeof(p_input->'crossSigned')<>'boolean' or jsonb_typeof(p_input->'backupReadable')<>'boolean'
    or (p_input->>'report'='trusted' and (p_input->>'crossSigned'<>'true' or p_input->>'backupReadable'<>'true'))
  then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.state in ('revoking','revoked') then raise exception 'matrix_denied'; end if;
  if e.kind='owner_reader' then
    select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for share;
    access:=atum.cloud_entitlement(e.owner);
    if e.state not in ('awaiting_trust','active') or x.id is null or x.state<>'active' or x.expires_at is null or x.expires_at<=clock_timestamp()
      or access->>'effective'='none' or not atum_private.cloud_consent_current(e.owner,'owner_reader',e.disclosure_version)
    then raise exception 'matrix_denied'; end if;
  end if;
  if p_input->>'report'='trusted' then
    if e.kind='cloud' and (e.handoff_until is null or e.handoff_until<clock_timestamp()) then raise exception 'matrix_denied' using detail='handoff_expired'; end if;
    update atum_private.cloud_enrollments set state='active',trust='trusted',updated_at=clock_timestamp() where id=e.id returning * into e;
  else update atum_private.cloud_enrollments set state='awaiting_trust',trust='recovery_needed',updated_at=clock_timestamp() where id=e.id returning * into e; end if;
  return jsonb_build_object('enrollmentId',e.id,'executorId',e.executor,'state',e.state,'trust',e.trust);
end $$;

create function atum.cloud_owner_reader_authorization(p_controller uuid,p_executor uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; b atum_private.cloud_owner_reader_bindings; access jsonb; until_at timestamptz; trial_until timestamptz;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller)) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found or e.kind<>'owner_reader' or e.state in ('revoking','revoked') then raise exception 'matrix_denied'; end if;
  access:=atum.cloud_entitlement(e.owner);
  if access->>'effective'='none' or not atum_private.cloud_consent_current(e.owner,'owner_reader',e.disclosure_version) then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for share;
  select * into b from atum_private.cloud_owner_reader_bindings where enrollment=e.id;
  if not found or x.id is null or x.kind<>'owner_reader' or x.agent is not null or x.device<>'ATUM_COMPANION_'||e.executor::text
    or x.state<>'active' or x.expires_at is null or x.expires_at<=clock_timestamp() or b.enrollment is null
    or not exists(select 1 from atum.principal_identities oi where oi.principal=e.owner and oi.issuer=b.issuer and oi.subject=b.subject)
  then raise exception 'matrix_denied'; end if;
  -- cloud_entitlement omits the trial end and projects paidThrough as epoch
  -- milliseconds. Bind to its canonical trial row or convert the paid value.
  if access->>'effective'='trial' then
    select ends_at into trial_until from atum.cloud_trials where owner=e.owner and state='active' order by offer_version desc limit 1;
  elsif access->>'effective'='paid' then
    trial_until:=to_timestamp((access->>'paidThrough')::bigint/1000.0);
  end if;
  until_at:=least(x.expires_at,coalesce(trial_until,x.expires_at),clock_timestamp()+interval '5 seconds');
  return jsonb_build_object('executorId',e.executor,'deviceId',x.device,'readAllowed',e.state='active' and e.trust='trusted',
    'validUntil',floor(extract(epoch from until_at)*1000));
end $$;

revoke all on function atum.cloud_owner_reader_enrollment_create(uuid,text,jsonb),atum.cloud_controller_assignments(uuid,text,bigint),atum.cloud_controller_mas_binding(uuid,uuid,text),atum.cloud_controller_session_begin(uuid,uuid,text,text),atum.cloud_controller_session_finish(uuid,uuid,text,uuid,text,timestamptz),atum.cloud_controller_session_abandon(uuid,uuid,text,uuid,text,timestamptz),atum.cloud_enrollment_trust(uuid,uuid,jsonb),atum.cloud_owner_reader_authorization(uuid,uuid,text),atum_private.cloud_controller_session_begin_cloud(uuid,uuid,text,text) from public,anon,authenticated;
grant execute on function atum.cloud_owner_reader_enrollment_create(uuid,text,jsonb),atum.cloud_controller_assignments(uuid,text,bigint),atum.cloud_controller_mas_binding(uuid,uuid,text),atum.cloud_controller_session_begin(uuid,uuid,text,text),atum.cloud_controller_session_finish(uuid,uuid,text,uuid,text,timestamptz),atum.cloud_controller_session_abandon(uuid,uuid,text,uuid,text,timestamptz),atum.cloud_enrollment_trust(uuid,uuid,jsonb),atum.cloud_owner_reader_authorization(uuid,uuid,text) to service_role;
commit;
