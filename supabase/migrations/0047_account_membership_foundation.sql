-- Gate 1 account-membership foundation. This activates no app and stores no
-- raw email or phone. The shell supplies domain-separated HMAC fingerprints
-- only after Supabase Auth reports the corresponding identifier as verified.

create table atum.account_memberships (
  id uuid primary key default gen_random_uuid(),
  user_id uuid unique references auth.users (id) on delete set null,
  status text not null default 'active'
    check (status in ('active', 'suspended', 'deleted')),
  email_verified boolean not null default false,
  phone_verified boolean not null default false,
  activated_at timestamptz not null default now(),
  suspended_at timestamptz,
  deleted_at timestamptz,
  suspension_reason text,
  last_auth_sync_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (email_verified or phone_verified or status = 'deleted'),
  check (
    (status = 'active' and user_id is not null
      and suspended_at is null and deleted_at is null and suspension_reason is null)
    or (status = 'suspended' and user_id is not null
      and suspended_at is not null and deleted_at is null
      and char_length(trim(suspension_reason)) between 1 and 500)
    or (status = 'deleted' and deleted_at is not null)
  )
);

create index account_memberships_status_idx
  on atum.account_memberships (status, updated_at, id);

create trigger account_memberships_set_updated_at
  before update on atum.account_memberships
  for each row execute function atum.set_updated_at();

create table atum.account_membership_identifiers (
  id uuid primary key default gen_random_uuid(),
  membership_id uuid not null references atum.account_memberships (id) on delete restrict,
  identifier_kind text not null check (identifier_kind in ('email', 'phone')),
  fingerprint_version smallint not null check (fingerprint_version = 1),
  identifier_fingerprint bytea not null check (octet_length(identifier_fingerprint) = 32),
  status text not null default 'active' check (status in ('active', 'released')),
  verified_at timestamptz not null default now(),
  released_at timestamptz,
  created_at timestamptz not null default now(),
  check (
    (status = 'active' and released_at is null)
    or (status = 'released' and released_at is not null)
  )
);

create unique index account_membership_identifiers_active_value_key
  on atum.account_membership_identifiers (
    identifier_kind, fingerprint_version, identifier_fingerprint
  ) where status = 'active';

create unique index account_membership_identifiers_active_kind_key
  on atum.account_membership_identifiers (membership_id, identifier_kind)
  where status = 'active';

create index account_membership_identifiers_membership_idx
  on atum.account_membership_identifiers (membership_id, status, identifier_kind);

alter table atum.account_memberships enable row level security;
alter table atum.account_membership_identifiers enable row level security;

revoke all on atum.account_memberships from public, anon, authenticated, service_role;
revoke all on atum.account_membership_identifiers from public, anon, authenticated, service_role;

create schema atum_private;
revoke all on schema atum_private from public, anon, authenticated, service_role;

