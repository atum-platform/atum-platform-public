-- Additive standard Matrix SAS comparison receipts. No Matrix key or trust bit
-- is accepted here: successful comparison still requires the two SDK MACs.
begin;
create table atum_private.cloud_reader_verifications (
  enrollment uuid not null references atum_private.cloud_enrollments(id) on delete restrict,
  flow_id text not null check (flow_id ~ '^[!-~]{1,255}$'),
  executor uuid not null references atum.matrix_executors(id) on delete restrict,
  session_id text not null,
  owner_device text not null,
  reader_device text not null,
  disclosure_version integer not null,
  handoff_until timestamptz not null,
  decimal jsonb not null,
  owner_decimal jsonb,
  state text not null check (state in ('pending','confirmed','cancelled','expired')),
  expires_at timestamptz not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key(enrollment,flow_id)
);
create unique index cloud_reader_one_pending on atum_private.cloud_reader_verifications(executor) where state='pending';
alter table atum_private.cloud_reader_verifications enable row level security;
revoke all on atum_private.cloud_reader_verifications from public,anon,authenticated,service_role,ledger_service;

create function atum_private.cloud_reader_verification_input(p_input jsonb,p_owner boolean) returns void
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or jsonb_typeof(p_input->'flowId') is distinct from 'string' or coalesce(p_input->>'flowId','') !~ '^[!-~]{1,255}$'
    or (select count(*) from jsonb_object_keys(p_input)) <> (case when p_owner then 3 else 2 end)
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('flowId','decimal') and (not p_owner or k<>'ownerDevice'))
    or (p_owner and (jsonb_typeof(p_input->'ownerDevice') is distinct from 'string' or coalesce(p_input->>'ownerDevice','') !~ '^[!-~]{1,255}$'))
    or jsonb_typeof(p_input->'decimal') is distinct from 'array'
  then raise exception 'matrix_invalid'; end if;
  if jsonb_array_length(p_input->'decimal')<>3 or exists(select 1 from jsonb_array_elements(p_input->'decimal') n
    where jsonb_typeof(n)<>'number' or n::text !~ '^[0-9]+$' or length(n::text)>4)
  then raise exception 'matrix_invalid'; end if;
  if exists(select 1 from jsonb_array_elements(p_input->'decimal') n where n::text::integer not between 1000 and 9191)
  then raise exception 'matrix_invalid'; end if;
end $$;

create function atum_private.cloud_reader_verification_current(p_owner uuid,p_enrollment uuid)
returns atum_private.cloud_enrollments
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; b atum_private.cloud_owner_reader_bindings;
begin
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where id=p_enrollment and owner=p_owner for share;
  if not found or e.kind<>'owner_reader' or e.agent is not null or e.state not in ('awaiting_trust','active')
    or e.owner_device is null or e.handoff_until is null or e.handoff_until<=clock_timestamp()
    or coalesce(atum.cloud_entitlement(p_owner)->>'effective','none')='none'
    or not atum_private.cloud_consent_current(p_owner,'owner_reader',e.disclosure_version)
  then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for share;
  select * into b from atum_private.cloud_owner_reader_bindings where enrollment=e.id;
  if x.id is null or x.kind<>'owner_reader' or x.agent is not null or x.state<>'active' or x.session_id is null
    or x.expires_at is null or x.expires_at<=clock_timestamp() or x.device<>'ATUM_COMPANION_'||e.executor::text
    or b.enrollment is null or not exists(select 1 from atum.principal_identities i where i.principal=e.owner and i.issuer=b.issuer and i.subject=b.subject)
  then raise exception 'matrix_denied'; end if;
  update atum_private.cloud_reader_verifications v set state='expired' where v.enrollment=e.id and v.state='pending'
    and (v.expires_at<=clock_timestamp() or v.session_id<>x.session_id or v.owner_device<>e.owner_device
      or v.reader_device<>x.device or v.disclosure_version<>e.disclosure_version or v.handoff_until<>e.handoff_until);
  return e;
end $$;

create function atum_private.cloud_reader_verification_json(p_value atum_private.cloud_reader_verifications,p_owner boolean) returns jsonb
language sql stable set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('verification',case when p_value.enrollment is null then null else
    jsonb_build_object('flowId',p_value.flow_id,'expiresAt',floor(extract(epoch from p_value.expires_at)*1000),'state',p_value.state)
    || case when p_owner then jsonb_build_object('ownerDevice',p_value.owner_device,'deviceId',p_value.reader_device,'decimal',p_value.decimal) else '{}'::jsonb end end);
$$;

