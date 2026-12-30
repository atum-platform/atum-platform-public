-- App launch authority (atum.app-launch/1, slice 1). Mints opaque launch
-- codes for the desktop, prepares exact platform-authored envelope bytes at
-- issuance, lets a separate key-holding worker sign them, and redeems the
-- code for the signed wire on behalf of an authenticated app.
--
-- The private Ed25519 launch key never enters Postgres or the shell. A new
-- NOLOGIN, NOINHERIT authority prepares nothing and reads nothing directly; it
-- can only assert its registered key, fetch the next prepared row, and store a
-- detached signature. The launch ring, role, signing domain, code table, and
-- audit are separate from the lifecycle authority in 0055: neither role can
-- execute the other's functions.
--
-- Everything starts dark: no keys, no endpoint declarations, no codes, every
-- app policy `disabled`, and no credential carrying the new inbound scope.

-- ---------------------------------------------------------------------------
-- 1. Scope vocabulary: `launch.redeem` is inbound-only.
-- ---------------------------------------------------------------------------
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
        'identity.claim.create', 'identity.claim.revoke',
        'launch.redeem'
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
        'identity.claim.create', 'identity.claim.revoke', 'launch.redeem'
      ]::text[])
      or
      (credential.direction = 'platform_to_app'
        and credential.scopes <@ array['invoke', 'lifecycle.deliver']::text[])
    )
    or cardinality(credential.scopes) <> (
      select count(distinct scope_value) from unnest(credential.scopes) scope_value
    )
  ) then
    raise exception 'invalid_existing_launch_credential_scope';
  end if;
  if exists (
    select 1 from atum.app_service_credentials credential
    where credential.scopes @> array['launch.redeem']::text[]
  ) then
    raise exception 'launch_redeem_scope_must_start_unused';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. Launch signing authority role and key ring (separate from lifecycle).
-- ---------------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'atum_launch_signing_authority') then
    create role atum_launch_signing_authority nologin noinherit;
  end if;
end;
$$;

grant usage on schema atum to atum_launch_signing_authority;

