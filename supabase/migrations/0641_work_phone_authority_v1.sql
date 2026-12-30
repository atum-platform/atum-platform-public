-- RD-7 Mobile Work v1 — Platform Waves P-0 + P-1: Work Phone Authority.
-- Frozen contracts: spec/work-phone/v1 (atum.work-phone/1), spec/work-route/v1.7,
-- spec/mobile-native-api/v1.6.
--
-- Standing Rule #1 (client-trust invariant): owner_principal, state, epochs, revoke_seq,
-- key IDs, classification, basis, generation, and all timestamps are written strictly
-- server-side by SECURITY DEFINER RPCs. All atum_private.* tables have RLS enabled with
-- empty grants to public, anon, authenticated, service_role, ledger_service,
-- atum_drive_ingress, and atum_ratelimit_preparer.
--
-- Rollback: supabase/rollbacks/0641_work_phone_authority_v1.down.sql.
begin;
set local lock_timeout = '5s';

-- ── 1. Tables (atum_private.*, RLS enabled, zero client/service table grants) ─

-- Registered iPhones per owner (max 8 active per owner).
create table atum_private.work_phones (
  phone_id uuid primary key,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  display_name text not null check (
    char_length(display_name) between 1 and 64
    and display_name !~ U&'[\0001-\001F\007F-\009F]'
  ),
  identity_key_spki bytea not null check (
    octet_length(identity_key_spki) = 91
    and substr(identity_key_spki, 1, 27) = '\x3059301306072a8648ce3d020106082a8648ce3d03010703420004'::bytea
  ),
  identity_key_id text not null check (identity_key_id = atum_private.key_id(identity_key_spki)),
  approval_key_spki bytea not null check (
    octet_length(approval_key_spki) = 91
    and substr(approval_key_spki, 1, 27) = '\x3059301306072a8648ce3d020106082a8648ce3d03010703420004'::bytea
  ),
  approval_key_id text not null check (approval_key_id = atum_private.key_id(approval_key_spki)),
  epoch integer not null check (epoch >= 1),
  state text not null check (state in ('active', 'revoked')),
  revoke_seq bigint not null default 0 check (revoke_seq >= 0),
  created_at timestamptz not null default clock_timestamp(),
  rotated_at timestamptz,
  revoked_at timestamptz,
  check (identity_key_id <> approval_key_id),
  check ((state = 'revoked') = (revoked_at is not null))
);
create unique index work_phones_identity_key_active
  on atum_private.work_phones(identity_key_id) where state = 'active';
create unique index work_phones_approval_key_active
  on atum_private.work_phones(approval_key_id) where state = 'active';
create index work_phones_owner
  on atum_private.work_phones(owner_principal, created_at, phone_id);

-- Signed host statements published by a Mac's Desktop main process (15 min max lifetime).
create table atum_private.work_phone_hosts (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete cascade,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  enrollment_epoch integer not null check (enrollment_epoch >= 1),
  route_epoch integer not null check (route_epoch >= 1),
  environment_id uuid not null,
  environment_key_pem text not null check (
    length(environment_key_pem) between 64 and 4096
    and environment_key_pem ~ E'^-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=\n]+\n-----END PUBLIC KEY-----$'
  ),
  endpoint text not null check (
    length(endpoint) between 10 and 270
    and endpoint ~ '^https://[a-z0-9][a-z0-9.-]{0,251}[a-z0-9](:[0-9]{1,5})?$'
  ),
  statement jsonb not null check (jsonb_typeof(statement) = 'object'),
  signature text not null check (signature ~ '^[A-Za-z0-9_-]{86}$'),
  environment_signature text not null check (
    length(environment_signature) between 1 and 1024
    and environment_signature ~ '^[A-Za-z0-9_-]+$'
  ),
  issued_at_ms bigint not null check (issued_at_ms between 0 and 9007199254740991),
  expires_at_ms bigint not null check (
    expires_at_ms between 1 and 9007199254740991
    and expires_at_ms > issued_at_ms
    and (expires_at_ms - issued_at_ms) <= 900000
  ),
  recorded_at timestamptz not null default clock_timestamp()
);
create index work_phone_hosts_owner
  on atum_private.work_phone_hosts(owner_principal, device_service_id);

-- Server-owned monotonic classification generation counter per (owner, Mac).
-- Tracks last_environment_key_id across work_phone_host_clear so a subsequent
-- work_phone_host_set with a rotated environment key always purges stale classifications.
create table atum_private.work_phone_classification_generations (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  generation bigint not null default 0 check (generation between 0 and 9007199254740991),
  last_environment_key_id text check (last_environment_key_id is null or last_environment_key_id ~ '^[0-9a-f]{64}$'),
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner_principal, device_service_id)
);

-- Server-owned C1 organization designation: Macs designated as company hosts.
-- Personal-only v1 has no owner setter; Phase 2 populates this table under organization authority.
create table atum_private.work_phone_company_hosts (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete cascade,
  company_principal uuid not null references atum.principals(id) on delete restrict,
  designated_at timestamptz not null default clock_timestamp()
);

-- Server-owned C3 organization claims: projects claimed by a company on a Mac environment.
-- Personal-only v1 has no owner setter; Phase 2 populates this table under organization authority.
create table atum_private.work_phone_company_claims (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  environment_id uuid not null,
  project_id text not null check (length(project_id) between 1 and 256 and project_id ~ '^[A-Za-z0-9:._-]+$'),
  company_principal uuid not null references atum.principals(id) on delete restrict,
  claimed_at timestamptz not null default clock_timestamp(),
  primary key (device_service_id, environment_id, project_id)
);

-- Per-project classification authority (§4, Decision D-1):
-- Precedence C1 (company_host -> restricted) > C2 (managed_mac -> restricted)
-- > C3 (company_claim -> company) > C4 (owner_attested -> personal).
create table atum_private.work_project_classifications (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete cascade,
  environment_id uuid not null,
  project_id text not null check (length(project_id) between 1 and 256 and project_id ~ '^[A-Za-z0-9:._-]+$'),
  workspace_digest text not null check (workspace_digest ~ '^[0-9a-f]{64}$'),
  environment_key_id text check (environment_key_id is null or environment_key_id ~ '^[0-9a-f]{64}$'),
  classification text not null check (classification in ('personal', 'company', 'restricted')),
  basis text not null check (basis in ('company_host', 'managed_mac', 'company_claim', 'owner_attested')),
  generation bigint not null check (generation between 1 and 9007199254740991),
  attested_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner_principal, device_service_id, environment_id, project_id),
  check (
    (classification = 'restricted' and basis in ('company_host', 'managed_mac'))
    or (classification = 'company' and basis = 'company_claim')
    or (classification = 'personal' and basis = 'owner_attested' and attested_at is not null)
  )
);
create index work_project_classifications_device
  on atum_private.work_project_classifications(device_service_id, environment_id, project_id);

