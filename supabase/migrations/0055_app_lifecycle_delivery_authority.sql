-- Signed Atum-to-app lifecycle delivery authority. This migration turns the
-- transactional claim outbox from 0053 into a deliverable, independently
-- signed queue without enabling an endpoint, registering a key, minting a
-- credential, or making a network call.
--
-- The private Ed25519 key never enters Postgres or the shell. A NOLOGIN,
-- NOINHERIT authority can prepare exact PostgreSQL-authored UTF-8 bytes and
-- store a detached signature. A separate keyless service-role worker can lease
-- only signed, unexpired envelopes and settle a bounded delivery attempt.

-- `lifecycle.deliver` is outbound-only. This widens the vocabulary but grants
-- no existing credential any new authority.
create or replace function atum.guard_app_service_credential()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  allowed_scopes text[];
begin
  allowed_scopes := case new.direction
    when 'app_to_platform' then
      array[
        'messages.write', 'memory.write', 'conversations.write',
        'identity.claim.create', 'identity.claim.revoke'
      ]::text[]
    when 'platform_to_app' then array['invoke', 'lifecycle.deliver']::text[]
    else '{}'::text[]
  end;

  if not (new.scopes <@ allowed_scopes)
     or cardinality(new.scopes) <> (
       select count(distinct scope_value) from unnest(new.scopes) scope_value
     ) then
    raise exception 'invalid_app_credential_scopes' using errcode = '22023';
  end if;

  if new.revoked_at is not null and new.revoked_at > now() then
    raise exception 'app_credential_revocation_cannot_be_future' using errcode = '22023';
  end if;
  if new.last_used_at is not null and new.last_used_at > now() + interval '5 minutes' then
    raise exception 'app_credential_usage_cannot_be_future' using errcode = '22023';
  end if;

  if tg_op = 'UPDATE' then
    if row(new.app_id, new.direction, new.secret_hash, new.scopes, new.not_before, new.expires_at)
       is distinct from
       row(old.app_id, old.direction, old.secret_hash, old.scopes, old.not_before, old.expires_at) then
      raise exception 'app_credential_binding_is_immutable' using errcode = '22023';
    end if;
    if old.revoked_at is not null and new.revoked_at is distinct from old.revoked_at then
      raise exception 'revoked_app_credential_is_immutable' using errcode = '22023';
    end if;
    if old.last_used_at is not null
       and (new.last_used_at is null or new.last_used_at < old.last_used_at) then
      raise exception 'app_credential_usage_cannot_move_backward' using errcode = '22023';
    end if;
  end if;
  return new;
end;
$$;

revoke all on function atum.guard_app_service_credential()
  from public, anon, authenticated, service_role;

do $$
begin
  if exists (
    select 1 from atum.app_service_credentials credential
    where not (
      (credential.direction = 'app_to_platform' and credential.scopes <@ array[
        'messages.write', 'memory.write', 'conversations.write',
        'identity.claim.create', 'identity.claim.revoke'
      ]::text[])
      or
      (credential.direction = 'platform_to_app'
        and credential.scopes <@ array['invoke', 'lifecycle.deliver']::text[])
    )
    or cardinality(credential.scopes) <> (
      select count(distinct scope_value) from unnest(credential.scopes) scope_value
    )
  ) then
    raise exception 'invalid_existing_lifecycle_credential_scope';
  end if;
  if exists (
    select 1 from atum.app_service_credentials credential
    where credential.scopes @> array['lifecycle.deliver']::text[]
  ) then
    raise exception 'lifecycle_delivery_scope_must_start_unused';
  end if;
end;
$$;

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'atum_lifecycle_signing_authority') then
    create role atum_lifecycle_signing_authority nologin noinherit;
  end if;
end;
$$;

-- Function EXECUTE is unusable without schema USAGE. Grant only namespace
-- resolution; all tables remain revoked and only the three explicit
-- security-definer entry points below are executable by this role.
grant usage on schema atum to atum_lifecycle_signing_authority;