create function atum_private.sync_account_membership(
  target_user_id uuid,
  target_email_fingerprint bytea,
  target_phone_fingerprint bytea,
  target_fingerprint_version integer,
  allow_resume boolean
)
returns table (
  membership_id uuid,
  membership_status text,
  has_verified_email boolean,
  has_verified_phone boolean
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  account auth.users%rowtype;
  membership atum.account_memberships%rowtype;
  verified_email boolean;
  verified_phone boolean;
begin
  if target_user_id is null or target_fingerprint_version <> 1
     or allow_resume is null
     or (target_email_fingerprint is not null
       and octet_length(target_email_fingerprint) <> 32)
     or (target_phone_fingerprint is not null
       and octet_length(target_phone_fingerprint) <> 32) then
    raise exception 'invalid_account_membership_sync' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'atum.account-membership:' || target_user_id::text, 0
  ));
  if target_email_fingerprint is not null then
    perform pg_advisory_xact_lock(hashtextextended(
      'atum.account-identifier:email:' || encode(target_email_fingerprint, 'hex'), 0
    ));
  end if;
  if target_phone_fingerprint is not null then
    perform pg_advisory_xact_lock(hashtextextended(
      'atum.account-identifier:phone:' || encode(target_phone_fingerprint, 'hex'), 0
    ));
  end if;

  select * into account
  from auth.users candidate
  where candidate.id = target_user_id
  for update;
  if account.id is null then
    raise exception 'account_membership_auth_user_missing' using errcode = '22023';
  end if;
  if coalesce(account.is_anonymous, false)
     or (account.banned_until is not null and account.banned_until > now()) then
    raise exception 'account_membership_auth_user_ineligible' using errcode = '42501';
  end if;

  verified_email := account.email is not null and account.email_confirmed_at is not null;
  verified_phone := account.phone is not null and account.phone_confirmed_at is not null;
  if not verified_email and not verified_phone then
    raise exception 'account_membership_identifier_unverified' using errcode = '42501';
  end if;
  if verified_email is distinct from (target_email_fingerprint is not null)
     or verified_phone is distinct from (target_phone_fingerprint is not null) then
    raise exception 'account_membership_fingerprint_mismatch' using errcode = '22023';
  end if;

  select * into membership
  from atum.account_memberships candidate
  where candidate.user_id = target_user_id
  for update;
  if membership.status = 'deleted' then
    raise exception 'account_membership_deleted' using errcode = '55000';
  end if;
  if membership.status = 'suspended' and not allow_resume then
    raise exception 'account_membership_suspended' using errcode = '42501';
  end if;

  if target_email_fingerprint is not null and exists (
    select 1
    from atum.account_membership_identifiers identifier
    where identifier.identifier_kind = 'email'
      and identifier.fingerprint_version = target_fingerprint_version
      and identifier.identifier_fingerprint = target_email_fingerprint
      and identifier.status = 'active'
      and identifier.membership_id is distinct from membership.id
  ) then
    raise exception 'account_membership_identifier_conflict' using errcode = '23505';
  end if;
  if target_phone_fingerprint is not null and exists (
    select 1
    from atum.account_membership_identifiers identifier
    where identifier.identifier_kind = 'phone'
      and identifier.fingerprint_version = target_fingerprint_version
      and identifier.identifier_fingerprint = target_phone_fingerprint
      and identifier.status = 'active'
      and identifier.membership_id is distinct from membership.id
  ) then
    raise exception 'account_membership_identifier_conflict' using errcode = '23505';
  end if;

  if membership.id is null then
    insert into atum.account_memberships (
      user_id, status, email_verified, phone_verified, activated_at,
      last_auth_sync_at
    ) values (
      target_user_id, 'active', verified_email, verified_phone, now(), now()
    ) returning * into membership;
  else
    update atum.account_memberships candidate
    set status = 'active',
        email_verified = verified_email,
        phone_verified = verified_phone,
        activated_at = case
          when candidate.status = 'suspended' then clock_timestamp()
          else candidate.activated_at
        end,
        suspended_at = null,
        suspension_reason = null,
        last_auth_sync_at = clock_timestamp()
    where candidate.id = membership.id
    returning * into membership;
  end if;

  update atum.account_membership_identifiers identifier
  set status = 'released', released_at = clock_timestamp()
  where identifier.membership_id = membership.id
    and identifier.identifier_kind = 'email'
    and identifier.status = 'active'
    and (
      target_email_fingerprint is null
      or identifier.fingerprint_version <> target_fingerprint_version
      or identifier.identifier_fingerprint is distinct from target_email_fingerprint
    );
  update atum.account_membership_identifiers identifier
  set status = 'released', released_at = clock_timestamp()
  where identifier.membership_id = membership.id
    and identifier.identifier_kind = 'phone'
    and identifier.status = 'active'
    and (
      target_phone_fingerprint is null
      or identifier.fingerprint_version <> target_fingerprint_version
      or identifier.identifier_fingerprint is distinct from target_phone_fingerprint
    );

  if target_email_fingerprint is not null and not exists (
    select 1 from atum.account_membership_identifiers identifier
    where identifier.membership_id = membership.id
      and identifier.identifier_kind = 'email'
      and identifier.fingerprint_version = target_fingerprint_version
      and identifier.identifier_fingerprint = target_email_fingerprint
      and identifier.status = 'active'
  ) then
    insert into atum.account_membership_identifiers (
      membership_id, identifier_kind, fingerprint_version, identifier_fingerprint
    ) values (
      membership.id, 'email', target_fingerprint_version, target_email_fingerprint
    );
  end if;
  if target_phone_fingerprint is not null and not exists (
    select 1 from atum.account_membership_identifiers identifier
    where identifier.membership_id = membership.id
      and identifier.identifier_kind = 'phone'
      and identifier.fingerprint_version = target_fingerprint_version
      and identifier.identifier_fingerprint = target_phone_fingerprint
      and identifier.status = 'active'
  ) then
    insert into atum.account_membership_identifiers (
      membership_id, identifier_kind, fingerprint_version, identifier_fingerprint
    ) values (
      membership.id, 'phone', target_fingerprint_version, target_phone_fingerprint
    );
  end if;

  return query select membership.id, membership.status,
    membership.email_verified, membership.phone_verified;
