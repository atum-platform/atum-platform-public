-- Service-owned Company devices. No personal enrollment, token storage, model
-- grants or money movement.0171 is allocated to the independent Store pets slice.
begin;

create table atum_private.company_service_hosting (
  company uuid primary key references atum_private.company_workspaces(principal),
  enabled boolean not null default false,
  revision bigint not null default 1 check(revision>0)
);
create table atum_private.company_service_devices (
  company uuid not null,
  role text not null,
  principal uuid not null unique references atum.principals(id),
  executor uuid not null unique default gen_random_uuid(),
  device text not null unique default 'ATUM_COMPANY_'||gen_random_uuid()::text,
  state text not null default 'creating' check(state in ('creating','rotating','active','revoking','revoked')),
  operation uuid,
  action text check(action in ('create','rotate')),
  session_attempted boolean not null default false,
  session_id text unique check(session_id ~ '^[A-Za-z0-9]{1,255}$'),
  expires_at timestamptz,
  store_generation bigint not null default 1 check(store_generation between 1 and 9007199254740991),
  trust text not null default 'pending' check(trust in ('pending','active','recovery_needed')),
  -- This is monotonic: an identity that has ever been trusted cannot be reset
  -- through the unpublished-create recovery path.
  identity_published boolean not null default false,
  unknown_create_reset_at timestamptz,
  unknown_create_reset_operation uuid,
  lease_holder uuid,
  lease_token uuid,
  lease_generation bigint not null default 0 check(lease_generation between 0 and 9007199254740991),
  lease_acquired timestamptz,
  lease_expires timestamptz,
  primary key(company,role),
  foreign key(company,role) references atum_private.company_room_services(company,role),
  check((operation is null)=(action is null)),
  check(state not in ('rotating','active') or session_id is not null),
  check((lease_token is null)=(lease_holder is null)),
  check((lease_token is null)=(lease_acquired is null)),
  check((lease_token is null)=(lease_expires is null)),
  check((unknown_create_reset_at is null)=(unknown_create_reset_operation is null))
);
create table atum_private.company_service_custody (
  company uuid not null,
  role text not null,
  generation bigint not null check(generation between 1 and 9007199254740991),
  sealed text not null check(length(sealed) between 64 and 8192 and sealed ~ '^[A-Za-z0-9_-]+$'),
  primary key(company,role),
  foreign key(company,role) references atum_private.company_service_devices(company,role)
);
alter table atum_private.company_service_hosting enable row level security;
alter table atum_private.company_service_devices enable row level security;
alter table atum_private.company_service_custody enable row level security;
revoke all on atum_private.company_service_hosting,atum_private.company_service_devices,
  atum_private.company_service_custody from public,anon,authenticated,service_role,ledger_service;