alter table atum_private.work_phones enable row level security;
alter table atum_private.work_phone_hosts enable row level security;
alter table atum_private.work_phone_classification_generations enable row level security;
alter table atum_private.work_phone_company_hosts enable row level security;
alter table atum_private.work_phone_company_claims enable row level security;
alter table atum_private.work_project_classifications enable row level security;

revoke all on
  atum_private.work_phones,
  atum_private.work_phone_hosts,
  atum_private.work_phone_classification_generations,
  atum_private.work_phone_company_hosts,
  atum_private.work_phone_company_claims,
  atum_private.work_project_classifications
from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress, atum_ratelimit_preparer;

-- ── 2. Internal helpers & lifecycle triggers (atum_private.*) ────────────────

create function atum_private.work_phone_iso_utc(p_ts timestamptz) returns text
language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select to_char(p_ts at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
$$;

create function atum_private.work_phone_uuid_ok(p_text text) returns boolean
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select p_text is not null
    and p_text ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
$$;

create function atum_private.work_phone_env_key_id(p_pem text) returns text
language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select encode(extensions.digest(convert_to(p_pem, 'UTF8'), 'sha256'), 'hex')
$$;

-- Lock a Mac's device_services row under the 0548:16-29 pattern, serializing statement
-- and classification writes with device revocation and epoch rotation.
create function atum_private.work_phone_lock_device(p_owner uuid, p_device_service uuid)
returns atum_private.device_services
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
begin
  if p_owner is null or p_device_service is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'matrix_denied' using detail = 'capability_off';
  end if;
  select * into d from atum_private.device_services
  where device_service_id = p_device_service and owner_principal = p_owner
  for update;
  if not found then
    raise exception 'matrix_not_found' using detail = 'host_unknown';
  end if;
  return d;
end $$;

create function atum_private.work_phone_bump_classification_gen(p_owner uuid, p_device_service uuid)
returns bigint
language plpgsql security invoker set search_path = pg_catalog, pg_temp as $$
declare
  v_gen bigint;
begin
  insert into atum_private.work_phone_classification_generations (owner_principal, device_service_id, generation, updated_at)
  values (p_owner, p_device_service, 1, clock_timestamp())
  on conflict (owner_principal, device_service_id) do update set
    generation = atum_private.work_phone_classification_generations.generation + 1,
    updated_at = clock_timestamp()
  returning generation into v_gen;
  return v_gen;
end $$;

create function atum_private.work_project_classification_json(r atum_private.work_project_classifications)
returns jsonb
language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'deviceServiceId', r.device_service_id,
    'environmentId', r.environment_id,
    'projectId', r.project_id,
    'workspaceDigest', r.workspace_digest,
    'classification', r.classification,
    'basis', r.basis,
    'generation', r.generation,
    'attestedAt', case when r.attested_at is null then null else atum_private.work_phone_iso_utc(r.attested_at) end,
    'updatedAt', atum_private.work_phone_iso_utc(r.updated_at)
  )
$$;

-- Trigger 1 (0548:60-70 pattern): delete host statements and project classifications
-- whenever a Mac is revoked or its enrollment_epoch changes.
create function atum_private.work_phone_device_cleanup() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.work_phone_hosts where device_service_id = new.device_service_id;
  delete from atum_private.work_project_classifications where device_service_id = new.device_service_id;
  update atum_private.work_phone_classification_generations
    set generation = generation + 1,
        last_environment_key_id = null,
        updated_at = clock_timestamp()
  where device_service_id = new.device_service_id;
  return null;
end $$;

create trigger work_phone_device_cleanup
  after update of state, enrollment_epoch on atum_private.device_services
  for each row
  when (
    (new.state = 'revoked' and old.state is distinct from new.state)
    or (new.enrollment_epoch is distinct from old.enrollment_epoch)
  )
  execute function atum_private.work_phone_device_cleanup();

-- Trigger 2 (§4): delete project classifications whenever a Mac's environment key changes,
-- covering both direct UPDATE and INSERT after work_phone_host_clear (Sol R1 P1-2).
create function atum_private.work_phone_host_env_key_changed() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_new_key_id text := atum_private.work_phone_env_key_id(new.environment_key_pem);
  v_prev_key_id text;
  v_deleted integer := 0;
begin
  select last_environment_key_id into v_prev_key_id
  from atum_private.work_phone_classification_generations
  where owner_principal = new.owner_principal
    and device_service_id = new.device_service_id
  for update;

  if v_prev_key_id is not null and v_prev_key_id <> v_new_key_id then
    delete from atum_private.work_project_classifications
    where device_service_id = new.device_service_id;
    perform atum_private.work_phone_bump_classification_gen(new.owner_principal, new.device_service_id);
  else
    delete from atum_private.work_project_classifications
    where device_service_id = new.device_service_id
      and environment_key_id is not null
      and environment_key_id <> v_new_key_id;
    get diagnostics v_deleted = row_count;
    if v_deleted > 0 then
      perform atum_private.work_phone_bump_classification_gen(new.owner_principal, new.device_service_id);
    end if;
    update atum_private.work_project_classifications
      set environment_key_id = v_new_key_id
    where device_service_id = new.device_service_id
      and environment_key_id is null;
  end if;

  insert into atum_private.work_phone_classification_generations (
    owner_principal, device_service_id, generation, last_environment_key_id, updated_at
  ) values (
    new.owner_principal, new.device_service_id, 0, v_new_key_id, clock_timestamp()
  )
  on conflict (owner_principal, device_service_id) do update set
    last_environment_key_id = excluded.last_environment_key_id,
    updated_at = clock_timestamp();

  return null;
end $$;

create trigger work_phone_host_env_key_changed
  after insert or update of environment_key_pem on atum_private.work_phone_hosts
  for each row
  execute function atum_private.work_phone_host_env_key_changed();

-- Trigger 3 (§4 C1): designating a Mac as a company host immediately overrides all
-- existing classifications for that Mac to restricted / company_host and raises generation.
create function atum_private.work_phone_company_host_override() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_owner uuid;
  v_gen bigint;
begin
  select owner_principal into v_owner
  from atum_private.device_services
  where device_service_id = new.device_service_id;
  if not found then
    return null;
  end if;
  v_gen := atum_private.work_phone_bump_classification_gen(v_owner, new.device_service_id);
  update atum_private.work_project_classifications
    set classification = 'restricted',
        basis = 'company_host',
        attested_at = null,
        generation = v_gen,
        updated_at = clock_timestamp()
  where device_service_id = new.device_service_id;
  return null;
end $$;

create trigger work_phone_company_host_override
  after insert on atum_private.work_phone_company_hosts
  for each row
  execute function atum_private.work_phone_company_host_override();