exception
  when unique_violation then
    raise exception 'account_membership_identifier_conflict' using errcode = '23505';
end;
$$;

create function atum.ensure_account_membership(
  target_user_id uuid,
  target_email_fingerprint bytea,
  target_phone_fingerprint bytea,
  target_fingerprint_version integer
)
returns table (
  membership_id uuid,
  membership_status text,
  has_verified_email boolean,
  has_verified_phone boolean
)
language sql
security invoker
set search_path = ''
as $$
  select * from atum_private.sync_account_membership(
    target_user_id, target_email_fingerprint, target_phone_fingerprint,
    target_fingerprint_version, false
  );
$$;

create function atum.resume_account_membership(
  target_user_id uuid,
  target_email_fingerprint bytea,
  target_phone_fingerprint bytea,
  target_fingerprint_version integer
)
returns table (
  membership_id uuid,
  membership_status text,
  has_verified_email boolean,
  has_verified_phone boolean
)
language sql
security invoker
set search_path = ''
as $$
  select * from atum_private.sync_account_membership(
    target_user_id, target_email_fingerprint, target_phone_fingerprint,
    target_fingerprint_version, true
  );
$$;

create function atum_private.require_active_account_membership(target_user_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  membership_id uuid;
begin
  select membership.id into membership_id
  from atum.account_memberships membership
  where membership.user_id = target_user_id and membership.status = 'active'
  for share;
  if membership_id is null then
    raise exception 'account_membership_inactive' using errcode = '42501';
  end if;
  return membership_id;
end;
$$;

create function atum_private.resolve_or_create_active_app_installation(
  target_app_id uuid,
  target_user_id uuid
)
returns table (
  installation_id uuid,
  app_subject_id uuid,
  subject_token text,
  installation_status text
)
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform atum_private.require_active_account_membership(target_user_id);
  return query
    select * from atum.resolve_or_create_app_installation(target_app_id, target_user_id);
end;
$$;

create function atum_private.establish_active_app_account_link(
  target_app_id uuid,
  target_user_id uuid,
  target_installation_id uuid,
  expected_subject_token text,
  expected_app_version_id uuid,
  candidate_external_account_ref text,
  stable_idempotency_key text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform atum_private.require_active_account_membership(target_user_id);
  return atum.establish_app_account_link(
    target_app_id, target_user_id, target_installation_id,
    expected_subject_token, expected_app_version_id,
    candidate_external_account_ref, stable_idempotency_key
  );
end;
$$;

create function atum_private.suspend_account_membership(
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  membership atum.account_memberships%rowtype;
  identity_app record;
begin
  if target_user_id is null or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 100 then
    raise exception 'invalid_account_membership_suspension' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.account-membership:' || target_user_id::text, 0
  ));
  select * into membership
  from atum.account_memberships candidate
  where candidate.user_id = target_user_id
  for update;
  if membership.id is null then return false; end if;
  if membership.status = 'deleted' then return false; end if;
  if membership.status = 'suspended' then return true; end if;

  for identity_app in
    select distinct installation.app_id
    from atum.app_installations installation
    where installation.user_id = target_user_id
      and installation.status in ('active', 'revoked')
    order by installation.app_id
  loop
    perform atum.unlink_app_account(
      identity_app.app_id, target_user_id, reason_code,
      stable_idempotency_key || ':unlink:' || identity_app.app_id::text
    );
    perform atum.revoke_app_installation(
      identity_app.app_id, target_user_id, reason_code,
      stable_idempotency_key || ':revoke:' || identity_app.app_id::text
    );
  end loop;

  update atum.account_memberships candidate
  set status = 'suspended', suspended_at = clock_timestamp(),
      suspension_reason = trim(reason_code)
  where candidate.id = membership.id;
  return true;
end;
$$;

create function atum_private.retire_account_membership(
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  membership atum.account_memberships%rowtype;
begin
  if target_user_id is null or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 100 then
    raise exception 'invalid_account_membership_retirement' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.account-membership:' || target_user_id::text, 0
  ));
  select * into membership
  from atum.account_memberships candidate
  where candidate.user_id = target_user_id
  for update;
  if membership.id is null then return false; end if;
  if membership.status = 'deleted' then return true; end if;

  perform atum.delete_all_app_identities(
    target_user_id, reason_code, stable_idempotency_key || ':identities'
  );
  update atum.account_membership_identifiers identifier
  set status = 'released', released_at = clock_timestamp()
  where identifier.membership_id = membership.id and identifier.status = 'active';
  update atum.account_memberships candidate
  set status = 'deleted', deleted_at = clock_timestamp(),
      suspension_reason = coalesce(candidate.suspension_reason, trim(reason_code))
  where candidate.id = membership.id;
  return true;