-- Rotation preserves a verification-only overlap. Exactly one key signs new
-- payloads; previously issued envelopes remain verifiable until verify_until.
create table atum.app_lifecycle_signing_keys (
  key_id text primary key
    check (octet_length(key_id) between 1 and 128 and key_id ~ '^[!-~]+$'),
  public_key bytea not null check (octet_length(public_key) = 32),
  state text not null check (state in ('signing', 'verify_only', 'retired')),
  created_at timestamptz not null default now(),
  verify_until timestamptz,
  retired_at timestamptz,
  check (
    (state = 'signing' and verify_until is null and retired_at is null)
    or (state = 'verify_only' and verify_until is not null and retired_at is null)
    or (state = 'retired' and verify_until is null and retired_at is not null)
  )
);

create unique index app_lifecycle_signing_keys_one_signing_idx
  on atum.app_lifecycle_signing_keys ((state)) where state = 'signing';

alter table atum.app_lifecycle_signing_keys enable row level security;
revoke all on atum.app_lifecycle_signing_keys
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;

-- Endpoint state is operator-authored and starts empty. `enabled` is the final
-- fail-closed switch; enabling requires the exact active app/version and an
-- unrevoked outbound credential carrying only explicit stored scopes.
create table atum.app_lifecycle_endpoints (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  issuer text not null check (
    char_length(issuer) between 9 and 2048
    and issuer ~ '^https://[^/?#@[:space:]]+(:[0-9]{1,5})?$'
  ),
  audience text not null check (
    char_length(audience) between 9 and 2048
    and audience ~ '^https://[^/?#@[:space:]]+(:[0-9]{1,5})?$'
  ),
  delivery_url text not null check (
    char_length(delivery_url) between 9 and 2048
    and delivery_url ~ '^https://[^/?#@[:space:]]+(:[0-9]{1,5})?(/[^?#[:space:]]*)?$'
  ),
  credential_id uuid not null references atum.app_service_credentials (id) on delete restrict,
  enabled boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (app_version_id),
  constraint app_lifecycle_endpoints_version_binding_fk
    foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict
);

create function atum.guard_app_lifecycle_endpoint()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and row(new.app_id, new.app_version_id, new.issuer, new.audience,
      new.delivery_url, new.credential_id)
      is distinct from row(old.app_id, old.app_version_id, old.issuer, old.audience,
      old.delivery_url, old.credential_id) then
    raise exception 'app_lifecycle_endpoint_binding_is_immutable' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum.app_service_credentials credential
    where credential.id = new.credential_id
      and credential.app_id = new.app_id
      and credential.direction = 'platform_to_app'
      and credential.scopes @> array['lifecycle.deliver']::text[]
  ) then
    raise exception 'invalid_app_lifecycle_credential' using errcode = '22023';
  end if;
  if new.enabled and not exists (
    select 1
    from atum.apps app
    join atum.app_versions version_entry
      on version_entry.id = new.app_version_id and version_entry.app_id = app.id
    join atum.app_service_credentials credential on credential.id = new.credential_id
    where app.id = new.app_id and app.status = 'active'
      and app.active_version_id = version_entry.id
      and version_entry.status = 'approved'
      and version_entry.conformance_status = 'passed'
      and credential.not_before <= clock_timestamp()
      and (credential.expires_at is null or credential.expires_at > clock_timestamp())
      and credential.revoked_at is null
  ) then
    raise exception 'app_lifecycle_endpoint_not_activatable' using errcode = '42501';
  end if;
  new.updated_at := clock_timestamp();
  return new;
end;
$$;

create trigger app_lifecycle_endpoints_guard
  before insert or update on atum.app_lifecycle_endpoints
  for each row execute function atum.guard_app_lifecycle_endpoint();

alter table atum.app_lifecycle_endpoints enable row level security;
revoke all on atum.app_lifecycle_endpoints from public, anon, authenticated, service_role;
revoke all on function atum.guard_app_lifecycle_endpoint()
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;

alter table atum.app_claim_lifecycle_outbox
  add column signing_key_id text references atum.app_lifecycle_signing_keys (key_id) on delete restrict,
  add column payload_utf8 text,
  add column issued_at timestamptz,
  add column expires_at timestamptz,
  add column signature text,
  add column lease_token uuid,
  add column lease_expires_at timestamptz,
  add column dead_lettered_at timestamptz,
  add constraint app_claim_lifecycle_signature_shape check (
    (signing_key_id is null and payload_utf8 is null and issued_at is null
      and expires_at is null and signature is null)
    or (signing_key_id is not null and payload_utf8 is not null
      and octet_length(payload_utf8) between 1 and 16384
      and issued_at is not null and expires_at > issued_at
      and expires_at <= issued_at + interval '10 minutes'
      and (signature is null or signature ~ '^[A-Za-z0-9_-]{86}$'))
  ),
  add constraint app_claim_lifecycle_lease_shape check (
    (lease_token is null) = (lease_expires_at is null)
  ),
  add constraint app_claim_lifecycle_terminal_shape check (
    not (delivered_at is not null and dead_lettered_at is not null)
  );