create table atum.app_launch_signing_keys (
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

create unique index app_launch_signing_keys_one_signing_idx
  on atum.app_launch_signing_keys ((state)) where state = 'signing';

alter table atum.app_launch_signing_keys enable row level security;
revoke all on atum.app_launch_signing_keys
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;

-- Key material may live in exactly one ring. The launch registration below
-- refuses lifecycle material; this forward replacement makes the lifecycle
-- registration refuse launch material, and both take one advisory lock so two
-- concurrent registrations cannot slip the same key past each other.
create or replace function atum.register_app_lifecycle_signing_key(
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
  perform pg_advisory_xact_lock(hashtextextended('atum.signing-keys', 0));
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
  if exists (
    select 1 from atum.app_launch_signing_keys key_entry where key_entry.public_key = decoded
  ) then
    raise exception 'app_lifecycle_key_collides_with_launch_ring' using errcode = '23505';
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

revoke all on function atum.register_app_lifecycle_signing_key(text, text, integer)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
grant execute on function atum.register_app_lifecycle_signing_key(text, text, integer) to service_role;

-- ---------------------------------------------------------------------------
-- 3. Launch policy and the version-bound launch declaration.
-- ---------------------------------------------------------------------------
alter table atum.apps
  add column launch_policy text not null default 'disabled'
  check (launch_policy in ('disabled', 'linked_only', 'active_member'));

-- CHECK constraints cannot contain subqueries, so the route-id set rule lives
-- in an immutable helper: 1..32 unique ids, each in the route-id grammar.
create function atum_private.app_launch_route_ids_valid(route_ids text[])
returns boolean
language sql
immutable
set search_path = ''
as $$
  select route_ids is not null
    and cardinality(route_ids) between 1 and 32
    and cardinality(route_ids) = cardinality(array(select distinct unnest(route_ids)))
    and not exists (
      select 1 from unnest(route_ids) route_id where route_id !~ '^[a-z][a-z0-9_-]{0,63}$'
    );
$$;

revoke all on function atum_private.app_launch_route_ids_valid(text[])
  from public, anon, authenticated, service_role;

-- One immutable declaration per approved version owns the launch path, the
-- routes that require a platform-minted session, and a digest of that
-- declaration. The manifest and issuance read the same row; the shell never
-- decides session eligibility on its own. Only `enabled` may change, and
-- enabling requires the exact current approved, conformant version.
create table atum.app_launch_endpoints (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  profile text not null default 'atum.app-launch/1' check (profile = 'atum.app-launch/1'),
  path text not null check (
    char_length(path) between 1 and 512
    and path ~ '^/(?:[A-Za-z0-9._~!$&''()*+,;=:@-]+(?:/[A-Za-z0-9._~!$&''()*+,;=:@-]+)*/?)?$'
    and path !~ '(^|/)\.\.?(/|$)'
  ),
  session_route_ids text[] not null check (atum_private.app_launch_route_ids_valid(session_route_ids)),
  declaration_digest text not null
    check (declaration_digest = lower(declaration_digest) and declaration_digest ~ '^[0-9a-f]{64}$'),
  enabled boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (app_version_id),
  unique (id, app_id),
  constraint app_launch_endpoints_version_binding_fk
    foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict
);

create function atum.guard_app_launch_endpoint()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    if row(new.id, new.app_id, new.app_version_id, new.profile, new.path,
           new.session_route_ids, new.declaration_digest, new.created_at)
       is distinct from
       row(old.id, old.app_id, old.app_version_id, old.profile, old.path,
           old.session_route_ids, old.declaration_digest, old.created_at) then
      raise exception 'app_launch_endpoint_declaration_is_immutable' using errcode = '22023';
    end if;
  end if;
  if new.enabled then
    if not exists (
      select 1
      from atum.apps app
      join atum.app_versions version_entry
        on version_entry.id = app.active_version_id
       and version_entry.app_id = app.id
      where app.id = new.app_id
        and app.status = 'active'
        and version_entry.id = new.app_version_id
        and version_entry.status = 'approved'
        and version_entry.conformance_status = 'passed'
    ) then
      raise exception 'app_launch_endpoint_requires_active_approved_version' using errcode = '22023';
    end if;
  end if;
  new.updated_at := now();
  return new;
end;
$$;

create trigger app_launch_endpoints_guard
  before insert or update on atum.app_launch_endpoints
  for each row execute function atum.guard_app_launch_endpoint();

alter table atum.app_launch_endpoints enable row level security;
revoke all on atum.app_launch_endpoints
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.guard_app_launch_endpoint()
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;

-- ---------------------------------------------------------------------------
-- 4. Launch codes, frozen redemptions, and content-free events.
-- ---------------------------------------------------------------------------
create table atum.app_launch_codes (
  id uuid primary key default gen_random_uuid(),
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid not null,
  user_id uuid not null references auth.users (id) on delete restrict,
  installation_id uuid not null,
  pairwise_subject text not null check (pairwise_subject ~ '^ps_[A-Za-z0-9_-]{43}$'),
  link_state text not null check (link_state in ('linked', 'shadow')),
  link_epoch integer check (link_epoch between 1 and 2147483647),
  route_id text not null check (route_id ~ '^[a-z][a-z0-9_-]{0,63}$'),
  -- SHA-256 of the raw code. The raw code exists only in the issuing request's
  -- memory and the launch URL, never in this row. Nulled once terminal.
  code_hash text unique
    check (code_hash is null or (code_hash = lower(code_hash) and code_hash ~ '^[0-9a-f]{64}$')),
  desktop_generation integer not null check (desktop_generation between 0 and 2147483647),
  signing_key_id text not null references atum.app_launch_signing_keys (key_id) on delete restrict,
  payload_utf8 text not null check (octet_length(payload_utf8) between 1 and 4096),
  signature text check (signature is null or signature ~ '^[A-Za-z0-9_-]{86}$'),
  state text not null default 'prepared'
    check (state in ('prepared', 'signed', 'redeemed', 'expired', 'invalidated')),
  issued_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  signed_at timestamptz,
  redeemed_at timestamptz,
  expired_at timestamptz,
  invalidated_at timestamptz,
  invalidation_reason text
    check (invalidation_reason is null
      or invalidation_reason in ('malformed_payload', 'operator', 'suspected_compromise', 'endpoint_disabled')),
  check (expires_at > issued_at and expires_at <= issued_at + interval '60 seconds'),
  check (
    (link_state = 'linked' and link_epoch is not null)
    or (link_state = 'shadow' and link_epoch is null)
  ),
  check (
    (state = 'prepared' and signature is null and signed_at is null and redeemed_at is null
      and expired_at is null and invalidated_at is null and invalidation_reason is null
      and code_hash is not null)
    or (state = 'signed' and signature is not null and signed_at is not null and redeemed_at is null
      and expired_at is null and invalidated_at is null and invalidation_reason is null
      and code_hash is not null)
    or (state = 'redeemed' and signature is not null and signed_at is not null and redeemed_at is not null
      and expired_at is null and invalidated_at is null and invalidation_reason is null
      and code_hash is null)
    or (state = 'expired' and redeemed_at is null and expired_at is not null
      and invalidated_at is null and invalidation_reason is null and code_hash is null)
    or (state = 'invalidated' and redeemed_at is null and expired_at is null
      and invalidated_at is not null and invalidation_reason is not null and code_hash is null)
  ),
  constraint app_launch_codes_version_binding_fk
    foreign key (app_version_id, app_id)
    references atum.app_versions (id, app_id) on delete restrict,
  constraint app_launch_codes_installation_binding_fk
    foreign key (installation_id, app_id)
    references atum.app_installations (id, app_id) on delete restrict
);

create index app_launch_codes_pending_sign_idx
  on atum.app_launch_codes (issued_at, id)
  where state = 'prepared';
create index app_launch_codes_live_expiry_idx
  on atum.app_launch_codes (expires_at)
  where state in ('prepared', 'signed');
create index app_launch_codes_user_app_idx
  on atum.app_launch_codes (user_id, app_id, issued_at);

create table atum.app_launch_redemptions (
  launch_id uuid primary key references atum.app_launch_codes (id) on delete restrict,
  app_id uuid not null references atum.apps (id) on delete restrict,
  idempotency_key uuid not null,
  request_digest text not null
    check (request_digest = lower(request_digest) and request_digest ~ '^[0-9a-f]{64}$'),
  -- The exact five-key wire returned to the app, frozen so a replay with the
  -- same idempotency tuple receives identical bytes.
  response_wire_utf8 text not null check (octet_length(response_wire_utf8) between 1 and 8192),
  redeemed_at timestamptz not null default clock_timestamp(),
  unique (app_id, idempotency_key)
);

create table atum.app_launch_events (
  id bigint generated always as identity primary key,
  launch_id uuid references atum.app_launch_codes (id) on delete restrict,
  app_id uuid not null references atum.apps (id) on delete restrict,
  app_version_id uuid,
  route_id text check (route_id is null or route_id ~ '^[a-z][a-z0-9_-]{0,63}$'),
  key_id text check (key_id is null or key_id ~ '^[!-~]{1,128}$'),
  kind text not null check (kind in (
    'issued', 'signed', 'quarantined', 'redeemed', 'replayed', 'expired', 'invalidated'
  )),
  latency_ms integer check (latency_ms is null or latency_ms between 0 and 2147483647),
  occurred_at timestamptz not null default clock_timestamp()
);

create index app_launch_events_app_kind_idx
  on atum.app_launch_events (app_id, kind, occurred_at);

alter table atum.app_launch_codes enable row level security;
alter table atum.app_launch_redemptions enable row level security;
alter table atum.app_launch_events enable row level security;
revoke all on atum.app_launch_codes, atum.app_launch_redemptions, atum.app_launch_events
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;

-- ---------------------------------------------------------------------------
-- 5. Key registration and verification (ports of the lifecycle trio).
-- ---------------------------------------------------------------------------
create function atum.register_app_launch_signing_key(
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
    raise exception 'invalid_app_launch_signing_key' using errcode = '22023';
  end if;
  begin
    decoded := decode(translate(target_public_key, '-_', '+/') || '=', 'base64');
  exception when others then
    raise exception 'invalid_app_launch_signing_key' using errcode = '22023';
  end;
  if octet_length(decoded) <> 32
     or rtrim(translate(replace(encode(decoded, 'base64'), E'\n', ''), '+/', '-_'), '=')
        <> target_public_key then
    raise exception 'invalid_app_launch_signing_key' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.signing-keys', 0));
  if exists (
    select 1 from atum.app_launch_signing_keys key_entry
    where key_entry.key_id = target_key_id and key_entry.public_key <> decoded
  ) then
    raise exception 'app_launch_key_id_conflict' using errcode = '23505';
  end if;
  if exists (
    select 1 from atum.app_launch_signing_keys key_entry
    where key_entry.key_id = target_key_id and key_entry.state = 'retired'
  ) then
    raise exception 'app_launch_signing_key_retired' using errcode = '42501';
  end if;
  -- A launch key must never be a lifecycle key: same public material in both
  -- rings would collapse the separation the two roles exist to hold.
  if exists (
    select 1 from atum.app_lifecycle_signing_keys key_entry where key_entry.public_key = decoded
  ) then
    raise exception 'app_launch_key_collides_with_lifecycle_ring' using errcode = '23505';
  end if;

  update atum.app_launch_signing_keys key_entry
  set state = 'retired', verify_until = null, retired_at = clock_timestamp()
  where key_entry.state = 'verify_only' and key_entry.verify_until <= clock_timestamp();
  update atum.app_launch_signing_keys key_entry
  set state = 'verify_only',
      verify_until = clock_timestamp() + make_interval(secs => verification_overlap_seconds),
      retired_at = null
  where key_entry.state = 'signing' and key_entry.key_id <> target_key_id;
  insert into atum.app_launch_signing_keys (key_id, public_key, state)
  values (target_key_id, decoded, 'signing')
  on conflict (key_id) do update
    set state = 'signing', verify_until = null, retired_at = null;
  return true;
end;
$$;

create function atum.assert_app_launch_signing_key(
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
  if target_key_id is null or target_public_key is null
     or target_public_key !~ '^[A-Za-z0-9_-]{43}$' then
    raise exception 'invalid_app_launch_signing_key' using errcode = '22023';
  end if;
  decoded := decode(translate(target_public_key, '-_', '+/') || '=', 'base64');
  -- The current signer, or a predecessor still inside its verification
  -- overlap: a predecessor worker may restart during the drain window and
  -- must still find its own key. Exact public-key match is always required.
  if not exists (
    select 1 from atum.app_launch_signing_keys key_entry
    where key_entry.key_id = target_key_id
      and key_entry.public_key = decoded
      and (key_entry.state = 'signing'
        or (key_entry.state = 'verify_only' and key_entry.verify_until > clock_timestamp()))
  ) then
    raise exception 'unknown_app_launch_signing_key' using errcode = '22023';
  end if;
  return true;
end;
$$;

create function atum.get_app_launch_verification_keys()
returns table (key_id text, public_key_base64url text, state text, verify_until timestamptz)
language sql
security definer
set search_path = ''
as $$
  select
    key_entry.key_id,
    rtrim(translate(replace(encode(key_entry.public_key, 'base64'), E'\n', ''), '+/', '-_'), '='),
    key_entry.state,
    key_entry.verify_until
  from atum.app_launch_signing_keys key_entry
  where key_entry.state = 'signing'
     or (key_entry.state = 'verify_only' and key_entry.verify_until > clock_timestamp())
  order by key_entry.state, key_entry.key_id;
$$;

-- ---------------------------------------------------------------------------
-- 6. Policy and declaration configuration (service-only).
-- ---------------------------------------------------------------------------
create function atum.configure_app_launch_policy(target_app_id uuid, target_policy text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if target_app_id is null or target_policy not in ('disabled', 'linked_only', 'active_member') then
    raise exception 'app_launch_invalid_policy' using errcode = '22023';
  end if;
  update atum.apps app set launch_policy = target_policy where app.id = target_app_id;
  if not found then raise exception 'app_launch_app_unavailable' using errcode = '55000'; end if;
  return true;
end;
$$;

-- The digest is over the canonical declaration bytes the platform itself
-- authors, so a registered declaration can be compared byte-for-byte with the
-- provider's published declaration later.
create function atum.app_launch_declaration_digest(
  target_app_id uuid,
  target_app_version_id uuid,
  target_path text,
  target_session_route_ids text[]
)
returns text
language sql
stable
set search_path = ''
as $$
  select encode(sha256(convert_to(pg_catalog.jsonb_build_object(
    'app_id', target_app_id,
    'app_version_id', target_app_version_id,
    'path', target_path,
    'profile', 'atum.app-launch/1',
    'session_route_ids', pg_catalog.to_jsonb(target_session_route_ids)
  )::text, 'UTF8')), 'hex');
$$;

create function atum.register_app_launch_endpoint(
  target_app_id uuid,
  target_app_version_id uuid,
  target_path text,
  target_session_route_ids text[],
  target_declaration_digest text
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  endpoint_id uuid;
begin
  if target_declaration_digest is distinct from atum.app_launch_declaration_digest(
       target_app_id, target_app_version_id, target_path, target_session_route_ids) then
    raise exception 'app_launch_declaration_digest_mismatch' using errcode = '22023';
  end if;
  insert into atum.app_launch_endpoints (
    app_id, app_version_id, path, session_route_ids, declaration_digest
  ) values (
    target_app_id, target_app_version_id, target_path, target_session_route_ids, target_declaration_digest
  )
  returning id into endpoint_id;
  return endpoint_id;
end;
$$;

create function atum.set_app_launch_endpoint_enabled(target_endpoint_id uuid, target_enabled boolean)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if target_endpoint_id is null or target_enabled is null then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;
  update atum.app_launch_endpoints entry
  set enabled = target_enabled
  where entry.id = target_endpoint_id;
  if not found then raise exception 'app_launch_endpoint_unavailable' using errcode = '55000'; end if;
  return true;
end;
$$;

-- The manifest's launch declaration for one member-visible app. Returns null
-- when the app has no enabled declaration for its current active version.
create function atum.app_launch_declaration(target_app_id uuid)
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select pg_catalog.jsonb_build_object(
    'endpoint_id', endpoint.id,
    'app_version_id', endpoint.app_version_id,
    'profile', endpoint.profile,
    'path', endpoint.path,
    'session_route_ids', pg_catalog.to_jsonb(endpoint.session_route_ids),
    'declaration_digest', endpoint.declaration_digest
  )
  from atum.apps app
  join atum.app_launch_endpoints endpoint
    on endpoint.app_id = app.id
   and endpoint.app_version_id = app.active_version_id
   and endpoint.enabled
  join atum.app_versions version_entry
    on version_entry.id = endpoint.app_version_id
   and version_entry.app_id = app.id
   and version_entry.status = 'approved'
   and version_entry.conformance_status = 'passed'
  where app.id = target_app_id and app.status = 'active';
$$;

-- ---------------------------------------------------------------------------
-- 7. Issuance: one transaction, fail closed, envelope bytes authored here.
-- ---------------------------------------------------------------------------
-- Exactly the protocol's canonical origin grammar: lowercase ASCII labels with
-- a letter-initial final label, optional port 1..65535 excluding 443, optional
-- single trailing slash.
create function atum_private.app_launch_origin_valid(candidate text)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  port_text text;
begin
  if candidate is null or octet_length(candidate) > 2048
     or candidate !~ '^https://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?(?::[1-9][0-9]{0,4})?/?$' then
    return false;
  end if;
  port_text := substring(candidate from ':([1-9][0-9]{0,4})/?$');
  if port_text is not null and (port_text::integer > 65535 or port_text::integer = 443) then
    return false;
  end if;
  return true;
end;
$$;

create function atum_private.record_app_launch_event(
  target_launch_id uuid,
  target_app_id uuid,
  target_app_version_id uuid,
  target_route_id text,
  target_key_id text,
  target_kind text,
  target_latency_ms integer
)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into atum.app_launch_events (
    launch_id, app_id, app_version_id, route_id, key_id, kind, latency_ms
  ) values (
    target_launch_id, target_app_id, target_app_version_id, target_route_id,
    target_key_id, target_kind, target_latency_ms
  );
$$;

create function atum_private.observe_app_launch_code_expiry(target_launch_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  code atum.app_launch_codes%rowtype;
begin
  select * into code from atum.app_launch_codes entry
  where entry.id = target_launch_id for update;
  if code.id is null then return null; end if;
  if code.state in ('prepared', 'signed') and code.expires_at <= clock_timestamp() then
    update atum.app_launch_codes entry
    set state = 'expired', code_hash = null, expired_at = clock_timestamp()
    where entry.id = code.id;
    perform atum_private.record_app_launch_event(
      code.id, code.app_id, code.app_version_id, code.route_id, code.signing_key_id, 'expired', null
    );
    return 'expired';
  end if;
  return code.state;
end;
$$;

create function atum.issue_app_launch_code(
  target_user_id uuid,
  target_app_id uuid,
  target_route_id text,
  target_desktop_generation integer,
  candidate_code_hash text,
  target_issuer text,
  target_audience text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  app atum.apps%rowtype;
  declaration jsonb;
  link jsonb;
  signing_key text;
  launch_id uuid;
  issued timestamptz;
  expires timestamptz;
  canonical text;
begin
  if target_user_id is null or target_app_id is null
     or target_route_id is null or target_route_id !~ '^[a-z][a-z0-9_-]{0,63}$'
     or target_desktop_generation is null or target_desktop_generation not between 0 and 2147483647
     or candidate_code_hash is null or candidate_code_hash !~ '^[0-9a-f]{64}$'
     or not atum_private.app_launch_origin_valid(target_issuer)
     or not atum_private.app_launch_origin_valid(target_audience) then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;

  perform atum_private.require_active_account_membership(target_user_id);

  -- Take the identity lock every link, unlink, and merge path takes, then the
  -- launch lock, so an unlink cannot commit between reading the link state
  -- and inserting the code; the launch lock keeps a burst from minting
  -- parallel codes.
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.launch:' || target_app_id::text || ':' || target_user_id::text, 0
  ));

  select * into app from atum.apps entry where entry.id = target_app_id for share;
  if app.id is null or app.status <> 'active' or app.active_version_id is null then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  -- Slice 1 is Moon only. The seeded Moon identity is the only app whose
  -- declaration and policy may mint a code; Andy waits for a database-owned
  -- launch cohort, and no other app is a launch provider yet.
  if app.id <> '00000000-0000-4000-8000-000000000002'::uuid or app.slug <> 'moon' then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  if app.launch_policy = 'disabled' then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  -- Slice 1 is linked-only. `active_member` (just-in-time shadow subjects) is
  -- a later slice; refusing it here keeps the RPC honest about what it mints.
  if app.launch_policy <> 'linked_only' then
    raise exception 'app_launch_policy_unsupported' using errcode = '55000';
  end if;

  declaration := atum.app_launch_declaration(target_app_id);
  if declaration is null then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  if not (declaration -> 'session_route_ids') ? target_route_id then
    raise exception 'app_launch_route_unknown' using errcode = '22023';
  end if;

  -- Exactly one active launch key, locked for this transaction, so the
  -- envelope's key_id is stable by the time the signer reads the row.
  select key_entry.key_id into signing_key
  from atum.app_launch_signing_keys key_entry
  where key_entry.state = 'signing'
  for update;
  if signing_key is null then
    raise exception 'app_launch_signing_key_unavailable' using errcode = '55000';
  end if;

  link := atum_private.app_link_state(target_user_id, target_app_id);
  if link ->> 'state' = 'unavailable' and link ->> 'reason' = 'membership_inactive' then
    raise exception 'account_membership_inactive' using errcode = '42501';
  end if;
  if link ->> 'state' = 'never_linked' then
    raise exception 'app_launch_not_linked' using errcode = '42501';
  end if;
  if link ->> 'state' = 'unlinked' then
    raise exception 'app_launch_unlinked' using errcode = '42501';
  end if;
  if link ->> 'state' <> 'linked' then
    raise exception 'app_launch_link_unavailable' using errcode = '55000';
  end if;
  -- Re-assert the settled link under lock: the exact active link row, the
  -- installation and subject binding to this member and app, and the epoch
  -- the state projection reported.
  if not exists (
    select 1 from atum.app_installations installation
    join atum.app_subjects subject on subject.id = installation.subject_id
    join atum.app_account_links account_link
      on account_link.installation_id = installation.id
     and account_link.app_id = installation.app_id
     and account_link.authority_state = 'active'
    where installation.id = (link ->> 'installation_id')::uuid
      and installation.app_id = target_app_id
      and installation.user_id = target_user_id
      and installation.status = 'active'
      and installation.link_epoch = (link ->> 'link_epoch')::integer
      and subject.subject_token = link ->> 'pairwise_subject'
      and subject.status = 'active'
    for share of installation, account_link
  ) then
    raise exception 'app_launch_link_unavailable' using errcode = '55000';
  end if;

  launch_id := gen_random_uuid();
  issued := date_trunc('milliseconds', clock_timestamp());
  expires := issued + interval '60 seconds';
  canonical := pg_catalog.jsonb_build_object(
    'app_id', target_app_id,
    'app_version_id', (declaration ->> 'app_version_id')::uuid,
    'audience', target_audience,
    'expires_at', to_char(expires at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'issued_at', to_char(issued at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'issuer', target_issuer,
    'key_id', signing_key,
    'launch', pg_catalog.jsonb_build_object(
      'launch_id', launch_id,
      'route_id', target_route_id
    ),
    'operation', 'session.create',
    'profile', 'atum.app-launch/1',
    'protocol_version', 0,
    'purpose', 'app_launch',
    'subject', pg_catalog.jsonb_build_object(
      'installation_id', (link ->> 'installation_id')::uuid,
      'link_epoch', (link ->> 'link_epoch')::integer,
      'link_state', 'linked',
      'pairwise_subject', link ->> 'pairwise_subject'
    )
  )::text;
  if octet_length(canonical) not between 1 and 4096 then
    raise exception 'app_launch_payload_too_large' using errcode = '22023';
  end if;

  insert into atum.app_launch_codes (
    id, app_id, app_version_id, user_id, installation_id, pairwise_subject,
    link_state, link_epoch, route_id, code_hash, desktop_generation,
    signing_key_id, payload_utf8, state, issued_at, expires_at
  ) values (
    launch_id, target_app_id, (declaration ->> 'app_version_id')::uuid, target_user_id,
    (link ->> 'installation_id')::uuid, link ->> 'pairwise_subject',
    'linked', (link ->> 'link_epoch')::integer, target_route_id, candidate_code_hash,
    target_desktop_generation, signing_key, canonical, 'prepared', issued, expires
  );
  perform atum_private.record_app_launch_event(
    launch_id, target_app_id, (declaration ->> 'app_version_id')::uuid, target_route_id,
    signing_key, 'issued', null
  );

  return pg_catalog.jsonb_build_object(
    'launch_id', launch_id,
    'path', declaration ->> 'path',
    'expires_at', to_char(expires at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- 8. Signing seam: the key-holding worker prepares nothing and stores only a
--    detached signature over the exact bytes it was handed.
-- ---------------------------------------------------------------------------
create function atum.prepare_next_app_launch_envelope(target_key_id text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  selected atum.app_launch_codes%rowtype;
begin
  -- The current signer, or a predecessor still inside its verification
  -- overlap, may fetch rows bound to its own key. New issuance binds only the
  -- current key, so the predecessor queue drains and then goes quiet.
  if not exists (
    select 1 from atum.app_launch_signing_keys key_entry
    where key_entry.key_id = target_key_id
      and (key_entry.state = 'signing'
        or (key_entry.state = 'verify_only' and key_entry.verify_until > clock_timestamp()))
  ) then
    raise exception 'unknown_app_launch_signing_key' using errcode = '22023';
  end if;

  -- Expired unsigned rows are terminalised here so they never reach a signer.
  update atum.app_launch_codes entry
  set state = 'expired', code_hash = null, expired_at = clock_timestamp()
  where entry.state = 'prepared' and entry.expires_at <= clock_timestamp();

  select * into selected
  from atum.app_launch_codes entry
  where entry.state = 'prepared'
    and entry.signing_key_id = target_key_id
  order by entry.issued_at, entry.id
  for update skip locked
  limit 1;
  if selected.id is null then return null; end if;

  return pg_catalog.jsonb_build_object(
    'launch_id', selected.id,
    'key_id', target_key_id,
    'payload_utf8', selected.payload_utf8
  );
end;
$$;

create function atum.store_app_launch_signature(
  target_launch_id uuid,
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
  code atum.app_launch_codes%rowtype;
  decoded bytea;
begin
  select * into code from atum.app_launch_codes entry
  where entry.id = target_launch_id for update;
  if code.id is null or code.state <> 'prepared' or code.expires_at <= clock_timestamp() then
    raise exception 'app_launch_envelope_not_signable' using errcode = '22023';
  end if;
  if code.signing_key_id is distinct from target_key_id
     or code.payload_utf8 is distinct from exact_payload_utf8 then
    raise exception 'app_launch_payload_mismatch' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum.app_launch_signing_keys key_entry
    where key_entry.key_id = target_key_id
      and (key_entry.state = 'signing'
        or (key_entry.state = 'verify_only' and key_entry.verify_until > clock_timestamp()))
  ) then
    raise exception 'unknown_app_launch_signing_key' using errcode = '22023';
  end if;
  if target_signature is null or target_signature !~ '^[A-Za-z0-9_-]{86}$' then
    raise exception 'invalid_app_launch_signature' using errcode = '22023';
  end if;
  begin
    decoded := decode(translate(target_signature, '-_', '+/') || '==', 'base64');
  exception when others then
    raise exception 'invalid_app_launch_signature' using errcode = '22023';
  end;
  if octet_length(decoded) <> 64
     or rtrim(translate(replace(encode(decoded, 'base64'), E'\n', ''), '+/', '-_'), '=')
        <> target_signature then
    raise exception 'invalid_app_launch_signature' using errcode = '22023';
  end if;

  update atum.app_launch_codes entry
  set state = 'signed', signature = target_signature, signed_at = clock_timestamp()
  where entry.id = code.id;
  perform atum_private.record_app_launch_event(
    code.id, code.app_id, code.app_version_id, code.route_id, target_key_id, 'signed',
    greatest(0, least(2147483647,
      (extract(epoch from clock_timestamp() - code.issued_at) * 1000)::bigint))::integer
  );
  return true;
end;
$$;

-- A signer that cannot parse or sign a prepared row quarantines it so one bad
-- row cannot block the queue. The row keeps its bytes for diagnosis; its code
-- is destroyed.
create function atum.quarantine_app_launch_envelope(target_launch_id uuid, target_key_id text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  code atum.app_launch_codes%rowtype;
begin
  select * into code from atum.app_launch_codes entry
  where entry.id = target_launch_id for update;
  if code.id is null or code.state <> 'prepared' or code.signing_key_id is distinct from target_key_id then
    raise exception 'app_launch_envelope_not_signable' using errcode = '22023';
  end if;
  update atum.app_launch_codes entry
  set state = 'invalidated', code_hash = null, invalidated_at = clock_timestamp(),
      invalidation_reason = 'malformed_payload'
  where entry.id = code.id;
  perform atum_private.record_app_launch_event(
    code.id, code.app_id, code.app_version_id, code.route_id, target_key_id, 'quarantined', null
  );
  return true;
end;
$$;

-- ---------------------------------------------------------------------------
-- 9. Redemption: authenticated app id only; the row binds the version.
-- ---------------------------------------------------------------------------
create function atum.redeem_app_launch_code(
  target_app_id uuid,
  candidate_code_hash text,
  stable_idempotency_key uuid,
  canonical_request_digest text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  code atum.app_launch_codes%rowtype;
  existing atum.app_launch_redemptions%rowtype;
  observed text;
  wire text;
begin
  if target_app_id is null
     or candidate_code_hash is null or candidate_code_hash !~ '^[0-9a-f]{64}$'
     or stable_idempotency_key is null
     or canonical_request_digest is null or canonical_request_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;

  -- Fixed lock order: the idempotency tuple first, so two different codes
  -- presented under one key serialise into replay-or-invalid rather than a
  -- unique-constraint race; then the code itself, so one code has one winner.
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.launch-redeem-key:' || target_app_id::text || ':' || stable_idempotency_key::text, 0));
  perform pg_advisory_xact_lock(hashtextextended('atum.launch-redeem:' || candidate_code_hash, 0));

  -- Replay first: a redeemed row has no code hash any more, so the frozen
  -- redemption is the only way back to it.
  select redemption.* into existing
  from atum.app_launch_redemptions redemption
  where redemption.app_id = target_app_id
    and redemption.idempotency_key = stable_idempotency_key;
  if existing.launch_id is not null then
    if existing.request_digest = canonical_request_digest then
      perform atum_private.record_app_launch_event(
        existing.launch_id, target_app_id, null, null, null, 'replayed', null
      );
      return pg_catalog.jsonb_build_object('outcome', 'redeemed', 'replay', true, 'wire', existing.response_wire_utf8::jsonb);
    end if;
    -- Same idempotency key, different request: not a replay and never a
    -- second redemption. The app-facing error class matches an unknown code.
    return pg_catalog.jsonb_build_object('outcome', 'invalid');
  end if;

  -- From here `invalid` is returned rather than raised so that the expiry
  -- observation persists when a stale code is presented.
  select * into code from atum.app_launch_codes entry
  where entry.code_hash = candidate_code_hash for update;
  if code.id is null or code.app_id <> target_app_id then
    return pg_catalog.jsonb_build_object('outcome', 'invalid');
  end if;
  observed := atum_private.observe_app_launch_code_expiry(code.id);
  if observed = 'prepared' then
    raise exception 'app_launch_signature_pending' using errcode = '55000';
  end if;
  if observed <> 'signed' then
    return pg_catalog.jsonb_build_object('outcome', 'invalid');
  end if;

  wire := pg_catalog.jsonb_build_object(
    'profile', 'atum.app-launch/1',
    'launch_id', code.id,
    'key_id', code.signing_key_id,
    'signature', code.signature,
    'payload_base64url', rtrim(translate(
      replace(encode(convert_to(code.payload_utf8, 'UTF8'), 'base64'), E'\n', ''), '+/', '-_'), '=')
  )::text;

  update atum.app_launch_codes entry
  set state = 'redeemed', code_hash = null, redeemed_at = clock_timestamp()
  where entry.id = code.id;
  insert into atum.app_launch_redemptions (
    launch_id, app_id, idempotency_key, request_digest, response_wire_utf8
  ) values (
    code.id, target_app_id, stable_idempotency_key, canonical_request_digest, wire
  );
  perform atum_private.record_app_launch_event(
    code.id, code.app_id, code.app_version_id, code.route_id, code.signing_key_id, 'redeemed',
    greatest(0, least(2147483647,
      (extract(epoch from clock_timestamp() - code.issued_at) * 1000)::bigint))::integer
  );
  return pg_catalog.jsonb_build_object('outcome', 'redeemed', 'replay', false, 'wire', wire::jsonb);
end;
$$;

-- ---------------------------------------------------------------------------
-- 10. Expiry sweep, emergency invalidation, operational aggregates.
-- ---------------------------------------------------------------------------
-- Server-owned "is this code waiting for its signature" state, read by the
-- redemption route to decide which budget a presentation draws on. Only a
-- prepared, unexpired row for the authenticated app counts; unknown, expired,
-- signed, or foreign codes are not pending and draw on the general budgets.
create function atum.app_launch_code_pending(
  target_app_id uuid,
  candidate_code_hash text
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from atum.app_launch_codes entry
    where entry.code_hash = candidate_code_hash
      and entry.app_id = target_app_id
      and entry.state = 'prepared'
      and entry.expires_at > now()
  );
$$;

create function atum.expire_app_launch_codes(bounded_limit integer default 200)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  expired_count integer := 0;
  target record;
begin
  if bounded_limit is null or bounded_limit not between 1 and 1000 then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;
  for target in
    select entry.id from atum.app_launch_codes entry
    where entry.state in ('prepared', 'signed') and entry.expires_at <= clock_timestamp()
    order by entry.expires_at
    limit bounded_limit
  loop
    if atum_private.observe_app_launch_code_expiry(target.id) = 'expired' then
      expired_count := expired_count + 1;
    end if;
  end loop;
  update atum.app_launch_signing_keys key_entry
  set state = 'retired', verify_until = null, retired_at = clock_timestamp()
  where key_entry.state = 'verify_only' and key_entry.verify_until <= clock_timestamp();
  return expired_count;
end;
$$;

create function atum.invalidate_outstanding_app_launch_codes(target_app_id uuid, target_reason text)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  affected integer;
begin
  if target_app_id is null or target_reason not in ('operator', 'suspected_compromise', 'endpoint_disabled') then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;
  with invalidated as (
    update atum.app_launch_codes entry
    set state = 'invalidated', code_hash = null, invalidated_at = clock_timestamp(),
        invalidation_reason = target_reason
    where entry.app_id = target_app_id and entry.state in ('prepared', 'signed')
    returning entry.id, entry.app_version_id, entry.route_id, entry.signing_key_id
  )
  insert into atum.app_launch_events (launch_id, app_id, app_version_id, route_id, key_id, kind)
  select invalidated.id, target_app_id, invalidated.app_version_id, invalidated.route_id,
         invalidated.signing_key_id, 'invalidated'
  from invalidated;
  get diagnostics affected = row_count;
  return affected;
end;
$$;

create function atum.app_launch_operational_aggregates()
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select pg_catalog.jsonb_build_object(
    'prepared', (select count(*) from atum.app_launch_codes where state = 'prepared'),
    'signed', (select count(*) from atum.app_launch_codes where state = 'signed'),
    'oldest_prepared_age_ms', (
      select coalesce((extract(epoch from clock_timestamp() - min(issued_at)) * 1000)::bigint, 0)
      from atum.app_launch_codes where state = 'prepared'
    ),
    'signing_keys', (select count(*) from atum.app_launch_signing_keys where state = 'signing'),
    'redeemed_last_hour', (
      select count(*) from atum.app_launch_events
      where kind = 'redeemed' and occurred_at > clock_timestamp() - interval '1 hour'
    ),
    'expired_last_hour', (
      select count(*) from atum.app_launch_events
      where kind = 'expired' and occurred_at > clock_timestamp() - interval '1 hour'
    )
  );
$$;

-- ---------------------------------------------------------------------------
-- 11. Privilege matrix.
-- ---------------------------------------------------------------------------
revoke all on function atum.register_app_launch_signing_key(text, text, integer)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.assert_app_launch_signing_key(text, text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.get_app_launch_verification_keys()
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.configure_app_launch_policy(uuid, text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.app_launch_declaration_digest(uuid, uuid, text, text[])
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.app_launch_code_pending(uuid, text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum_private.app_launch_origin_valid(text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.register_app_launch_endpoint(uuid, uuid, text, text[], text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.set_app_launch_endpoint_enabled(uuid, boolean)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.app_launch_declaration(uuid)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum_private.record_app_launch_event(uuid, uuid, uuid, text, text, text, integer)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum_private.observe_app_launch_code_expiry(uuid)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.issue_app_launch_code(uuid, uuid, text, integer, text, text, text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.prepare_next_app_launch_envelope(text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.store_app_launch_signature(uuid, text, text, text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.quarantine_app_launch_envelope(uuid, text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.redeem_app_launch_code(uuid, text, uuid, text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.expire_app_launch_codes(integer)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.invalidate_outstanding_app_launch_codes(uuid, text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.app_launch_operational_aggregates()
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;

grant execute on function atum.assert_app_launch_signing_key(text, text)
  to atum_launch_signing_authority;
grant execute on function atum.prepare_next_app_launch_envelope(text)
  to atum_launch_signing_authority;
grant execute on function atum.store_app_launch_signature(uuid, text, text, text)
  to atum_launch_signing_authority;
grant execute on function atum.quarantine_app_launch_envelope(uuid, text)
  to atum_launch_signing_authority;

grant execute on function atum.register_app_launch_signing_key(text, text, integer) to service_role;
grant execute on function atum.get_app_launch_verification_keys() to service_role;
grant execute on function atum.configure_app_launch_policy(uuid, text) to service_role;
grant execute on function atum.app_launch_declaration_digest(uuid, uuid, text, text[]) to service_role;
grant execute on function atum.app_launch_code_pending(uuid, text) to service_role;
grant execute on function atum.register_app_launch_endpoint(uuid, uuid, text, text[], text) to service_role;
grant execute on function atum.set_app_launch_endpoint_enabled(uuid, boolean) to service_role;
grant execute on function atum.app_launch_declaration(uuid) to service_role;
grant execute on function atum.issue_app_launch_code(uuid, uuid, text, integer, text, text, text) to service_role;
grant execute on function atum.redeem_app_launch_code(uuid, text, uuid, text) to service_role;
grant execute on function atum.expire_app_launch_codes(integer) to service_role;
grant execute on function atum.invalidate_outstanding_app_launch_codes(uuid, text) to service_role;
grant execute on function atum.app_launch_operational_aggregates() to service_role;

-- ---------------------------------------------------------------------------
-- 12. Dark start.
-- ---------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from atum.app_launch_signing_keys)
     or exists (select 1 from atum.app_launch_endpoints)
     or exists (select 1 from atum.app_launch_codes)
     or exists (select 1 from atum.app_launch_redemptions)
     or exists (select 1 from atum.app_launch_events)
     or exists (select 1 from atum.apps where launch_policy <> 'disabled') then
    raise exception 'app_launch_authority_must_start_dark';
  end if;
end;
$$;