-- Trigger 4 (§4 C3): writing a company claim overrides any personal row for that exact
-- (device_service_id, environment_id, project_id) unless C1 (company_host) or C2 (managed_mac)
-- already restricts it, and raises generation.
create function atum_private.work_phone_company_claim_override() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_owner uuid;
  v_gen bigint;
begin
  select owner_principal into v_owner
  from atum_private.device_services
  where device_service_id = new.device_service_id;
  if not found then
    return null;
  end if;
  if exists (
    select 1 from atum_private.work_phone_company_hosts
    where device_service_id = new.device_service_id
  ) then
    return null;
  end if;
  v_gen := atum_private.work_phone_bump_classification_gen(v_owner, new.device_service_id);
  update atum_private.work_project_classifications
    set classification = 'company',
        basis = 'company_claim',
        attested_at = null,
        generation = v_gen,
        updated_at = clock_timestamp()
  where device_service_id = new.device_service_id
    and environment_id = new.environment_id
    and project_id = new.project_id
    and basis = 'owner_attested';
  return null;
end $$;

create trigger work_phone_company_claim_override
  after insert on atum_private.work_phone_company_claims
  for each row
  execute function atum_private.work_phone_company_claim_override();

-- ── 3. S10 Account-Deletion Erasure Helper & Wiring (§8.2, P1-7) ─────────────

-- Idempotent S10 erasure for a principal: deletes active and revoked work_phones,
-- work_phone_hosts, work_project_classifications, classification generations,
-- and work-phone rate-limit buckets.
create function atum_private.work_phone_erase_principal(p_principal uuid) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if p_principal is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.work-phones:' || p_principal::text, 0));

  delete from atum_private.work_project_classifications
    where owner_principal = p_principal;
  delete from atum_private.work_phone_classification_generations
    where owner_principal = p_principal;
  delete from atum_private.work_phone_hosts
    where owner_principal = p_principal;
  delete from atum_private.work_phones
    where owner_principal = p_principal;
  delete from atum.rate_limits
    where bucket like 'work-phone:' || p_principal::text || ':%';
end $$;

-- S10 Shutdown injection (0573:493-495): revoke active work_phones right alongside
-- device_services revocation (device_services revoke trigger already removes host statements).
do $$
declare
  body text;
  marker text := E' update atum_private.device_services set state=''revoked'',revoked_at=clock_timestamp(),revoke_seq=revoke_seq+1\n   where owner_principal=p and state=''active'';';
  injection text := E' perform pg_advisory_xact_lock(hashtextextended(''atum.work-phones:''||p::text,0));\n update atum_private.work_phones set state=''revoked'',revoked_at=clock_timestamp(),revoke_seq=revoke_seq+1\n   where owner_principal=p and state=''active'';';
begin
  body := pg_get_functiondef('atum_private.account_deletion_operator_prepare(uuid,text)'::regprocedure);
  if position(injection in body) > 0 then
    raise exception '0641 account deletion shutdown already registered';
  end if;
  if length(body) - length(replace(body, marker, '')) <> length(marker) then
    raise exception '0641 account deletion shutdown predecessor drift';
  end if;
  execute replace(body, marker, marker || E'\n' || injection);
end $$;

-- S10 Erase injection (0573:859, right after 0636's company_descriptions_erase_principal(p),
-- preserving 0617, 0635, and 0636 contiguous markers intact).
do $$
declare
  body text;
  marker text := 'perform atum_private.company_descriptions_erase_principal(p);';
  injection text := 'perform atum_private.work_phone_erase_principal(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if position(injection in body) > 0 then
    raise exception '0641 account deletion erasure already registered';
  end if;
  if length(body) - length(replace(body, marker, '')) <> length(marker) then
    raise exception '0641 account deletion erasure predecessor drift';
  end if;
  execute replace(body, marker, marker || E'\n ' || injection);
end $$;

revoke all on function
  atum_private.work_phone_iso_utc(timestamptz),
  atum_private.work_phone_uuid_ok(text),
  atum_private.work_phone_env_key_id(text),
  atum_private.work_phone_lock_device(uuid, uuid),
  atum_private.work_phone_bump_classification_gen(uuid, uuid),
  atum_private.work_project_classification_json(atum_private.work_project_classifications),
  atum_private.work_phone_device_cleanup(),
  atum_private.work_phone_host_env_key_changed(),
  atum_private.work_phone_company_host_override(),
  atum_private.work_phone_company_claim_override(),
  atum_private.work_phone_erase_principal(uuid)
from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress, atum_ratelimit_preparer;

-- ── 4. Service-only RPCs (atum.*) ────────────────────────────────────────────