create index app_claim_lifecycle_outbox_expiry_idx
  on atum.app_claim_lifecycle_outbox (expires_at)
  where delivered_at is null and dead_lettered_at is null and expires_at is not null;

create table atum.app_lifecycle_delivery_receipts (
  id uuid primary key default gen_random_uuid(),
  outbox_id uuid not null unique references atum.app_claim_lifecycle_outbox (id) on delete restrict,
  event_id uuid not null unique,
  app_id uuid not null references atum.apps (id) on delete restrict,
  http_status smallint not null check (http_status between 200 and 299),
  response_digest text not null
    check (response_digest = lower(response_digest) and response_digest ~ '^[0-9a-f]{64}$'),
  received_at timestamptz not null default now()
);

create table atum.app_lifecycle_dead_letters (
  id uuid primary key default gen_random_uuid(),
  outbox_id uuid not null unique references atum.app_claim_lifecycle_outbox (id) on delete restrict,
  event_id uuid not null unique,
  app_id uuid not null references atum.apps (id) on delete restrict,
  attempts smallint not null check (attempts between 1 and 64),
  error_code text not null check (char_length(error_code) between 1 and 64),
  dead_lettered_at timestamptz not null default now()
);

alter table atum.app_lifecycle_delivery_receipts enable row level security;
alter table atum.app_lifecycle_dead_letters enable row level security;
revoke all on atum.app_lifecycle_delivery_receipts from public, anon, authenticated, service_role;
revoke all on atum.app_lifecycle_dead_letters from public, anon, authenticated, service_role;
grant select on atum.app_lifecycle_delivery_receipts, atum.app_lifecycle_dead_letters to service_role;