end;
$$;

create function atum.resolve_or_create_active_app_installation(
  target_app_id uuid,
  target_user_id uuid
)
returns table (
  installation_id uuid,
  app_subject_id uuid,
  subject_token text,
  installation_status text
)
language sql
security invoker
set search_path = ''
as $$
  select * from atum_private.resolve_or_create_active_app_installation(
    target_app_id, target_user_id
  );
$$;

create function atum.establish_active_app_account_link(
  target_app_id uuid,
  target_user_id uuid,
  target_installation_id uuid,
  expected_subject_token text,
  expected_app_version_id uuid,
  candidate_external_account_ref text,
  stable_idempotency_key text
)
returns jsonb
language sql
security invoker
set search_path = ''
as $$
  select atum_private.establish_active_app_account_link(
    target_app_id, target_user_id, target_installation_id,
    expected_subject_token, expected_app_version_id,
    candidate_external_account_ref, stable_idempotency_key
  );
$$;

create function atum.suspend_account_membership(
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean
language sql
security invoker
set search_path = ''
as $$
  select atum_private.suspend_account_membership(
    target_user_id, reason_code, stable_idempotency_key
  );
$$;

create function atum.retire_account_membership(
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean
language sql
security invoker
set search_path = ''
as $$
  select atum_private.retire_account_membership(
    target_user_id, reason_code, stable_idempotency_key
  );
$$;

revoke all on function atum_private.sync_account_membership(uuid,bytea,bytea,integer,boolean)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.require_active_account_membership(uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.resolve_or_create_active_app_installation(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.establish_active_app_account_link(uuid,uuid,uuid,text,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.suspend_account_membership(uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.retire_account_membership(uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.ensure_account_membership(uuid,bytea,bytea,integer)
  from public, anon, authenticated, service_role;
revoke all on function atum.resume_account_membership(uuid,bytea,bytea,integer)
  from public, anon, authenticated, service_role;
revoke all on function atum.resolve_or_create_active_app_installation(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.establish_active_app_account_link(uuid,uuid,uuid,text,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.suspend_account_membership(uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.retire_account_membership(uuid,text,text)
  from public, anon, authenticated, service_role;

grant usage on schema atum_private to service_role;
grant execute on function atum_private.sync_account_membership(uuid,bytea,bytea,integer,boolean)
  to service_role;
grant execute on function atum_private.resolve_or_create_active_app_installation(uuid,uuid)
  to service_role;
grant execute on function atum_private.establish_active_app_account_link(uuid,uuid,uuid,text,uuid,text,text)
  to service_role;
grant execute on function atum_private.suspend_account_membership(uuid,text,text)
  to service_role;
grant execute on function atum_private.retire_account_membership(uuid,text,text)
  to service_role;

grant execute on function atum.ensure_account_membership(uuid,bytea,bytea,integer)
  to service_role;
grant execute on function atum.resume_account_membership(uuid,bytea,bytea,integer)
  to service_role;
grant execute on function atum.resolve_or_create_active_app_installation(uuid,uuid)
  to service_role;
grant execute on function atum.establish_active_app_account_link(uuid,uuid,uuid,text,uuid,text,text)
  to service_role;
grant execute on function atum.suspend_account_membership(uuid,text,text)
  to service_role;
grant execute on function atum.retire_account_membership(uuid,text,text)
  to service_role;

do $$
begin
  if exists (select 1 from atum.account_memberships)
     or exists (select 1 from atum.account_membership_identifiers) then
    raise exception '0047_account_membership_foundation_must_start_empty';
  end if;
end;
$$;