-- Helper read for rotation verification (mirrors 0180 atum.device_service_registration).
create function atum.work_phone_registration(p_owner uuid, p_phone_id uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.work_phones;
begin
  if p_owner is null or p_phone_id is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then
    raise exception 'matrix_denied' using detail = 'capability_off';
  end if;
  select * into r from atum_private.work_phones
  where phone_id = p_phone_id and owner_principal = p_owner;
  if not found then
    return null;
  end if;
  return jsonb_build_object(
    'phoneId', r.phone_id,
    'epoch', r.epoch,
    'state', r.state,
    'identityKey', atum_private.b64u(r.identity_key_spki),
    'identityKeyId', r.identity_key_id,
    'approvalKey', atum_private.b64u(r.approval_key_spki),
    'approvalKeyId', r.approval_key_id
  );
end $$;

-- Helper read for Mac identity signature verification in work_phone_host_set & work_project_classify.
create function atum.work_phone_device_identity(p_owner uuid, p_device_service uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
begin
  if p_owner is null or p_device_service is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then
    raise exception 'matrix_denied' using detail = 'capability_off';
  end if;
  select * into d from atum_private.device_services
  where device_service_id = p_device_service and owner_principal = p_owner;
  if not found then
    return null;
  end if;
  return jsonb_build_object(
    'deviceServiceId', d.device_service_id,
    'enrollmentEpoch', d.enrollment_epoch,
    'identityKey', atum_private.b64u(d.identity_key_spki),
    'identityKeyId', d.identity_key_id,
    'state', d.state
  );
end $$;

-- Register or rotate a phone (Shell verifies ES256 signatures first, as device-services.ts:177-191).
create function atum.work_phone_register(
  p_owner uuid,
  p_body jsonb,
  p_previous_verified boolean default false
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_phone_id uuid;
  v_display_name text;
  v_identity_spki bytea;
  v_approval_spki bytea;
  v_identity_kid text;
  v_approval_kid text;
  v_epoch integer;
  v_prev_kid text;
  v_active_count integer;
  existing atum_private.work_phones;
  rec atum_private.work_phones;
begin
  if p_owner is null or p_body is null or jsonb_typeof(p_body) is distinct from 'object'
    or p_previous_verified is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  if exists (
    select 1 from jsonb_object_keys(p_body) k
    where k not in ('phoneId', 'displayName', 'identityKey', 'approvalKey', 'epoch', 'issuedAt', 'previousApprovalKid')
  )
    or not atum_private.work_phone_uuid_ok(p_body->>'phoneId')
    or jsonb_typeof(p_body->'displayName') is distinct from 'string'
    or char_length(p_body->>'displayName') not between 1 and 64
    or (p_body->>'displayName') ~ U&'[\0001-\001F\007F-\009F]'
    or jsonb_typeof(p_body->'identityKey') is distinct from 'string'
    or jsonb_typeof(p_body->'approvalKey') is distinct from 'string'
    or jsonb_typeof(p_body->'epoch') is distinct from 'number'
    or coalesce(p_body->>'epoch', '') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_body->'issuedAt') is distinct from 'number'
    or coalesce(p_body->>'issuedAt', '') !~ '^(0|[1-9][0-9]{0,15})$'
  then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  if p_body ? 'previousApprovalKid' then
    if jsonb_typeof(p_body->'previousApprovalKid') is distinct from 'string'
      or coalesce(p_body->>'previousApprovalKid', '') !~ '^[A-Za-z0-9_-]{43}$' then
      raise exception 'matrix_invalid' using detail = 'invalid';
    end if;
    v_prev_kid := p_body->>'previousApprovalKid';
  else
    v_prev_kid := null;
  end if;

  v_identity_spki := atum_private.p256_spki(p_body->>'identityKey');
  v_approval_spki := atum_private.p256_spki(p_body->>'approvalKey');
  if v_identity_spki is null or v_approval_spki is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  v_identity_kid := atum_private.key_id(v_identity_spki);
  v_approval_kid := atum_private.key_id(v_approval_spki);
  if v_identity_kid = v_approval_kid then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  v_phone_id := (p_body->>'phoneId')::uuid;
  v_display_name := p_body->>'displayName';
  v_epoch := (p_body->>'epoch')::integer;

  perform pg_advisory_xact_lock(hashtextextended('atum.work-phones:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'matrix_denied' using detail = 'capability_off';
  end if;

  select * into existing from atum_private.work_phones where phone_id = v_phone_id for update;
  if not found then
    if v_epoch <> 1 or v_prev_kid is not null then
      raise exception 'matrix_invalid' using detail = 'invalid';
    end if;
    select count(*) into v_active_count
    from atum_private.work_phones
    where owner_principal = p_owner and state = 'active';
    if v_active_count >= 8 then
      raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'phone_limit_reached';
    end if;

    begin
      insert into atum_private.work_phones (
        phone_id, owner_principal, display_name,
        identity_key_spki, identity_key_id,
        approval_key_spki, approval_key_id,
        epoch, state, revoke_seq, created_at
      ) values (
        v_phone_id, p_owner, v_display_name,
        v_identity_spki, v_identity_kid,
        v_approval_spki, v_approval_kid,
        1, 'active', 0, clock_timestamp()
      )
      returning * into rec;
    exception when unique_violation then
      raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'key_in_use';
    end;

    return jsonb_build_object(
      'outcome', 'registered',
      'record', jsonb_build_object(
        'phoneId', rec.phone_id,
        'epoch', rec.epoch,
        'state', rec.state,
        'identityKeyId', rec.identity_key_id,
        'approvalKeyId', rec.approval_key_id
      )
    );
  end if;

  if existing.owner_principal <> p_owner then
    raise exception 'matrix_denied' using detail = 'phone_unknown';
  end if;
  if existing.state = 'revoked' then
    raise exception 'matrix_denied' using detail = 'phone_revoked';
  end if;
  if v_epoch <> existing.epoch + 1 or v_prev_kid is distinct from existing.approval_key_id then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_epoch';
  end if;
  if not p_previous_verified then
    raise exception 'matrix_invalid' using detail = 'bad_signature';
  end if;

  begin
    update atum_private.work_phones set
      display_name = v_display_name,
      identity_key_spki = v_identity_spki,
      identity_key_id = v_identity_kid,
      approval_key_spki = v_approval_spki,
      approval_key_id = v_approval_kid,
      epoch = v_epoch,
      rotated_at = clock_timestamp()
    where phone_id = v_phone_id
    returning * into rec;
  exception when unique_violation then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'key_in_use';
  end;

  return jsonb_build_object(
    'outcome', 'rotated',
    'record', jsonb_build_object(
      'phoneId', rec.phone_id,
      'epoch', rec.epoch,
      'state', rec.state,
      'identityKeyId', rec.identity_key_id,
      'approvalKeyId', rec.approval_key_id
    )
  );
end $$;

-- Revoke a registered phone (idempotent on already-revoked phone owned by p_owner).
create function atum.work_phone_revoke(p_owner uuid, p_phone_id uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r atum_private.work_phones;
begin
  if p_owner is null or p_phone_id is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.work-phones:' || p_owner::text, 0));
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then
    raise exception 'matrix_denied' using detail = 'capability_off';
  end if;
  select * into r from atum_private.work_phones
  where phone_id = p_phone_id and owner_principal = p_owner
  for update;
  if not found then
    raise exception 'matrix_not_found' using detail = 'phone_unknown';
  end if;
  if r.state = 'active' then
    update atum_private.work_phones
      set state = 'revoked', revoked_at = clock_timestamp(), revoke_seq = revoke_seq + 1
    where phone_id = p_phone_id;
  end if;
  return jsonb_build_object('phoneId', p_phone_id, 'state', 'revoked');
end $$;

-- Directory of active phones owned by p_owner (for the Mac's pairing UI & statement renewal).
create function atum.work_phone_directory(p_owner uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_owner is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then
    raise exception 'matrix_denied' using detail = 'capability_off';
  end if;
  return jsonb_build_object(
    'phones', coalesce((
      select jsonb_agg(jsonb_build_object(
        'phoneId', p.phone_id,
        'displayName', p.display_name,
        'identityKey', atum_private.b64u(p.identity_key_spki),
        'identityKeyId', p.identity_key_id,
        'approvalKey', atum_private.b64u(p.approval_key_spki),
        'approvalKeyId', p.approval_key_id,
        'epoch', p.epoch,
        'state', p.state,
        'registeredAt', atum_private.work_phone_iso_utc(p.created_at)
      ) order by p.created_at asc, p.phone_id asc)
      from (
        select * from atum_private.work_phones
        where owner_principal = p_owner and state = 'active'
        order by created_at asc, phone_id asc
        limit 8
      ) p
    ), '[]'::jsonb)
  );
end $$;

-- Store a verified signed host statement under the Mac's device-row lock (0548:16-29).
create function atum.work_phone_host_set(
  p_owner uuid,
  p_device_service uuid,
  p_statement jsonb,
  p_signature text,
  p_environment_signature text,
  p_verified_identity_key_id text default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
  w atum_private.work_routes;
  v_enrollment_epoch integer;
  v_route_epoch integer;
  v_env_id uuid;
  v_env_pem text;
  v_endpoint text;
  v_issued_ms bigint;
  v_expires_ms bigint;
  v_now timestamptz;
  v_now_ms bigint;
  v_gen bigint;
begin
  if p_statement is null or jsonb_typeof(p_statement) is distinct from 'object'
    or p_signature is null or p_signature !~ '^[A-Za-z0-9_-]{86}$'
    or p_environment_signature is null
    or length(p_environment_signature) not between 1 and 1024
    or p_environment_signature !~ '^[A-Za-z0-9_-]+$'
  then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  if coalesce(p_statement->>'deviceServiceId', '') is distinct from p_device_service::text
    or coalesce(p_statement->>'owner', '') is distinct from p_owner::text
    or p_statement->>'doorContract' is distinct from 'atum.work-phone/1'
    or not atum_private.work_phone_uuid_ok(p_statement->>'environmentId')
    or jsonb_typeof(p_statement->'enrollmentEpoch') is distinct from 'number'
    or coalesce(p_statement->>'enrollmentEpoch', '') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_statement->'routeEpoch') is distinct from 'number'
    or coalesce(p_statement->>'routeEpoch', '') !~ '^[1-9][0-9]{0,8}$'
    or jsonb_typeof(p_statement->'environmentKeyPem') is distinct from 'string'
    or jsonb_typeof(p_statement->'endpoint') is distinct from 'string'
    or jsonb_typeof(p_statement->'managed') is distinct from 'boolean'
    or jsonb_typeof(p_statement->'grants') is distinct from 'array'
    or jsonb_typeof(p_statement->'classGen') is distinct from 'number'
    or jsonb_typeof(p_statement->'issuedAt') is distinct from 'number'
    or coalesce(p_statement->>'issuedAt', '') !~ '^(0|[1-9][0-9]{0,15})$'
    or jsonb_typeof(p_statement->'expiresAt') is distinct from 'number'
    or coalesce(p_statement->>'expiresAt', '') !~ '^[1-9][0-9]{0,15}$'
  then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  v_enrollment_epoch := (p_statement->>'enrollmentEpoch')::integer;
  v_route_epoch := (p_statement->>'routeEpoch')::integer;
  v_env_id := (p_statement->>'environmentId')::uuid;
  v_env_pem := p_statement->>'environmentKeyPem';
  v_endpoint := p_statement->>'endpoint';
  v_issued_ms := (p_statement->>'issuedAt')::bigint;
  v_expires_ms := (p_statement->>'expiresAt')::bigint;

  if v_expires_ms <= v_issued_ms or (v_expires_ms - v_issued_ms) > 900000 then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  d := atum_private.work_phone_lock_device(p_owner, p_device_service);
  if d.state <> 'active' then
    raise exception 'matrix_denied' using detail = 'host_revoked';
  end if;
  if v_enrollment_epoch <> d.enrollment_epoch then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_epoch';
  end if;
  if p_verified_identity_key_id is not null and d.identity_key_id <> p_verified_identity_key_id then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_epoch';
  end if;

  select * into w from atum_private.work_routes where device_service_id = d.device_service_id;
  if found then
    if w.enrollment_epoch <> d.enrollment_epoch or v_route_epoch < w.route_epoch then
      raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_epoch';
    end if;
  end if;

  v_now := clock_timestamp();
  v_now_ms := floor(extract(epoch from v_now) * 1000)::bigint;
  if v_expires_ms <= v_now_ms then
    raise exception 'matrix_invalid' using detail = 'expired';
  end if;

  insert into atum_private.work_phone_hosts (
    device_service_id, owner_principal, enrollment_epoch, route_epoch,
    environment_id, environment_key_pem, endpoint, statement,
    signature, environment_signature, issued_at_ms, expires_at_ms, recorded_at
  ) values (
    d.device_service_id, p_owner, d.enrollment_epoch, v_route_epoch,
    v_env_id, v_env_pem, v_endpoint, p_statement,
    p_signature, p_environment_signature, v_issued_ms, v_expires_ms, v_now
  )
  on conflict (device_service_id) do update set
    owner_principal = excluded.owner_principal,
    enrollment_epoch = excluded.enrollment_epoch,
    route_epoch = excluded.route_epoch,
    environment_id = excluded.environment_id,
    environment_key_pem = excluded.environment_key_pem,
    endpoint = excluded.endpoint,
    statement = excluded.statement,
    signature = excluded.signature,
    environment_signature = excluded.environment_signature,
    issued_at_ms = excluded.issued_at_ms,
    expires_at_ms = excluded.expires_at_ms,
    recorded_at = excluded.recorded_at;

  -- §4 C2 (Sol R1 P1-3): reporting managed=true immediately overrides existing non-C1
  -- classifications on this Mac to restricted / managed_mac and raises generation,
  -- preserving C1 (company_host) precedence.
  if coalesce((p_statement->>'managed')::boolean, false) is true then
    if exists (
      select 1 from atum_private.work_project_classifications
      where device_service_id = d.device_service_id
        and basis <> 'company_host'
        and (classification <> 'restricted' or basis <> 'managed_mac')
    ) then
      v_gen := atum_private.work_phone_bump_classification_gen(p_owner, d.device_service_id);
      update atum_private.work_project_classifications
        set classification = 'restricted',
            basis = 'managed_mac',
            attested_at = null,
            generation = v_gen,
            updated_at = clock_timestamp()
      where device_service_id = d.device_service_id
        and basis <> 'company_host'
        and (classification <> 'restricted' or basis <> 'managed_mac');
    end if;
  end if;

  return jsonb_build_object(
    'deviceServiceId', d.device_service_id,
    'enrollmentEpoch', d.enrollment_epoch,
    'routeEpoch', v_route_epoch,
    'environmentId', v_env_id,
    'expiresAt', v_expires_ms,
    'recordedAt', v_now_ms
  );
end $$;

-- Clear the stored host statement for a Mac under its device-row lock.
create function atum.work_phone_host_clear(p_owner uuid, p_device_service uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
begin
  d := atum_private.work_phone_lock_device(p_owner, p_device_service);
  if d.state = 'active' then
    delete from atum_private.work_phone_hosts where device_service_id = d.device_service_id;
  end if;
  return jsonb_build_object('deviceServiceId', d.device_service_id, 'cleared', true);
end $$;

-- List active Macs for a registered phone, joined to registry state, liveness, and host statements.
-- Active Macs without a statement are ALWAYS listed, never dropped (§8.4).
create function atum.work_phone_hosts(p_owner uuid, p_phone_id uuid) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_phone atum_private.work_phones;
  v_now_ms bigint;
  v_revision bigint;
  v_hosts jsonb;
begin
  if p_owner is null or p_phone_id is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then
    raise exception 'matrix_denied' using detail = 'capability_off';
  end if;
  select * into v_phone from atum_private.work_phones
  where phone_id = p_phone_id and owner_principal = p_owner;
  if not found then
    raise exception 'matrix_not_found' using detail = 'phone_unknown';
  end if;
  if v_phone.state <> 'active' then
    raise exception 'matrix_denied' using detail = 'phone_revoked';
  end if;

  v_now_ms := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;

  with mac_rows as (
    select
      d.device_service_id,
      d.display_name,
      d.enrollment_epoch,
      atum_private.b64u(d.identity_key_spki) as identity_key,
      d.created_at,
      case
        when lv.liveness in ('online', 'degraded') then 'online'
        when lv.liveness = 'sleeping' then 'sleeping'
        else 'offline'
      end as liveness_state,
      case
        when lv.last_heartbeat_at_ms is not null then
          atum_private.work_phone_iso_utc(to_timestamp(lv.last_heartbeat_at_ms::double precision / 1000.0))
        else null
      end as last_seen_at,
      coalesce(lv.liveness_revision_ms, 0) as liveness_rev,
      (ch.device_service_id is not null) as is_company_host,
      (w.device_service_id is not null and w.enrollment_epoch = d.enrollment_epoch) as has_work_route,
      (
        h.device_service_id is not null
        and h.enrollment_epoch = d.enrollment_epoch
        and (w.device_service_id is null or (w.enrollment_epoch = d.enrollment_epoch and h.route_epoch >= w.route_epoch))
      ) as has_current_statement,
      (h.device_service_id is not null and h.expires_at_ms > v_now_ms) as statement_unexpired,
      coalesce((h.statement->>'managed')::boolean, false) as statement_managed,
      coalesce(floor(extract(epoch from h.recorded_at) * 1000)::bigint, 0) as host_rev,
      coalesce(cg.generation, 0) as cls_gen,
      coalesce((
        select array_agg(p_ord.purpose order by p_ord.ord)
        from (
          select distinct g->>'purpose' as purpose,
            case g->>'purpose' when 'read' then 1 when 'reply' then 2 when 'decide' then 3 else 9 end as ord
          from jsonb_array_elements(coalesce(h.statement->'grants', '[]'::jsonb)) g
          where g->>'phoneId' = v_phone.phone_id::text
            and (g->>'phoneEpoch') ~ '^[1-9][0-9]{0,8}$'
            and (g->>'phoneEpoch')::integer = v_phone.epoch
            and g->>'purpose' in ('read', 'reply', 'decide')
        ) p_ord
      ), array[]::text[]) as matched_purposes
    from atum_private.device_services d
    left join atum_private.work_routes w
      on w.device_service_id = d.device_service_id
    left join atum_private.work_phone_hosts h
      on h.device_service_id = d.device_service_id
     and h.owner_principal = p_owner
    left join atum_private.work_phone_company_hosts ch
      on ch.device_service_id = d.device_service_id
    left join atum_private.work_phone_classification_generations cg
      on cg.owner_principal = p_owner
     and cg.device_service_id = d.device_service_id
    left join atum_private.work_device_liveness_view(p_owner) lv
      on lv.device_service_id = d.device_service_id
    where d.owner_principal = p_owner
      and d.state = 'active'
    order by d.created_at asc, d.device_service_id asc
    limit 64
  ),
  computed as (
    select
      m.*,
      case
        when m.has_current_statement then 'ready'
        when m.has_work_route then 'needs_update'
        else 'not_set_up'
      end as work_state,
      case
        when m.is_company_host or (m.has_current_statement and m.statement_managed) then 'restricted'
        when not m.has_current_statement then 'needs_setup_on_mac'
        when not m.statement_unexpired then 'unavailable'
        when 'read' = any(m.matched_purposes) then 'ready'
        else 'needs_setup_on_mac'
      end as access_state
    from mac_rows m
  )
  select
    greatest(
      0::bigint,
      coalesce(max(c.host_rev), 0::bigint),
      coalesce(max(c.liveness_rev), 0::bigint),
      coalesce(max(c.cls_gen), 0::bigint)
    ),
    coalesce(jsonb_agg(jsonb_build_object(
      'deviceServiceId', c.device_service_id,
      'displayName', c.display_name,
      'enrollmentEpoch', c.enrollment_epoch,
      'identityKey', c.identity_key,
      'liveness', jsonb_build_object(
        'state', c.liveness_state,
        'lastSeenAt', c.last_seen_at
      ),
      'work', c.work_state,
      'access', c.access_state,
      'purposes', case when c.access_state = 'ready' then to_jsonb(c.matched_purposes) else '[]'::jsonb end
    ) order by c.created_at asc, c.device_service_id asc), '[]'::jsonb)
  into v_revision, v_hosts
  from computed c;

  return jsonb_build_object(
    'revision', coalesce(v_revision, 0),
    'hosts', coalesce(v_hosts, '[]'::jsonb)
  );
end $$;

-- Project classification writer (§4): evaluates C1 -> C2 -> C3 -> C4, first match wins.
create function atum.work_project_classify(
  p_owner uuid,
  p_attestation jsonb,
  p_verified_identity_key_id text default null
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
  v_device uuid;
  v_enrollment_epoch integer;
  v_env_id uuid;
  v_project_id text;
  v_digest text;
  v_managed boolean;
  v_host_managed boolean;
  v_env_key_id text;
  v_classification text;
  v_basis text;
  v_attested_ts timestamptz;
  v_gen bigint;
  rec atum_private.work_project_classifications;
begin
  if p_owner is null or p_attestation is null or jsonb_typeof(p_attestation) is distinct from 'object' then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  if exists (
    select 1 from jsonb_object_keys(p_attestation) k
    where k not in (
      'deviceServiceId', 'enrollmentEpoch', 'owner', 'environmentId',
      'projectId', 'workspaceDigest', 'managed', 'attestation', 'attestedAt'
    )
  )
    or not atum_private.work_phone_uuid_ok(p_attestation->>'deviceServiceId')
    or coalesce(p_attestation->>'owner', '') is distinct from p_owner::text
    or jsonb_typeof(p_attestation->'enrollmentEpoch') is distinct from 'number'
    or coalesce(p_attestation->>'enrollmentEpoch', '') !~ '^[1-9][0-9]{0,8}$'
    or not atum_private.work_phone_uuid_ok(p_attestation->>'environmentId')
    or jsonb_typeof(p_attestation->'projectId') is distinct from 'string'
    or length(coalesce(p_attestation->>'projectId', '')) not between 1 and 256
    or coalesce(p_attestation->>'projectId', '') !~ '^[A-Za-z0-9:._-]+$'
    or jsonb_typeof(p_attestation->'workspaceDigest') is distinct from 'string'
    or coalesce(p_attestation->>'workspaceDigest', '') !~ '^[0-9a-f]{64}$'
    or jsonb_typeof(p_attestation->'managed') is distinct from 'boolean'
    or p_attestation->>'attestation' is distinct from 'owner_personal'
    or jsonb_typeof(p_attestation->'attestedAt') is distinct from 'number'
    or coalesce(p_attestation->>'attestedAt', '') !~ '^(0|[1-9][0-9]{0,15})$'
  then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  v_device := (p_attestation->>'deviceServiceId')::uuid;
  v_enrollment_epoch := (p_attestation->>'enrollmentEpoch')::integer;
  v_env_id := (p_attestation->>'environmentId')::uuid;
  v_project_id := p_attestation->>'projectId';
  v_digest := p_attestation->>'workspaceDigest';
  v_managed := (p_attestation->>'managed')::boolean;

  d := atum_private.work_phone_lock_device(p_owner, v_device);
  if d.state <> 'active' then
    raise exception 'matrix_denied' using detail = 'host_revoked';
  end if;
  if v_enrollment_epoch <> d.enrollment_epoch then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_epoch';
  end if;
  if p_verified_identity_key_id is not null and d.identity_key_id <> p_verified_identity_key_id then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'stale_epoch';
  end if;

  select coalesce((h.statement->>'managed')::boolean, false),
         atum_private.work_phone_env_key_id(h.environment_key_pem)
  into v_host_managed, v_env_key_id
  from atum_private.work_phone_hosts h
  where h.device_service_id = d.device_service_id and h.enrollment_epoch = d.enrollment_epoch;
  v_host_managed := coalesce(v_host_managed, false);
  if v_env_key_id is null then
    select cg.last_environment_key_id into v_env_key_id
    from atum_private.work_phone_classification_generations cg
    where cg.owner_principal = p_owner and cg.device_service_id = d.device_service_id;
  end if;

  -- C1 -> C2 -> C3 -> C4 precedence (first match wins; org restrictions always beat owner_attested).
  if exists (
    select 1 from atum_private.work_phone_company_hosts ch
    where ch.device_service_id = d.device_service_id
  ) then
    v_classification := 'restricted';
    v_basis := 'company_host';
    v_attested_ts := null;
  elsif v_managed or v_host_managed then
    v_classification := 'restricted';
    v_basis := 'managed_mac';
    v_attested_ts := null;
  elsif exists (
    select 1 from atum_private.work_phone_company_claims cc
    where cc.device_service_id = d.device_service_id
      and cc.environment_id = v_env_id
      and cc.project_id = v_project_id
  ) then
    v_classification := 'company';
    v_basis := 'company_claim';
    v_attested_ts := null;
  else
    v_classification := 'personal';
    v_basis := 'owner_attested';
    v_attested_ts := clock_timestamp();
  end if;

  v_gen := atum_private.work_phone_bump_classification_gen(p_owner, d.device_service_id);

  insert into atum_private.work_project_classifications (
    owner_principal, device_service_id, environment_id, project_id,
    workspace_digest, environment_key_id, classification, basis, generation, attested_at, updated_at
  ) values (
    p_owner, d.device_service_id, v_env_id, v_project_id,
    v_digest, v_env_key_id, v_classification, v_basis, v_gen, v_attested_ts, clock_timestamp()
  )
  on conflict (owner_principal, device_service_id, environment_id, project_id) do update set
    workspace_digest = excluded.workspace_digest,
    environment_key_id = excluded.environment_key_id,
    classification = excluded.classification,
    basis = excluded.basis,
    generation = excluded.generation,
    attested_at = excluded.attested_at,
    updated_at = excluded.updated_at
  returning * into rec;

  -- §4 C2 (Sol R1 P1-3): if this Mac reports managed=true, also override any other
  -- existing non-C1 rows on the same Mac under the device-row lock.
  if v_managed or v_host_managed then
    update atum_private.work_project_classifications
      set classification = 'restricted',
          basis = 'managed_mac',
          attested_at = null,
          generation = v_gen,
          updated_at = clock_timestamp()
    where device_service_id = d.device_service_id
      and basis <> 'company_host'
      and (classification <> 'restricted' or basis <> 'managed_mac');
  end if;

  return jsonb_build_object('record', atum_private.work_project_classification_json(rec));
end $$;

-- Clear one project's classification row (workspace root changed, deleted, moved, or owner withdrew).
create function atum.work_project_classification_clear(
  p_owner uuid,
  p_device_service uuid,
  p_environment_id uuid,
  p_project_id text
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
  v_gen bigint;
begin
  if p_environment_id is null or p_project_id is null
    or length(p_project_id) not between 1 and 256
    or p_project_id !~ '^[A-Za-z0-9:._-]+$' then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  d := atum_private.work_phone_lock_device(p_owner, p_device_service);
  if d.state <> 'active' then
    raise exception 'matrix_denied' using detail = 'host_revoked';
  end if;

  delete from atum_private.work_project_classifications
  where owner_principal = p_owner
    and device_service_id = d.device_service_id
    and environment_id = p_environment_id
    and project_id = p_project_id;

  v_gen := atum_private.work_phone_bump_classification_gen(p_owner, d.device_service_id);

  return jsonb_build_object(
    'deviceServiceId', d.device_service_id,
    'environmentId', p_environment_id,
    'projectId', p_project_id,
    'cleared', true,
    'generation', v_gen
  );
end $$;

-- Read a Mac's current classification generation and records (for Desktop personalScope()).
create function atum.work_project_classifications_read(
  p_owner uuid,
  p_device_service uuid,
  p_environment_id uuid default null
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  d atum_private.device_services;
  v_gen bigint;
begin
  if p_owner is null or p_device_service is null then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then
    raise exception 'matrix_denied' using detail = 'capability_off';
  end if;
  select * into d from atum_private.device_services
  where device_service_id = p_device_service and owner_principal = p_owner;
  if not found then
    raise exception 'matrix_not_found' using detail = 'host_unknown';
  end if;
  if d.state <> 'active' then
    raise exception 'matrix_denied' using detail = 'host_revoked';
  end if;

  select coalesce((
    select generation from atum_private.work_phone_classification_generations
    where owner_principal = p_owner and device_service_id = d.device_service_id
  ), 0) into v_gen;

  return jsonb_build_object(
    'deviceServiceId', d.device_service_id,
    'generation', v_gen,
    'records', coalesce((
      select jsonb_agg(atum_private.work_project_classification_json(r) order by r.environment_id asc, r.project_id asc)
      from (
        select * from atum_private.work_project_classifications
        where owner_principal = p_owner
          and device_service_id = d.device_service_id
          and (p_environment_id is null or environment_id = p_environment_id)
        order by environment_id asc, project_id asc
        limit 512
      ) r
    ), '[]'::jsonb)
  );
end $$;

-- Single atomic read returning every fact the assertion signer needs, or a closed refusal code (§8.2, §8.3).
-- Whenever the phone itself is active, phoneIdentityKey is returned even on host-level refusals so
-- Shell can verify the phone's MintRequest signature first and prevent host-state oracles.
create function atum.work_phone_mint_check(
  p_owner uuid,
  p_phone_id uuid,
  p_device_service uuid,
  p_purpose text
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_phone atum_private.work_phones;
  v_phone_key text;
  d atum_private.device_services;
  w atum_private.work_routes;
  h atum_private.work_phone_hosts;
  v_now_ms bigint;
  v_grant_gen bigint;
  v_cls_gen bigint;
begin
  if p_owner is null or p_phone_id is null or p_device_service is null
    or p_purpose is null or p_purpose not in ('read', 'reply', 'decide') then
    raise exception 'matrix_invalid' using detail = 'invalid';
  end if;

  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then
    return jsonb_build_object('ok', false, 'error', 'capability_off');
  end if;

  select * into v_phone from atum_private.work_phones
  where phone_id = p_phone_id and owner_principal = p_owner;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'phone_unknown');
  end if;
  if v_phone.state <> 'active' then
    return jsonb_build_object('ok', false, 'error', 'phone_revoked');
  end if;
  v_phone_key := atum_private.b64u(v_phone.identity_key_spki);

  select * into d from atum_private.device_services
  where device_service_id = p_device_service and owner_principal = p_owner;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'host_unknown', 'phoneIdentityKey', v_phone_key);
  end if;
  if d.state <> 'active' then
    return jsonb_build_object('ok', false, 'error', 'host_revoked', 'phoneIdentityKey', v_phone_key);
  end if;

  if exists (
    select 1 from atum_private.work_phone_company_hosts ch
    where ch.device_service_id = d.device_service_id
  ) then
    return jsonb_build_object('ok', false, 'error', 'host_restricted', 'phoneIdentityKey', v_phone_key);
  end if;

  select * into h from atum_private.work_phone_hosts
  where device_service_id = d.device_service_id and owner_principal = p_owner;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'host_unavailable', 'phoneIdentityKey', v_phone_key);
  end if;

  if coalesce((h.statement->>'managed')::boolean, true) is true then
    return jsonb_build_object('ok', false, 'error', 'host_restricted', 'phoneIdentityKey', v_phone_key);
  end if;

  v_now_ms := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
  if h.expires_at_ms <= v_now_ms or h.enrollment_epoch <> d.enrollment_epoch then
    return jsonb_build_object('ok', false, 'error', 'host_unavailable', 'phoneIdentityKey', v_phone_key);
  end if;

  select * into w from atum_private.work_routes where device_service_id = d.device_service_id;
  if found and (w.enrollment_epoch <> d.enrollment_epoch or h.route_epoch < w.route_epoch) then
    return jsonb_build_object('ok', false, 'error', 'host_unavailable', 'phoneIdentityKey', v_phone_key);
  end if;

  select (g->>'generation')::bigint into v_grant_gen
  from jsonb_array_elements(coalesce(h.statement->'grants', '[]'::jsonb)) g
  where g->>'phoneId' = v_phone.phone_id::text
    and (g->>'phoneEpoch') ~ '^[1-9][0-9]{0,8}$'
    and (g->>'phoneEpoch')::integer = v_phone.epoch
    and g->>'purpose' = p_purpose
    and (g->>'generation') ~ '^[1-9][0-9]{0,15}$'
  limit 1;

  if v_grant_gen is null then
    return jsonb_build_object('ok', false, 'error', 'not_paired', 'phoneIdentityKey', v_phone_key);
  end if;

  if coalesce(h.statement->>'classGen', '') !~ '^(0|[1-9][0-9]{0,15})$' then
    return jsonb_build_object('ok', false, 'error', 'host_unavailable', 'phoneIdentityKey', v_phone_key);
  end if;
  v_cls_gen := (h.statement->>'classGen')::bigint;

  return jsonb_build_object(
    'ok', true,
    'facts', jsonb_build_object(
      'owner', p_owner,
      'phoneId', v_phone.phone_id,
      'phoneEpoch', v_phone.epoch,
      'phoneIdentityKey', v_phone_key,
      'phoneIdentityKeyId', v_phone.identity_key_id,
      'deviceServiceId', d.device_service_id,
      'macIdentityKey', atum_private.b64u(d.identity_key_spki),
      'enrollmentEpoch', d.enrollment_epoch,
      'routeEpoch', h.route_epoch,
      'environmentId', h.environment_id,
      'environmentKeyPem', h.environment_key_pem,
      'endpoint', h.endpoint,
      'statement', h.statement,
      'signature', h.signature,
      'environmentSignature', h.environment_signature,
      'issuedAtMs', h.issued_at_ms,
      'expiresAtMs', h.expires_at_ms,
      'grantGen', v_grant_gen,
      'clsGen', v_cls_gen
    )
  );
end $$;

revoke all on function
  atum.work_phone_registration(uuid, uuid),
  atum.work_phone_device_identity(uuid, uuid),
  atum.work_phone_register(uuid, jsonb, boolean),
  atum.work_phone_revoke(uuid, uuid),
  atum.work_phone_directory(uuid),
  atum.work_phone_host_set(uuid, uuid, jsonb, text, text, text),
  atum.work_phone_host_clear(uuid, uuid),
  atum.work_phone_hosts(uuid, uuid),
  atum.work_project_classify(uuid, jsonb, text),
  atum.work_project_classification_clear(uuid, uuid, uuid, text),
  atum.work_project_classifications_read(uuid, uuid, uuid),
  atum.work_phone_mint_check(uuid, uuid, uuid, text)
from public, anon, authenticated, ledger_service, atum_drive_ingress, atum_ratelimit_preparer;

grant execute on function
  atum.work_phone_registration(uuid, uuid),
  atum.work_phone_device_identity(uuid, uuid),
  atum.work_phone_register(uuid, jsonb, boolean),
  atum.work_phone_revoke(uuid, uuid),
  atum.work_phone_directory(uuid),
  atum.work_phone_host_set(uuid, uuid, jsonb, text, text, text),
  atum.work_phone_host_clear(uuid, uuid),
  atum.work_phone_hosts(uuid, uuid),
  atum.work_project_classify(uuid, jsonb, text),
  atum.work_project_classification_clear(uuid, uuid, uuid, text),
  atum.work_project_classifications_read(uuid, uuid, uuid),
  atum.work_phone_mint_check(uuid, uuid, uuid, text)
to service_role;

notify pgrst, 'reload schema';
commit;