create function atum.cloud_controller_reader_verification(p_controller uuid,p_executor uuid,p_credential_digest text,p_input jsonb default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; v atum_private.cloud_reader_verifications;
  entitlement jsonb; entitlement_end timestamptz;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller;
  if not found then raise exception 'matrix_denied'; end if;
  e:=atum_private.cloud_reader_verification_current(e.owner,e.id);
  select * into x from atum.matrix_executors where id=e.executor;
  if p_input is null then
    select * into v from atum_private.cloud_reader_verifications where enrollment=e.id and session_id=x.session_id
      and owner_device=e.owner_device and reader_device=x.device and disclosure_version=e.disclosure_version and handoff_until=e.handoff_until order by created_at desc,flow_id limit 1;
    return atum_private.cloud_reader_verification_json(v,false);
  end if;
  perform atum_private.cloud_reader_verification_input(p_input,false);
  select * into v from atum_private.cloud_reader_verifications where enrollment=e.id and flow_id=p_input->>'flowId' for update;
  if found then
    if v.decimal<>p_input->'decimal' or v.session_id<>x.session_id or v.owner_device<>e.owner_device or v.reader_device<>x.device
      or v.disclosure_version<>e.disclosure_version or v.handoff_until<>e.handoff_until then raise exception 'matrix_conflict'; end if;
    return atum_private.cloud_reader_verification_json(v,false);
  end if;
  if exists(select 1 from atum_private.cloud_reader_verifications where executor=x.id and state='pending') then raise exception 'matrix_pending'; end if;
  entitlement:=atum.cloud_entitlement(e.owner);
  if entitlement->>'effective'='trial' then
    select ends_at into entitlement_end from atum.cloud_trials where owner=e.owner and state='active' order by offer_version desc limit 1;
  elsif entitlement->>'effective'='paid' then entitlement_end:=to_timestamp((entitlement->>'paidThrough')::bigint/1000.0); end if;
  insert into atum_private.cloud_reader_verifications(enrollment,flow_id,executor,session_id,owner_device,reader_device,disclosure_version,handoff_until,decimal,state,expires_at)
    values(e.id,p_input->>'flowId',x.id,x.session_id,e.owner_device,x.device,e.disclosure_version,e.handoff_until,p_input->'decimal','pending',
      least(clock_timestamp()+interval '120 seconds',e.handoff_until,x.expires_at,entitlement_end)) returning * into v;
  return atum_private.cloud_reader_verification_json(v,false);
end $$;

create function atum.cloud_owner_reader_verification(p_owner uuid,p_enrollment uuid,p_input jsonb default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; v atum_private.cloud_reader_verifications;
begin
  e:=atum_private.cloud_reader_verification_current(p_owner,p_enrollment);
  select * into x from atum.matrix_executors where id=e.executor;
  if p_input is null then
    select * into v from atum_private.cloud_reader_verifications where enrollment=e.id and session_id=x.session_id
      and owner_device=e.owner_device and reader_device=x.device and disclosure_version=e.disclosure_version and handoff_until=e.handoff_until order by created_at desc,flow_id limit 1;
    return atum_private.cloud_reader_verification_json(v,true);
  end if;
  perform atum_private.cloud_reader_verification_input(p_input,true);
  if p_input->>'ownerDevice'<>e.owner_device then raise exception 'matrix_denied'; end if;
  select * into v from atum_private.cloud_reader_verifications where enrollment=e.id and flow_id=p_input->>'flowId' for update;
  if not found or v.session_id<>x.session_id or v.owner_device<>e.owner_device or v.reader_device<>x.device
    or v.disclosure_version<>e.disclosure_version or v.handoff_until<>e.handoff_until or v.state='expired' or v.expires_at<=clock_timestamp() then raise exception 'matrix_denied'; end if;
  if v.state<>'pending' then
    if v.owner_decimal is distinct from p_input->'decimal' then raise exception 'matrix_conflict'; end if;
  else
    update atum_private.cloud_reader_verifications set owner_decimal=p_input->'decimal',
      state=case when decimal=p_input->'decimal' then 'confirmed' else 'cancelled' end
      where enrollment=e.id and flow_id=v.flow_id returning * into v;
  end if;
  return atum_private.cloud_reader_verification_json(v,true);
end $$;
revoke all on function atum_private.cloud_reader_verification_input(jsonb,boolean),atum_private.cloud_reader_verification_current(uuid,uuid),atum_private.cloud_reader_verification_json(atum_private.cloud_reader_verifications,boolean) from public,anon,authenticated,service_role,ledger_service;
revoke all on function atum.cloud_controller_reader_verification(uuid,uuid,text,jsonb),atum.cloud_owner_reader_verification(uuid,uuid,jsonb) from public,anon,authenticated;
grant execute on function atum.cloud_controller_reader_verification(uuid,uuid,text,jsonb),atum.cloud_owner_reader_verification(uuid,uuid,jsonb) to service_role;
commit;