-- Explicit operated hosting consent; there is no human or controller HTTP setter.
create function atum.company_service_hosting_set(p_company uuid,p_enabled boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.company_service_hosting;
begin
  if p_enabled is null then raise exception 'matrix_invalid'; end if;
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  perform 1 from atum.principals where id=p_company and kind='organization' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  insert into atum_private.company_service_hosting(company,enabled) values(p_company,p_enabled)
    on conflict(company) do update set enabled=excluded.enabled,
      revision=atum_private.company_service_hosting.revision+1 returning * into h;
  if not p_enabled then
    update atum_private.company_service_devices set lease_holder=null,lease_token=null,
      lease_acquired=null,lease_expires=null where company=p_company;
  end if;
  return jsonb_build_object('schemaVersion',1,'companyId',p_company,'enabled',h.enabled,'revision',h.revision);
end $$;

create function atum_private.company_service_projection(p_device atum_private.company_service_devices)
returns jsonb language sql set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('schemaVersion',1,'executorId',p_device.executor,'companyId',p_device.company,
    'role',p_device.role,'servicePrincipal',p_device.principal,'issuer',s.issuer,'masUser',s.mas_user,
    'userId',s.matrix_user,'deviceId',p_device.device,'state',p_device.state,'sessionId',p_device.session_id,
    'storeGeneration',p_device.store_generation,'trust',p_device.trust,
    'custodyGeneration',coalesce(k.generation,0))
    from atum_private.company_room_services s left join atum_private.company_service_custody k
      on k.company=s.company and k.role=s.role where s.company=p_device.company and s.role=p_device.role
$$;

create function atum.company_service_assignments(p_controller uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.company_room_services; d atum_private.company_service_devices; v jsonb:='[]';
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  for s in select r.* from atum_private.company_room_services r
    join atum_private.company_service_hosting h on h.company=r.company and h.enabled
    join atum.principals c on c.id=r.company and c.kind='organization' and c.state='active'
    join atum.principals a on a.id=r.principal and a.kind='agent' and a.state='active'
    where r.controller=p_controller order by r.company,r.role
  loop
    perform 1 from atum_private.company_workspaces where principal=s.company for update;
    -- Re-read authority after waiting; the initial candidate snapshot is not a grant.
    perform 1 from atum.principals where id in (s.company,s.principal) and state='active' order by id for share;
    if not exists(select 1 from atum_private.company_service_hosting where company=s.company and enabled)
      or (select count(*) from atum.principals where
        (id=s.company and kind='organization' or id=s.principal and kind='agent') and state='active')<>2
      or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then continue; end if;
    if jsonb_array_length(v)>=100 then raise exception 'matrix_denied'; end if;
    insert into atum_private.company_service_devices(company,role,principal) values(s.company,s.role,s.principal) on conflict do nothing;
    select * into d from atum_private.company_service_devices where company=s.company and role=s.role for update;
    if d.principal<>s.principal then raise exception 'matrix_denied'; end if;
    v:=v||jsonb_build_array(atum_private.company_service_projection(d));
  end loop;
  return jsonb_build_object('schemaVersion',1,'services',v);
end $$;

create function atum.company_service_projects(p_controller uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_services jsonb; v_projects jsonb;
begin
  -- Reuses the same ordered workspace locks and current hosting/identity check.
  v_services:=atum.company_service_assignments(p_controller,p_credential_digest);
  select coalesce(jsonb_agg(jsonb_build_object('companyId',p.company,'projectId',p.id) order by p.company,p.id),'[]'::jsonb)
    into v_projects from atum_private.company_projects p where p.company in
      (select (e->>'companyId')::uuid from jsonb_array_elements(v_services->'services') e group by e->>'companyId'
        having count(distinct e->>'role')=2);
  if jsonb_array_length(v_projects)>100 then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('schemaVersion',1,'projects',v_projects);
end $$;

create function atum.company_service_controller(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.company_service_devices; s atum_private.company_room_services;
  k atum_private.company_service_custody; op text; keys text[]; v_now timestamptz;
  v_holder uuid; v_term uuid; v_expiry timestamptz; v_cleanup boolean;
begin
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or octet_length(p_input::text)>16384
    or jsonb_typeof(p_input->'operation') is distinct from 'string' then raise exception 'matrix_invalid'; end if;
  op:=p_input->>'operation';
  keys:=case op when 'plan' then array['operation']
    when 'lease-acquire' then array['operation','holderId']
    when 'lease-renew' then array['operation','holderId','leaseToken']
    when 'lease-release' then array['operation','holderId','leaseToken']
    when 'session-begin' then array['operation','holderId','leaseToken','action']
    when 'session-finish' then array['operation','holderId','leaseToken','operationId','sessionId','expiresAt']
    when 'session-abandon' then array['operation','operationId','sessionId','expiresAt']
    when 'session-revoked' then array['operation','sessionId']
    when 'custody-get' then array['operation','holderId','leaseToken']
    when 'custody-put' then array['operation','holderId','leaseToken','expectedGeneration','sealed']
    when 'trust' then array['operation','holderId','leaseToken','storeGeneration','state'] end;
  if keys is null or not p_input ?& keys or (select count(*) from jsonb_object_keys(p_input))<>cardinality(keys)
    then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.company_service_devices where executor=p_executor;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum_private.company_workspaces where principal=d.company for update;
  select * into d from atum_private.company_service_devices where executor=p_executor for update;
  v_now:=clock_timestamp();
  select * into s from atum_private.company_room_services where company=d.company and role=d.role;
  if s.controller is distinct from p_controller or s.principal is distinct from d.principal then raise exception 'matrix_denied'; end if;
  v_cleanup:=op in ('session-abandon','session-revoked','lease-release');
  if not v_cleanup then
    perform 1 from atum.principals where id in (d.company,d.principal) and state='active' order by id for share;
    if (select count(*) from atum.principals where (id=d.company and kind='organization' or id=d.principal and kind='agent') and state='active')<>2
      or not exists(select 1 from atum_private.company_service_hosting where company=d.company and enabled)
      or d.state in ('revoking','revoked') then raise exception 'matrix_denied'; end if;
  end if;
  if p_input ? 'holderId' then
    if jsonb_typeof(p_input->'holderId') is distinct from 'string' or p_input->>'holderId' !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
      then raise exception 'matrix_invalid'; end if;
    v_holder:=(p_input->>'holderId')::uuid;
  end if;
  if p_input ? 'leaseToken' then
    if jsonb_typeof(p_input->'leaseToken') is distinct from 'string' or p_input->>'leaseToken' !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
      then raise exception 'matrix_invalid'; end if;
    v_term:=(p_input->>'leaseToken')::uuid;
  end if;
  if op='lease-acquire' then
    if d.lease_expires>v_now then return jsonb_build_object('held',false); end if;
    update atum_private.company_service_devices set lease_holder=v_holder,lease_token=gen_random_uuid(),
      lease_generation=lease_generation+1,lease_acquired=v_now,lease_expires=v_now+interval '90 seconds'
      where executor=p_executor returning * into d;
  elsif op='lease-release' then
    update atum_private.company_service_devices set lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
      where executor=p_executor and lease_holder=v_holder and lease_token=v_term;
    return jsonb_build_object('held',false);
  elsif op<>'plan' and not v_cleanup then
    if d.lease_holder is distinct from v_holder or d.lease_token is distinct from v_term or d.lease_expires<=v_now
      or d.lease_expires is null then raise exception 'matrix_denied'; end if;
  end if;
  if op='lease-renew' then
    update atum_private.company_service_devices set lease_expires=v_now+interval '90 seconds' where executor=p_executor returning * into d;
  end if;
  if op in ('lease-acquire','lease-renew') then
    return jsonb_build_object('held',true,'executorId',d.executor,'holderId',d.lease_holder,'leaseToken',d.lease_token,
      'leaseGeneration',d.lease_generation,'acquiredAt',floor(extract(epoch from d.lease_acquired)*1000),
      'expiresAt',floor(extract(epoch from d.lease_expires)*1000));
  end if;
  if op in ('session-begin','session-finish','session-abandon') and p_input ? 'operationId' then
    if jsonb_typeof(p_input->'operationId') is distinct from 'string' or p_input->>'operationId' is distinct from d.operation::text
      then raise exception 'matrix_denied'; end if;
  end if;
  if op in ('session-finish','session-abandon','session-revoked') then
    if jsonb_typeof(p_input->'sessionId') is distinct from 'string' or p_input->>'sessionId' !~ '^[A-Za-z0-9]{1,255}$'
      then raise exception 'matrix_invalid'; end if;
    if op='session-finish' or (op='session-abandon' and p_input->'expiresAt'<>'null'::jsonb) then
      if jsonb_typeof(p_input->'expiresAt') is distinct from 'string' then raise exception 'matrix_invalid'; end if;
      begin v_expiry:=(p_input->>'expiresAt')::timestamptz;
      exception when others then raise exception 'matrix_invalid'; end;
    end if;
  end if;
  if op='session-begin' then
    if jsonb_typeof(p_input->'action') is distinct from 'string' or p_input->>'action' not in ('create','rotate') then raise exception 'matrix_invalid'; end if;
    if d.operation is not null then raise exception 'matrix_request_conflict' using errcode='PT409'; end if;
    if p_input->>'action'='create' then
      if d.state<>'creating' or d.session_attempted or d.session_id is not null then raise exception 'matrix_denied'; end if;
    elsif d.state<>'active' or d.session_id is null then raise exception 'matrix_denied'; end if;
    update atum_private.company_service_devices set operation=gen_random_uuid(),action=p_input->>'action',session_attempted=true,
      state=case when p_input->>'action'='create' then 'creating' else 'rotating' end where executor=p_executor returning * into d;
    return atum_private.company_service_projection(d)||jsonb_build_object('operationId',d.operation,'action',d.action);
  elsif op='session-finish' then
    if d.operation is null or d.state not in ('creating','rotating') or v_expiry<=v_now or v_expiry>v_now+interval '1 hour 5 seconds'
      or (d.action='rotate' and d.session_id is distinct from p_input->>'sessionId') then raise exception 'matrix_denied'; end if;
    update atum_private.company_service_devices set session_id=p_input->>'sessionId',expires_at=v_expiry,
      state='active',operation=null,action=null where executor=p_executor;
    return 'true'::jsonb;
  elsif op='session-abandon' then
    if d.operation is null or (d.session_id is not null and d.session_id is distinct from p_input->>'sessionId')
      then raise exception 'matrix_denied'; end if;
    update atum_private.company_service_devices set session_id=p_input->>'sessionId',expires_at=coalesce(v_expiry,expires_at),
      state='revoking',trust='recovery_needed',lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
      where executor=p_executor returning * into d;
  elsif op='session-revoked' then
    if d.state<>'revoking' or d.session_id is distinct from p_input->>'sessionId' then raise exception 'matrix_denied'; end if;
    update atum_private.company_service_devices set state='revoked',operation=null,action=null,
      lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null where executor=p_executor returning * into d;
  elsif op in ('custody-get','custody-put') then
    select * into k from atum_private.company_service_custody where company=d.company and role=d.role for update;
    if op='custody-put' then
      if jsonb_typeof(p_input->'sealed') is distinct from 'string' or length(p_input->>'sealed') not between 64 and 8192
        or p_input->>'sealed' !~ '^[A-Za-z0-9_-]+$' or jsonb_typeof(p_input->'expectedGeneration') is distinct from 'number'
        then raise exception 'matrix_invalid'; end if;
      if k.sealed is not null and p_input->>'sealed'=k.sealed then
        return jsonb_build_object('schemaVersion',1,'executorId',d.executor,'generation',k.generation,'sealed',k.sealed);
      end if;
      -- A published recovery identity is write-once. Replacing its envelope is
      -- an operator migration, never an ordinary controller CAS.
      if k.sealed is not null or p_input->'expectedGeneration' is distinct from to_jsonb(coalesce(k.generation,0)) then
        raise exception 'matrix_request_conflict' using errcode='PT409';
      end if;
      insert into atum_private.company_service_custody(company,role,generation,sealed)
        values(d.company,d.role,coalesce(k.generation,0)+1,p_input->>'sealed') on conflict(company,role) do update
          set generation=excluded.generation,sealed=excluded.sealed returning * into k;
    end if;
    return jsonb_build_object('schemaVersion',1,'executorId',d.executor,'generation',coalesce(k.generation,0),'sealed',k.sealed);
  elsif op='trust' then
    if jsonb_typeof(p_input->'state') is distinct from 'string' or p_input->>'state' not in ('active','recovery_needed')
      or p_input->'storeGeneration' is distinct from to_jsonb(d.store_generation) then raise exception 'matrix_invalid'; end if;
    if p_input->>'state'='active' and (d.state<>'active' or d.expires_at<=v_now or d.expires_at is null
      or not exists(select 1 from atum_private.company_service_custody where company=d.company and role=d.role))
      then raise exception 'matrix_denied'; end if;
    update atum_private.company_service_devices set trust=p_input->>'state',
      identity_published=identity_published or p_input->>'state'='active'
      where executor=p_executor returning * into d;
  end if;
  return atum_private.company_service_projection(d);
end $$;

-- Explicit operator recovery. The caller records confirmation only after MAS
-- has revoked this exact known session. An unknown create can be reset only by
-- a separate, attested operator operation after the provider proves there is no
-- session for the exact pending device/operation.
create function atum.company_service_device_revoke(p_company uuid,p_role text,p_device text,p_session text,p_confirmed boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.company_service_devices;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  select * into d from atum_private.company_service_devices where company=p_company and role=p_role for update;
  if not found or p_confirmed is null or d.device is distinct from p_device
    or d.session_id is null or d.session_id is distinct from p_session then raise exception 'matrix_denied'; end if;
  if not p_confirmed then
    if d.state not in ('active','rotating','revoking') then raise exception 'matrix_denied'; end if;
    update atum_private.company_service_devices set state='revoking',trust='recovery_needed',
      lease_holder=null,lease_token=null,lease_acquired=null,lease_expires=null
      where company=p_company and role=p_role returning * into d;
  else
    if d.state<>'revoking' then raise exception 'matrix_denied'; end if;
    update atum_private.company_service_devices set state='revoked',operation=null,action=null
      where company=p_company and role=p_role returning * into d;
  end if;
  return atum_private.company_service_projection(d);
end $$;

create function atum.company_service_device_replace(p_company uuid,p_role text,p_device text,p_store_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.company_service_devices;
begin
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  select * into d from atum_private.company_service_devices where company=p_company and role=p_role for update;
  if not found or d.device is distinct from p_device or d.store_generation is distinct from p_store_generation
    or d.state<>'revoked' or d.session_id is null
    -- An initial session can be revoked before custody publication. That device
    -- is replaceable; a published identity may never lose its custody envelope.
    or (d.identity_published and not exists(select 1 from atum_private.company_service_custody
      where company=p_company and role=p_role))
    then raise exception 'matrix_denied'; end if;
  -- Keep the service principal, runtime and recovery identity. A fresh device
  -- restores the existing key; it does not manufacture a new company identity.
  update atum_private.company_service_devices set device='ATUM_COMPANY_'||gen_random_uuid()::text,
    store_generation=store_generation+1,state='creating',trust='pending',session_attempted=false,
    session_id=null,expires_at=null,operation=null,action=null,lease_holder=null,lease_token=null,
    lease_acquired=null,lease_expires=null where company=p_company and role=p_role returning * into d;
  return atum_private.company_service_projection(d);
end $$;

create function atum.company_service_device_reset_unpublished_create(
  p_company uuid,p_role text,p_device text,p_store_generation bigint,p_operation uuid,p_provider_absent boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.company_service_devices;
begin
  -- `p_provider_absent=true` is the operator's durable acknowledgement of an
  -- external MAS investigation: no session exists for this exact pending
  -- device/operation. SQL has no MAS credential and must never infer this from
  -- a timeout or retry it automatically.
  perform 1 from atum_private.company_workspaces where principal=p_company for update;
  select * into d from atum_private.company_service_devices where company=p_company and role=p_role for update;
  if not found or p_provider_absent is not true or p_operation is null
    or d.device is distinct from p_device or d.store_generation is distinct from p_store_generation
    or d.state<>'creating' or d.action<>'create' or d.operation is distinct from p_operation
    or not d.session_attempted or d.session_id is not null or d.expires_at is not null
    or d.trust<>'pending' or d.identity_published
    or exists(select 1 from atum_private.company_service_custody where company=p_company and role=p_role)
    then raise exception 'matrix_denied'; end if;
  -- Replacing both the Matrix device identifier and store generation fences a
  -- late result for the abandoned external POST. The old operation remains in
  -- a private audit field; the new creating record may issue exactly one fresh
  -- create only after this explicit recovery.
  update atum_private.company_service_devices set device='ATUM_COMPANY_'||gen_random_uuid()::text,
    store_generation=store_generation+1,state='creating',trust='pending',session_attempted=false,
    session_id=null,expires_at=null,operation=null,action=null,lease_holder=null,lease_token=null,
    lease_acquired=null,lease_expires=null,unknown_create_reset_at=clock_timestamp(),
    unknown_create_reset_operation=d.operation
    where company=p_company and role=p_role returning * into d;
  return atum_private.company_service_projection(d);
end $$;

revoke all on function atum.company_service_hosting_set(uuid,boolean),
  atum_private.company_service_projection(atum_private.company_service_devices),
  atum.company_service_assignments(uuid,text),atum.company_service_controller(uuid,text,uuid,jsonb),
  atum.company_service_projects(uuid,text),
  atum.company_service_device_revoke(uuid,text,text,text,boolean),atum.company_service_device_replace(uuid,text,text,bigint),
  atum.company_service_device_reset_unpublished_create(uuid,text,text,bigint,uuid,boolean)
  from public,anon,authenticated,service_role,ledger_service;
grant execute on function atum.company_service_hosting_set(uuid,boolean),
  atum.company_service_assignments(uuid,text),atum.company_service_controller(uuid,text,uuid,jsonb),
  atum.company_service_projects(uuid,text),
  atum.company_service_device_revoke(uuid,text,text,text,boolean),atum.company_service_device_replace(uuid,text,text,bigint),
  atum.company_service_device_reset_unpublished_create(uuid,text,text,bigint,uuid,boolean)
  to service_role;
commit;