create function atum.register_app_lifecycle_signing_key(
  target_key_id text,
  target_public_key text,
  verification_overlap_seconds integer default 3600
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  decoded bytea;
begin
  if target_key_id is null or octet_length(target_key_id) not between 1 and 128
     or target_key_id !~ '^[!-~]+$'
     or target_public_key is null or target_public_key !~ '^[A-Za-z0-9_-]{43}$'
     or verification_overlap_seconds is null
     or verification_overlap_seconds not between 300 and 86400 then
    raise exception 'invalid_app_lifecycle_signing_key' using errcode = '22023';
  end if;
  begin
    decoded := decode(translate(target_public_key, '-_', '+/') || '=', 'base64');
  exception when others then
    raise exception 'invalid_app_lifecycle_signing_key' using errcode = '22023';
  end;
  if octet_length(decoded) <> 32
     or rtrim(translate(replace(encode(decoded, 'base64'), E'\n', ''), '+/', '-_'), '=')
        <> target_public_key then
    raise exception 'invalid_app_lifecycle_signing_key' using errcode = '22023';
  end if;
  if exists (
    select 1 from atum.app_lifecycle_signing_keys key_entry
    where key_entry.key_id = target_key_id and key_entry.public_key <> decoded
  ) then
    raise exception 'app_lifecycle_key_id_conflict' using errcode = '23505';
  end if;
  if exists (
    select 1 from atum.app_lifecycle_signing_keys key_entry
    where key_entry.key_id = target_key_id and key_entry.state = 'retired'
  ) then
    raise exception 'app_lifecycle_signing_key_retired' using errcode = '42501';
  end if;

  update atum.app_lifecycle_signing_keys key_entry
  set state = 'retired', verify_until = null, retired_at = clock_timestamp()
  where key_entry.state = 'verify_only' and key_entry.verify_until <= clock_timestamp();
  update atum.app_lifecycle_signing_keys key_entry
  set state = 'verify_only',
      verify_until = clock_timestamp() + make_interval(secs => verification_overlap_seconds),
      retired_at = null
  where key_entry.state = 'signing' and key_entry.key_id <> target_key_id;
  insert into atum.app_lifecycle_signing_keys (key_id, public_key, state)
  values (target_key_id, decoded, 'signing')
  on conflict (key_id) do update
    set state = 'signing', verify_until = null, retired_at = null;
  return true;
end;
$$;

create function atum.assert_app_lifecycle_signing_key(
  target_key_id text,
  target_public_key text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  decoded bytea;
begin
  begin
    decoded := decode(translate(target_public_key, '-_', '+/') || '=', 'base64');
  exception when others then
    raise exception 'unknown_app_lifecycle_signing_key' using errcode = '42501';
  end;
  if not exists (
    select 1 from atum.app_lifecycle_signing_keys key_entry
    where key_entry.key_id = target_key_id
      and key_entry.public_key = decoded
      and key_entry.state = 'signing'
  ) then
    raise exception 'unknown_app_lifecycle_signing_key' using errcode = '42501';
  end if;
  return true;
end;
$$;

create function atum.get_app_lifecycle_verification_keys()
returns table (key_id text, public_key_base64url text, verify_until timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  select key_entry.key_id,
         rtrim(translate(replace(encode(key_entry.public_key, 'base64'), E'\n', ''), '+/', '-_'), '='),
         key_entry.verify_until
  from atum.app_lifecycle_signing_keys key_entry
  where key_entry.state = 'signing'
     or (key_entry.state = 'verify_only' and key_entry.verify_until > clock_timestamp())
  order by key_entry.created_at desc, key_entry.key_id
$$;

-- Prepare and persist the exact bytes before the signer sees them. The signer
-- can only sign a server-authored payload; it cannot inject or normalize JSON.
create function atum.prepare_next_app_lifecycle_envelope(target_key_id text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  selected record;
  prepared_at timestamptz;
  prepared_expires_at timestamptz;
  canonical text;
begin
  if not exists (
    select 1 from atum.app_lifecycle_signing_keys key_entry
    where key_entry.key_id = target_key_id and key_entry.state = 'signing'
  ) then
    raise exception 'unknown_app_lifecycle_signing_key' using errcode = '22023';
  end if;

  -- An expired envelope is never delivered. It is safely re-prepared under the
  -- current signing key when no worker holds a live lease.
  update atum.app_claim_lifecycle_outbox outbox
  set signing_key_id = null, payload_utf8 = null, issued_at = null,
      expires_at = null, signature = null
  where outbox.delivered_at is null and outbox.dead_lettered_at is null
    and outbox.expires_at <= clock_timestamp()
    and (outbox.lease_expires_at is null or outbox.lease_expires_at <= clock_timestamp());

  select outbox.*, endpoint.issuer, endpoint.audience
  into selected
  from atum.app_claim_lifecycle_outbox outbox
  join atum.app_lifecycle_endpoints endpoint
    on endpoint.app_id = outbox.app_id
   and endpoint.app_version_id = outbox.app_version_id
   and endpoint.enabled
  join atum.apps app on app.id = outbox.app_id and app.status = 'active'
  join atum.app_versions version_entry
    on version_entry.id = outbox.app_version_id
   and version_entry.app_id = outbox.app_id
   and version_entry.status = 'approved'
   and version_entry.conformance_status = 'passed'
  where outbox.delivered_at is null and outbox.dead_lettered_at is null
    and outbox.signature is null and outbox.next_attempt_at <= clock_timestamp()
  order by outbox.next_attempt_at, outbox.id
  for update of outbox skip locked
  limit 1;
  if selected.id is null then return null; end if;

  if selected.payload ->> 'claim_id' is null
     or selected.payload ->> 'installation_id' is null
     or coalesce(selected.payload ->> 'pairwise_subject', '') !~ '^ps_[A-Za-z0-9_-]{43}$'
     or coalesce(selected.payload ->> 'external_account_ref_hash', '') !~ '^[A-Za-z0-9_-]{43}$' then
    raise exception 'invalid_app_lifecycle_outbox_payload' using errcode = '22023';
  end if;

  prepared_at := date_trunc('milliseconds', clock_timestamp());
  prepared_expires_at := prepared_at + interval '5 minutes';
  canonical := pg_catalog.jsonb_build_object(
    'profile', 'atum.app-lifecycle/1',
    'issuer', selected.issuer,
    'audience', selected.audience,
    'purpose', 'app_lifecycle',
    'operation', 'claim.redeemed',
    'app_id', selected.app_id,
    'app_version_id', selected.app_version_id,
    'protocol_version', 0,
    'key_id', target_key_id,
    'issued_at', to_char(prepared_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'expires_at', to_char(prepared_expires_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'event', pg_catalog.jsonb_build_object(
      'profile', 'atum.claims/1',
      'event_id', selected.event_id,
      'type', selected.event_type,
      'occurred_at', to_char(date_trunc('milliseconds', selected.occurred_at) at time zone 'UTC',
        'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
      'app_id', selected.app_id,
      'app_version_id', selected.app_version_id,
      'data', pg_catalog.jsonb_build_object(
        'claim_id', selected.payload ->> 'claim_id',
        'installation_id', selected.payload ->> 'installation_id',
        'pairwise_subject', selected.payload ->> 'pairwise_subject',
        'external_account_ref_hash', selected.payload ->> 'external_account_ref_hash'
      )
    )
  )::text;
  if octet_length(canonical) not between 1 and 16384 then
    raise exception 'app_lifecycle_payload_too_large' using errcode = '22023';
  end if;

  update atum.app_claim_lifecycle_outbox outbox
  set signing_key_id = target_key_id, payload_utf8 = canonical,
      issued_at = prepared_at, expires_at = prepared_expires_at
  where outbox.id = selected.id;

  return pg_catalog.jsonb_build_object(
    'outbox_id', selected.id,
    'event_id', selected.event_id,
    'key_id', target_key_id,
    'payload_utf8', canonical
  );
end;
$$;

create function atum.store_app_lifecycle_signature(
  target_outbox_id uuid,
  target_key_id text,
  exact_payload_utf8 text,
  target_signature text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  outbox atum.app_claim_lifecycle_outbox%rowtype;
  decoded bytea;
begin
  select * into outbox from atum.app_claim_lifecycle_outbox entry
  where entry.id = target_outbox_id for update;
  if outbox.id is null or outbox.delivered_at is not null or outbox.dead_lettered_at is not null
     or outbox.expires_at <= clock_timestamp() then
    raise exception 'app_lifecycle_envelope_not_signable' using errcode = '22023';
  end if;
  if outbox.signing_key_id is distinct from target_key_id
     or outbox.payload_utf8 is distinct from exact_payload_utf8 then
    raise exception 'app_lifecycle_payload_mismatch' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum.app_lifecycle_signing_keys key_entry
    where key_entry.key_id = target_key_id
      and (key_entry.state = 'signing'
        or (key_entry.state = 'verify_only' and key_entry.verify_until > clock_timestamp()))
  ) then
    raise exception 'unknown_app_lifecycle_signing_key' using errcode = '22023';
  end if;
  if target_signature is null or target_signature !~ '^[A-Za-z0-9_-]{86}$' then
    raise exception 'invalid_app_lifecycle_signature' using errcode = '22023';
  end if;
  begin
    decoded := decode(translate(target_signature, '-_', '+/') || '==', 'base64');
  exception when others then
    raise exception 'invalid_app_lifecycle_signature' using errcode = '22023';
  end;
  if octet_length(decoded) <> 64
     or rtrim(translate(replace(encode(decoded, 'base64'), E'\n', ''), '+/', '-_'), '=')
        <> target_signature then
    raise exception 'invalid_app_lifecycle_signature' using errcode = '22023';
  end if;
  if outbox.signature is not null then
    if outbox.signature = target_signature then return true; end if;
    raise exception 'app_lifecycle_signature_conflict' using errcode = '23505';
  end if;
  update atum.app_claim_lifecycle_outbox entry
  set signature = target_signature
  where entry.id = outbox.id;
  return true;
end;
$$;

-- The keyless worker leases a complete signed wire. The credential id is a
-- secret-manager lookup key only; raw bearer material is never stored here.
create function atum.claim_app_lifecycle_delivery(lease_seconds integer default 60)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  selected record;
  claimed_token uuid;
begin
  if lease_seconds is null or lease_seconds not between 15 and 300 then
    raise exception 'invalid_app_lifecycle_lease' using errcode = '22023';
  end if;

  -- A worker may disappear after taking the twelfth lease. Terminalize those
  -- rows before selecting new work so a crashed final attempt cannot remain an
  -- immortal queue head that only raises attempt-budget errors.
  with exhausted as materialized (
    select outbox.id, outbox.event_id, outbox.app_id, outbox.attempts,
           coalesce(outbox.last_error_code, 'lease_expired') as error_code
    from atum.app_claim_lifecycle_outbox outbox
    where outbox.delivered_at is null and outbox.dead_lettered_at is null
      and outbox.attempts >= 12
      and (outbox.lease_expires_at is null or outbox.lease_expires_at <= clock_timestamp())
    order by outbox.next_attempt_at, outbox.id
    for update skip locked
    limit 100
  ), recorded as (
    insert into atum.app_lifecycle_dead_letters (
      outbox_id, event_id, app_id, attempts, error_code
    )
    select exhausted.id, exhausted.event_id, exhausted.app_id,
           exhausted.attempts, exhausted.error_code
    from exhausted
    on conflict (outbox_id) do nothing
    returning outbox_id
  )
  update atum.app_claim_lifecycle_outbox outbox
  set dead_lettered_at = clock_timestamp(), lease_token = null, lease_expires_at = null,
      last_error_code = exhausted.error_code
  from exhausted
  where outbox.id = exhausted.id;

  select outbox.*, endpoint.delivery_url, endpoint.credential_id,
         app.slug as app_slug, credential.secret_hash as credential_secret_hash
  into selected
  from atum.app_claim_lifecycle_outbox outbox
  join atum.app_lifecycle_endpoints endpoint
    on endpoint.app_id = outbox.app_id and endpoint.app_version_id = outbox.app_version_id
   and endpoint.enabled
  join atum.apps app on app.id = outbox.app_id and app.status = 'active'
  join atum.app_versions version_entry
    on version_entry.id = outbox.app_version_id
   and version_entry.app_id = outbox.app_id
   and version_entry.status = 'approved'
   and version_entry.conformance_status = 'passed'
  join atum.app_service_credentials credential
    on credential.id = endpoint.credential_id and credential.app_id = outbox.app_id
   and credential.direction = 'platform_to_app'
   and credential.scopes @> array['lifecycle.deliver']::text[]
   and credential.not_before <= clock_timestamp()
   and (credential.expires_at is null or credential.expires_at > clock_timestamp())
   and credential.revoked_at is null
  where outbox.delivered_at is null and outbox.dead_lettered_at is null
    and outbox.signature is not null and outbox.expires_at > clock_timestamp()
    and outbox.attempts < 12
    and outbox.next_attempt_at <= clock_timestamp()
    and (outbox.lease_expires_at is null or outbox.lease_expires_at <= clock_timestamp())
  order by outbox.next_attempt_at, outbox.id
  for update of outbox skip locked
  limit 1;
  if selected.id is null then return null; end if;
  claimed_token := pg_catalog.gen_random_uuid();
  update atum.app_claim_lifecycle_outbox outbox
  set lease_token = claimed_token,
      lease_expires_at = clock_timestamp() + make_interval(secs => lease_seconds),
      attempts = outbox.attempts + 1
  where outbox.id = selected.id;

  return pg_catalog.jsonb_build_object(
    'outbox_id', selected.id,
    'lease_token', claimed_token,
    'delivery_url', selected.delivery_url,
    'app_slug', selected.app_slug,
    'credential_id', selected.credential_id,
    'credential_secret_hash', selected.credential_secret_hash,
    'wire', pg_catalog.jsonb_build_object(
      'profile', 'atum.app-lifecycle/1',
      'event_id', selected.event_id,
      'key_id', selected.signing_key_id,
      'signature', selected.signature,
      'payload_base64url', rtrim(translate(replace(
        encode(convert_to(selected.payload_utf8, 'UTF8'), 'base64'), E'\n', ''
      ), '+/', '-_'), '=')
    )
  );
end;
$$;

create function atum.settle_app_lifecycle_delivery(
  target_outbox_id uuid,
  target_lease_token uuid,
  delivered boolean,
  response_http_status integer,
  response_event_id uuid,
  response_digest text,
  failure_error_code text,
  retry_after_seconds integer default 30,
  failure_consumes_attempt boolean default true
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  outbox atum.app_claim_lifecycle_outbox%rowtype;
begin
  select * into outbox from atum.app_claim_lifecycle_outbox entry
  where entry.id = target_outbox_id for update;
  if outbox.id is null or outbox.lease_token is distinct from target_lease_token
     or outbox.lease_expires_at <= clock_timestamp()
     or outbox.delivered_at is not null or outbox.dead_lettered_at is not null then
    raise exception 'app_lifecycle_lease_not_owned' using errcode = '42501';
  end if;

  if delivered then
    if response_http_status not between 200 and 299
       or response_event_id is distinct from outbox.event_id
       or response_digest is null
       or response_digest <> lower(response_digest)
       or response_digest !~ '^[0-9a-f]{64}$'
       or failure_error_code is not null or not failure_consumes_attempt then
      raise exception 'invalid_app_lifecycle_receipt' using errcode = '22023';
    end if;
    insert into atum.app_lifecycle_delivery_receipts (
      outbox_id, event_id, app_id, http_status, response_digest
    ) values (
      outbox.id, outbox.event_id, outbox.app_id, response_http_status, response_digest
    );
    update atum.app_claim_lifecycle_outbox entry
    set delivered_at = clock_timestamp(), lease_token = null, lease_expires_at = null,
        last_error_code = null
    where entry.id = outbox.id;
    return 'delivered';
  end if;

  if response_http_status is not null or response_event_id is not null or response_digest is not null
     or failure_error_code is null or char_length(failure_error_code) not between 1 and 64
     or retry_after_seconds is null or retry_after_seconds not between 1 and 3600
     or failure_consumes_attempt is null
     or (not failure_consumes_attempt
       and failure_error_code not in ('credential_unavailable', 'endpoint_denied')) then
    raise exception 'invalid_app_lifecycle_failure' using errcode = '22023';
  end if;
  if failure_consumes_attempt and outbox.attempts >= 12 then
    insert into atum.app_lifecycle_dead_letters (
      outbox_id, event_id, app_id, attempts, error_code
    ) values (
      outbox.id, outbox.event_id, outbox.app_id, outbox.attempts, failure_error_code
    );
    update atum.app_claim_lifecycle_outbox entry
    set dead_lettered_at = clock_timestamp(), lease_token = null, lease_expires_at = null,
        last_error_code = failure_error_code
    where entry.id = outbox.id;
    return 'dead_lettered';
  end if;

  -- Every retry receives a fresh short-lived signed envelope. The stable event
  -- id preserves idempotency while avoiding delivery of an expired signature.
  update atum.app_claim_lifecycle_outbox entry
  set next_attempt_at = clock_timestamp() + make_interval(secs => retry_after_seconds),
      last_error_code = failure_error_code,
      attempts = case when failure_consumes_attempt
        then entry.attempts else greatest(entry.attempts - 1, 0) end,
      lease_token = null, lease_expires_at = null,
      signing_key_id = null, payload_utf8 = null, issued_at = null,
      expires_at = null, signature = null
  where entry.id = outbox.id;
  return 'retry_scheduled';
end;
$$;

revoke all on function atum.register_app_lifecycle_signing_key(text, text, integer)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum.assert_app_lifecycle_signing_key(text, text)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum.get_app_lifecycle_verification_keys()
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum.prepare_next_app_lifecycle_envelope(text)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum.store_app_lifecycle_signature(uuid, text, text, text)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum.claim_app_lifecycle_delivery(integer)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum.settle_app_lifecycle_delivery(uuid, uuid, boolean, integer, uuid, text, text, integer, boolean)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;

grant execute on function atum.assert_app_lifecycle_signing_key(text, text)
  to atum_lifecycle_signing_authority;
grant execute on function atum.prepare_next_app_lifecycle_envelope(text)
  to atum_lifecycle_signing_authority;
grant execute on function atum.store_app_lifecycle_signature(uuid, text, text, text)
  to atum_lifecycle_signing_authority;
grant execute on function atum.get_app_lifecycle_verification_keys() to service_role;
grant execute on function atum.claim_app_lifecycle_delivery(integer) to service_role;
grant execute on function atum.settle_app_lifecycle_delivery(uuid, uuid, boolean, integer, uuid, text, text, integer, boolean)
  to service_role;

-- New authority is deliberately dark after migration.
do $$
begin
  if exists (select 1 from atum.app_lifecycle_signing_keys)
     or exists (select 1 from atum.app_lifecycle_endpoints)
     or exists (select 1 from atum.app_lifecycle_delivery_receipts)
     or exists (select 1 from atum.app_lifecycle_dead_letters) then
    raise exception 'app_lifecycle_delivery_authority_must_start_empty';
  end if;
end;
$$;
