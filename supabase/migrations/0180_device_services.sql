-- The device-service registry and the controller signing keys (S1 build plan §3.3; contract
-- spec/device-service/v1). Reserved as 0176 in C0, renumbered 0180 (see 0179's header).
--
-- A Mac's device service enrolls with two P-256 Secure Enclave keys: `identity` signs Hello,
-- receipts and origin assertions; `approval` (user presence) signs enrollment, rotation,
-- approvals and standing grants. The owner's native route verifies the double (enrollment)
-- or triple (rotation) ES256 signatures in route code, then calls this registry, which
-- enforces everything a signature cannot: the epoch chain, the previous approval key of a
-- rotation, revocation, one active service per Matrix device, one active owner per key and
-- that every pinned controller key exists. The controller keys are Ed25519 and public.
-- No private key, token or credential is stored here.
-- Rollback: supabase/rollbacks/0180_device_services.down.sql.
begin;

-- Unpadded base64url, the encoding every S1 contract uses for keys and digests.
create function atum_private.b64u(p bytea) returns text
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select translate(encode(p,'base64'),E'+/=\n','-_')
$$;
-- A key ID: b64u(sha256(SPKI DER)).
create function atum_private.key_id(p_spki bytea) returns text
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select atum_private.b64u(extensions.digest(p_spki,'sha256'))
$$;
-- A P-256 public key as SPKI DER: the fixed 26-byte prefix, then an uncompressed point.
create function atum_private.p256_spki(p_text text) returns bytea
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare v bytea;
begin
  if p_text is null or p_text !~ '^[A-Za-z0-9_-]{122}$' then return null; end if;
  v:=decode(translate(p_text,'-_','+/')||'==','base64');
  if octet_length(v)<>91 or substr(v,1,27)<>'\x3059301306072a8648ce3d020106082a8648ce3d03010703420004'::bytea then return null; end if;
  return v;
end $$;

create table atum_private.device_services (
  device_service_id uuid primary key,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  display_name text not null check (char_length(display_name) between 1 and 64 and display_name !~ '[\x00-\x1F\x7F]'),
  platform text not null default 'macos' check (platform='macos'),
  os_version text not null check (os_version ~ '^[0-9]+(\.[0-9]+)*$' and length(os_version)<=32),
  identity_key_spki bytea not null check (octet_length(identity_key_spki)=91),
  identity_key_id text not null check (identity_key_id=atum_private.key_id(identity_key_spki)),
  approval_key_spki bytea not null check (octet_length(approval_key_spki)=91),
  approval_key_id text not null check (approval_key_id=atum_private.key_id(approval_key_spki)),
  matrix_user_id text not null check (matrix_user_id ~ '^@[!-9;-~]+:[!-~]+$' and length(matrix_user_id)<=1024),
  matrix_device_id text not null check (matrix_device_id ~ '^[!-~]{1,255}$'),
  matrix_fingerprint text not null check (matrix_fingerprint ~ '^[A-Za-z0-9+/]{43}$'),
  enrollment_epoch integer not null check (enrollment_epoch >= 1),
  scopes text[] not null check (cardinality(scopes) between 1 and 4 and scopes <@ array['terminal','files','computer','send_file']),
  pinned_controller_keys text[] not null check (cardinality(pinned_controller_keys) between 1 and 8),
  state text not null check (state in ('active','revoked')),
  revoke_seq bigint not null default 0 check (revoke_seq >= 0),
  created_at timestamptz not null default clock_timestamp(),
  rotated_at timestamptz,
  revoked_at timestamptz,
  check ((state='revoked')=(revoked_at is not null))
);
create unique index device_services_owner_device on atum_private.device_services(owner_principal,matrix_device_id) where state='active';
create unique index device_services_identity_key on atum_private.device_services(identity_key_id) where state='active';
create unique index device_services_approval_key on atum_private.device_services(approval_key_id) where state='active';
create index device_services_owner on atum_private.device_services(owner_principal,created_at);

-- The rotation chain: each rotation names the approval key that authorized it.
create table atum_private.device_service_rotations (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  enrollment_epoch integer not null check (enrollment_epoch >= 2),
  previous_approval_key_id text not null check (previous_approval_key_id ~ '^[A-Za-z0-9_-]{43}$'),
  approval_key_id text not null check (approval_key_id ~ '^[A-Za-z0-9_-]{43}$'),
  identity_key_id text not null check (identity_key_id ~ '^[A-Za-z0-9_-]{43}$'),
  matrix_device_id text not null,
  rotated_at timestamptz not null,
  primary key (device_service_id,enrollment_epoch)
);

-- The controller's Ed25519 signing keys. The operator adds a row with the controller's public
-- key (the private half stays in the controller's 0600 custody file); S1 rotates manually.
create table atum_private.cloud_controller_signing_keys (
  key_id text primary key check (key_id=atum_private.key_id(public_key)),
  controller uuid not null references atum_private.cloud_controllers(id) on delete restrict,
  public_key bytea not null unique check (octet_length(public_key)=44 and substr(public_key,1,12)='\x302a300506032b6570032100'::bytea),
  state text not null check (state in ('active','retired')),
  created_at timestamptz not null default clock_timestamp(),
  retired_at timestamptz,
  check ((state='retired')=(retired_at is not null))
);

alter table atum_private.device_services enable row level security;
alter table atum_private.device_service_rotations enable row level security;
alter table atum_private.cloud_controller_signing_keys enable row level security;
revoke all on atum_private.device_services,atum_private.device_service_rotations,atum_private.cloud_controller_signing_keys
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.device_service_json(d atum_private.device_services) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('deviceServiceId',d.device_service_id,'displayName',d.display_name,'platform',d.platform,
    'identityKeyId',d.identity_key_id,'approvalKeyId',d.approval_key_id,
    'matrix',jsonb_build_object('deviceId',d.matrix_device_id,'fingerprint',d.matrix_fingerprint),
    'enrollmentEpoch',d.enrollment_epoch,'scopes',to_jsonb(d.scopes),'pinnedControllerKeys',to_jsonb(d.pinned_controller_keys),
    'state',d.state,'revokeSeq',d.revoke_seq,'createdAt',floor(extract(epoch from d.created_at)*1000),
    'rotatedAt',case when d.rotated_at is null then null else floor(extract(epoch from d.rotated_at)*1000) end,
    'revokedAt',case when d.revoked_at is null then null else floor(extract(epoch from d.revoked_at)*1000) end)
$$;
create function atum_private.device_service_controller_json(d atum_private.device_services) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('deviceServiceId',d.device_service_id,'displayName',d.display_name,
    'identityKey',atum_private.b64u(d.identity_key_spki),'identityKeyId',d.identity_key_id,'approvalKeyId',d.approval_key_id,
    'matrixDeviceId',d.matrix_device_id,'matrixFingerprint',d.matrix_fingerprint,'enrollmentEpoch',d.enrollment_epoch,
    'scopes',to_jsonb(d.scopes),'pinnedControllerKeys',to_jsonb(d.pinned_controller_keys),'state',d.state,'revokeSeq',d.revoke_seq)
$$;

-- What a rotation is verified against: the caller's own stored row, or null.
create function atum.device_service_registration(p_owner uuid,p_device_service uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services;
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=p_device_service and owner_principal=p_owner;
  if not found then return null; end if;
  return jsonb_build_object('deviceServiceId',d.device_service_id,'enrollmentEpoch',d.enrollment_epoch,
    'identityKeyId',d.identity_key_id,'approvalKeyId',d.approval_key_id,'approvalKey',atum_private.b64u(d.approval_key_spki),
    'matrixDeviceId',d.matrix_device_id,'state',d.state);
end $$;

-- Enrollment and rotation. The route has verified the ES256 signatures over
-- utf8("atum.device-service.v1\0EnrollDevice\0"||canonicalJson(body)) and passes whether the
-- previous approval signature verified against the stored approval key it read; this
-- function re-reads that key under the owner's lock (a compare-and-swap on the epoch and
-- the previous approval key ID), so a concurrent rotation cannot be overtaken.
-- Refusals raise with the contract's reason in DETAIL; 409s use SQLSTATE PT409.
create function atum.device_service_enroll(p_owner uuid,p_body jsonb,p_previous_verified boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services; v_id uuid; v_identity bytea; v_approval bytea; v_epoch integer; v_scopes text[]; v_keys text[];
  v_now timestamptz:=clock_timestamp(); v_matrix jsonb:=p_body->'matrix';
begin
  -- Shapes first, in separate steps: a missing field is never a NULL that slips past an IF.
  if p_body is null or jsonb_typeof(p_body) is distinct from 'object' or jsonb_typeof(v_matrix) is distinct from 'object'
    or p_previous_verified is null then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if exists(select 1 from jsonb_object_keys(p_body) k where k not in ('deviceServiceId','displayName','platform','osVersion','identityKey',
      'approvalKey','matrix','enrollmentEpoch','scopes','controllerKeys','issuedAt','previousApprovalKid'))
    or exists(select 1 from jsonb_object_keys(v_matrix) k where k not in ('userId','deviceId','fingerprint'))
    or coalesce(p_body->>'deviceServiceId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or p_body->>'platform' is distinct from 'macos' or jsonb_typeof(p_body->'enrollmentEpoch') is distinct from 'number'
    or jsonb_typeof(p_body->'scopes') is distinct from 'array' or jsonb_typeof(p_body->'controllerKeys') is distinct from 'array'
    or jsonb_typeof(p_body->'issuedAt') is distinct from 'number'
    or (p_body ? 'previousApprovalKid' and coalesce(p_body->>'previousApprovalKid','') !~ '^[A-Za-z0-9_-]{43}$')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_id:=(p_body->>'deviceServiceId')::uuid;
  v_identity:=atum_private.p256_spki(p_body->>'identityKey'); v_approval:=atum_private.p256_spki(p_body->>'approvalKey');
  v_epoch:=case when (p_body->>'enrollmentEpoch') ~ '^[1-9][0-9]{0,8}$' then (p_body->>'enrollmentEpoch')::integer end;
  select array_agg(value order by ordinality) into v_scopes from jsonb_array_elements_text(p_body->'scopes') with ordinality;
  select array_agg(value order by ordinality) into v_keys from jsonb_array_elements_text(p_body->'controllerKeys') with ordinality;
  if v_identity is null or v_approval is null or v_epoch is null or v_identity=v_approval or v_scopes is null or v_keys is null
    or cardinality(v_scopes) not between 1 and 4 or not v_scopes <@ array['terminal','files','computer','send_file']
    or (select count(distinct s) from unnest(v_scopes) s)<>cardinality(v_scopes)
    or cardinality(v_keys) not between 1 and 8 or (select count(distinct k) from unnest(v_keys) k)<>cardinality(v_keys)
    or exists(select 1 from unnest(v_keys) k where k !~ '^[A-Za-z0-9_-]{43}$')
    or coalesce(p_body->>'displayName','')='' or char_length(p_body->>'displayName')>64 or p_body->>'displayName' ~ '[\x00-\x1F\x7F]'
    or coalesce(p_body->>'osVersion','') !~ '^[0-9]+(\.[0-9]+)*$' or length(p_body->>'osVersion')>32
    or coalesce(v_matrix->>'userId','') !~ '^@[!-9;-~]+:[!-~]+$' or length(v_matrix->>'userId')>1024
    or coalesce(v_matrix->>'deviceId','') !~ '^[!-~]{1,255}$' or coalesce(v_matrix->>'fingerprint','') !~ '^[A-Za-z0-9+/]{43}$'
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  -- One owner's registry changes serially; the advisory lock precedes every row lock.
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  if exists(select 1 from unnest(v_keys) k where not exists(select 1 from atum_private.cloud_controller_signing_keys c
      where c.key_id=k and c.state='active')) then raise exception 'matrix_invalid' using detail='unknown_controller_key'; end if;
  select * into d from atum_private.device_services where device_service_id=v_id for update;
  if found and d.owner_principal<>p_owner then raise exception 'matrix_conflict' using errcode='PT409',detail='enrollment_conflict'; end if;
  if found and d.state='revoked' then raise exception 'matrix_denied' using detail='revoked'; end if;
  if found and d.enrollment_epoch=v_epoch and d.identity_key_id=atum_private.key_id(v_identity)
      and d.approval_key_id=atum_private.key_id(v_approval) and d.matrix_device_id=v_matrix->>'deviceId' then
    -- A repeat of the request that made this row (a lost response): the same answer.
    return jsonb_build_object('outcome',case when v_epoch=1 then 'enrolled' else 'rotated' end,'record',atum_private.device_service_json(d));
  end if;
  if not found then
    if v_epoch<>1 or p_body ? 'previousApprovalKid' then raise exception 'matrix_denied' using detail='rotation_unauthorized'; end if;
  elsif v_epoch<>d.enrollment_epoch+1 or p_body->>'previousApprovalKid' is distinct from d.approval_key_id or not p_previous_verified then
    raise exception 'matrix_denied' using detail='rotation_unauthorized';
  end if;
  if exists(select 1 from atum_private.device_services o where o.state='active' and o.device_service_id<>v_id
      and o.owner_principal=p_owner and o.matrix_device_id=v_matrix->>'deviceId') then
    raise exception 'matrix_conflict' using errcode='PT409',detail='enrollment_conflict';
  end if;
  if exists(select 1 from atum_private.device_services o where o.state='active' and o.device_service_id<>v_id
      and (o.identity_key_id in (atum_private.key_id(v_identity),atum_private.key_id(v_approval))
        or o.approval_key_id in (atum_private.key_id(v_identity),atum_private.key_id(v_approval)))) then
    raise exception 'matrix_conflict' using errcode='PT409',detail='key_conflict';
  end if;
  if d.device_service_id is null then
    insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,
      approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
      values(v_id,p_owner,p_body->>'displayName',p_body->>'osVersion',v_identity,atum_private.key_id(v_identity),v_approval,atum_private.key_id(v_approval),
        v_matrix->>'userId',v_matrix->>'deviceId',v_matrix->>'fingerprint',1,v_scopes,v_keys,'active',v_now) returning * into d;
    return jsonb_build_object('outcome','enrolled','record',atum_private.device_service_json(d));
  end if;
  insert into atum_private.device_service_rotations(device_service_id,enrollment_epoch,previous_approval_key_id,approval_key_id,identity_key_id,matrix_device_id,rotated_at)
    values(v_id,v_epoch,d.approval_key_id,atum_private.key_id(v_approval),atum_private.key_id(v_identity),v_matrix->>'deviceId',v_now);
  update atum_private.device_services set display_name=p_body->>'displayName',os_version=p_body->>'osVersion',
    identity_key_spki=v_identity,identity_key_id=atum_private.key_id(v_identity),approval_key_spki=v_approval,approval_key_id=atum_private.key_id(v_approval),
    matrix_user_id=v_matrix->>'userId',matrix_device_id=v_matrix->>'deviceId',matrix_fingerprint=v_matrix->>'fingerprint',
    enrollment_epoch=v_epoch,scopes=v_scopes,pinned_controller_keys=v_keys,rotated_at=v_now
    where device_service_id=v_id returning * into d;
  return jsonb_build_object('outcome','rotated','record',atum_private.device_service_json(d));
end $$;

create function atum.device_services_list(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('deviceServices',coalesce((select jsonb_agg(atum_private.device_service_json(d) order by d.created_at desc,d.device_service_id)
    from (select * from atum_private.device_services where owner_principal=p_owner order by created_at desc,device_service_id limit 64) d),'[]'::jsonb));
end $$;

-- Revocation is final for this ID and moves revoke_seq, so a delayed older revoke on the
-- device can never undo a newer one. Repeating it returns the revoked record.
create function atum.device_service_revoke(p_owner uuid,p_device_service uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare d atum_private.device_services;
begin
  perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into d from atum_private.device_services where device_service_id=p_device_service and owner_principal=p_owner for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if d.state='active' then
    update atum_private.device_services set state='revoked',revoked_at=clock_timestamp(),revoke_seq=revoke_seq+1
      where device_service_id=d.device_service_id returning * into d;
  end if;
  return atum_private.device_service_json(d);
end $$;

-- Public: every device pins these before trusting a controller frame.
create function atum.cloud_controller_keys() returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('keys',coalesce((select jsonb_agg(jsonb_build_object('kid',k.key_id,'alg','Ed25519',
      'publicKey',atum_private.b64u(k.public_key),'state',k.state,'createdAt',floor(extract(epoch from k.created_at)*1000))
      order by k.state,k.created_at desc,k.key_id)
    from (select * from atum_private.cloud_controller_signing_keys order by state,created_at desc,key_id limit 8) k),'[]'::jsonb))
$$;

-- Controller resource `devices`, operation `list`: the active device services of the owner of
-- the calling controller's executor. The owner and agent come from the enrollment.
create function atum.cloud_controller_devices(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'operation' is distinct from 'list'
    or p_input->>'executorId' is distinct from p_executor::text
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('executorId','operation'))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  return jsonb_build_object('deviceServices',coalesce((select jsonb_agg(atum_private.device_service_controller_json(d) order by d.created_at,d.device_service_id)
    from (select * from atum_private.device_services where owner_principal=e.owner and state='active' order by created_at,device_service_id limit 64) d),'[]'::jsonb));
end $$;

revoke all on function atum_private.b64u(bytea),atum_private.key_id(bytea),atum_private.p256_spki(text),
  atum_private.device_service_json(atum_private.device_services),atum_private.device_service_controller_json(atum_private.device_services)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.device_service_registration(uuid,uuid),atum.device_service_enroll(uuid,jsonb,boolean),
  atum.device_services_list(uuid),atum.device_service_revoke(uuid,uuid),atum.cloud_controller_keys(),
  atum.cloud_controller_devices(uuid,text,uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.device_service_registration(uuid,uuid),atum.device_service_enroll(uuid,jsonb,boolean),
  atum.device_services_list(uuid),atum.device_service_revoke(uuid,uuid),atum.cloud_controller_keys(),
  atum.cloud_controller_devices(uuid,text,uuid,jsonb) to service_role;
commit;
