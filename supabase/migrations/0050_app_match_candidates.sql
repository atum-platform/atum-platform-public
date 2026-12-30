-- Default-dormant migration adapter for discovering an existing app account.
-- Match state is server-owned and contains no raw identifier, match digest,
-- provider account id, or claim token. A match may offer a connection; only a
-- provider-authenticated claim may authorize the durable pairwise link.

create table atum.app_match_candidates (
  id uuid primary key default gen_random_uuid(),
  membership_id uuid not null
    references atum.account_memberships (id) on delete restrict,
  app_id uuid not null references atum.apps (id) on delete restrict,
  status text not null default 'pending'
    check (status in (
      'pending', 'matched', 'unmatched', 'dismissed', 'linked',
      'probe_failed', 'retired'
    )),
  match_key_version smallint not null check (match_key_version between 1 and 32767),
  probe_attempts smallint not null default 0 check (probe_attempts between 0 and 3),
  last_probe_at timestamptz,
  matched_at timestamptz,
  dismissed_at timestamptz,
  linked_at timestamptz,
  retired_at timestamptz,
  link_id uuid references atum.app_account_links (id) on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (membership_id, app_id),
  check (status <> 'matched' or matched_at is not null),
  check (status <> 'dismissed' or dismissed_at is not null),
  check (status <> 'linked' or (linked_at is not null and link_id is not null)),
  check (status <> 'retired' or retired_at is not null)
);

create index app_match_candidates_status_idx
  on atum.app_match_candidates (app_id, status, updated_at, id);

create trigger app_match_candidates_set_updated_at
  before update on atum.app_match_candidates
  for each row execute function atum.set_updated_at();

alter table atum.app_match_candidates enable row level security;
revoke all on atum.app_match_candidates from public, anon, authenticated, service_role;

create function atum_private.begin_app_match_probe(
  target_user_id uuid,
  target_app_id uuid,
  target_match_key_version integer
)
returns table (
  candidate_status text,
  probe_authorized boolean,
  probe_attempts smallint
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_membership_id uuid;
  candidate atum.app_match_candidates%rowtype;
begin
  if target_user_id is null or target_app_id is null
     or target_match_key_version not between 1 and 32767 then
    raise exception 'invalid_app_match_probe' using errcode = '22023';
  end if;

  target_membership_id := atum_private.require_active_account_membership(target_user_id);
  if not exists (
    select 1 from atum.apps app
    where app.id = target_app_id and app.status = 'active'
    for share of app
  ) then
    raise exception 'app_match_app_inactive' using errcode = '55000';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'atum.app-match:' || target_membership_id::text || ':' || target_app_id::text, 0
  ));
  select * into candidate
  from atum.app_match_candidates existing
  where existing.membership_id = target_membership_id
    and existing.app_id = target_app_id
  for update;

  if candidate.id is null then
    insert into atum.app_match_candidates (
      membership_id, app_id, status, match_key_version,
      probe_attempts, last_probe_at
    ) values (
      target_membership_id, target_app_id, 'pending', target_match_key_version,
      1, clock_timestamp()
    ) returning * into candidate;
    return query select candidate.status, true, candidate.probe_attempts;
    return;
  end if;

  if candidate.match_key_version <> target_match_key_version then
    raise exception 'app_match_key_version_conflict' using errcode = '22023';
  end if;

  if candidate.status = 'pending'
     and candidate.probe_attempts = 0
     and candidate.last_probe_at is null then
    update atum.app_match_candidates existing
    set probe_attempts = 1,
        last_probe_at = clock_timestamp()
    where existing.id = candidate.id
    returning * into candidate;
    return query select candidate.status, true, candidate.probe_attempts;
    return;
  end if;

  if candidate.status = 'probe_failed'
     and candidate.probe_attempts < 3
     and candidate.last_probe_at <= now() - interval '30 seconds' then
    update atum.app_match_candidates existing
    set status = 'pending',
        probe_attempts = existing.probe_attempts + 1,
        last_probe_at = clock_timestamp()
    where existing.id = candidate.id
    returning * into candidate;
    return query select candidate.status, true, candidate.probe_attempts;
    return;
  end if;

  if candidate.status = 'pending'
     and candidate.probe_attempts < 3
     and candidate.last_probe_at <= now() - interval '2 minutes' then
    update atum.app_match_candidates existing
    set probe_attempts = existing.probe_attempts + 1,
        last_probe_at = clock_timestamp()
    where existing.id = candidate.id
    returning * into candidate;
    return query select candidate.status, true, candidate.probe_attempts;
    return;
  end if;

  return query select candidate.status, false, candidate.probe_attempts;
end;
$$;

create function atum_private.record_app_match_probe(
  target_user_id uuid,
  target_app_id uuid,
  expected_probe_attempt integer,
  probe_outcome text
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_membership_id uuid;
  candidate atum.app_match_candidates%rowtype;
begin
  if target_user_id is null or target_app_id is null
     or expected_probe_attempt not between 1 and 3
     or probe_outcome not in ('matched', 'unmatched', 'probe_failed') then
    raise exception 'invalid_app_match_probe_result' using errcode = '22023';
  end if;
  target_membership_id := atum_private.require_active_account_membership(target_user_id);
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.app-match:' || target_membership_id::text || ':' || target_app_id::text, 0
  ));
  select * into candidate
  from atum.app_match_candidates existing
  where existing.membership_id = target_membership_id
    and existing.app_id = target_app_id
  for update;
  if candidate.id is null or candidate.status <> 'pending'
     or candidate.probe_attempts <> expected_probe_attempt then
    raise exception 'app_match_probe_result_stale' using errcode = '55000';
  end if;

  update atum.app_match_candidates existing
  set status = probe_outcome,
      matched_at = case when probe_outcome = 'matched'
        then coalesce(existing.matched_at, clock_timestamp()) else existing.matched_at end,
      last_probe_at = clock_timestamp()
  where existing.id = candidate.id
  returning * into candidate;
  return candidate.status;
end;
$$;

create function atum_private.app_match_candidate_for_user(
  target_user_id uuid,
  target_app_id uuid
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_membership_id uuid;
  candidate_status text;
begin
  if target_user_id is null or target_app_id is null then
    raise exception 'invalid_app_match_candidate_read' using errcode = '22023';
  end if;
  target_membership_id := atum_private.require_active_account_membership(target_user_id);
  select candidate.status into candidate_status
  from atum.app_match_candidates candidate
  where candidate.membership_id = target_membership_id
    and candidate.app_id = target_app_id;
  return coalesce(candidate_status, 'none');
end;
$$;

-- Deliberately not exposed through the `atum` PostgREST schema and not granted
-- to service_role. This is a targeted operator recovery path for a false
-- unmatched result, exhausted provider retries, or a purpose-scoped key bump.
create function atum_private.rearm_app_match_candidate(
  target_user_id uuid,
  target_app_id uuid,
  target_match_key_version integer
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_membership_id uuid;
  candidate atum.app_match_candidates%rowtype;
begin
  if target_user_id is null or target_app_id is null
     or target_match_key_version not between 1 and 32767 then
    raise exception 'invalid_app_match_rearm' using errcode = '22023';
  end if;
  target_membership_id := atum_private.require_active_account_membership(target_user_id);
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.app-match:' || target_membership_id::text || ':' || target_app_id::text, 0
  ));
  select * into candidate
  from atum.app_match_candidates existing
  where existing.membership_id = target_membership_id
    and existing.app_id = target_app_id
  for update;
  if candidate.id is null
     or candidate.status not in ('pending', 'unmatched', 'probe_failed') then
    return false;
  end if;

  update atum.app_match_candidates existing
  set status = 'pending',
      match_key_version = target_match_key_version,
      probe_attempts = 0,
      last_probe_at = null,
      matched_at = null,
      dismissed_at = null,
      linked_at = null,
      link_id = null
  where existing.id = candidate.id;
  return true;
end;
$$;

create function atum_private.dismiss_app_match_candidate(
  target_user_id uuid,
  target_app_id uuid
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_membership_id uuid;
  candidate atum.app_match_candidates%rowtype;
begin
  if target_user_id is null or target_app_id is null then
    raise exception 'invalid_app_match_dismissal' using errcode = '22023';
  end if;
  target_membership_id := atum_private.require_active_account_membership(target_user_id);
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.app-match:' || target_membership_id::text || ':' || target_app_id::text, 0
  ));
  select * into candidate
  from atum.app_match_candidates existing
  where existing.membership_id = target_membership_id
    and existing.app_id = target_app_id
  for update;
  if candidate.id is null then return 'none'; end if;
  if candidate.status = 'matched' then
    update atum.app_match_candidates existing
    set status = 'dismissed', dismissed_at = clock_timestamp()
    where existing.id = candidate.id
    returning * into candidate;
  end if;
  return candidate.status;
end;
$$;

create function atum_private.complete_app_match_link(
  target_user_id uuid,
  target_app_id uuid,
  expected_app_version_id uuid,
  candidate_external_account_ref text,
  stable_idempotency_key text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_membership_id uuid;
  candidate atum.app_match_candidates%rowtype;
  identity record;
  linked jsonb;
  target_link_id uuid;
begin
  if target_user_id is null or target_app_id is null
     or expected_app_version_id is null
     or candidate_external_account_ref is null
     or candidate_external_account_ref !~ '^[A-Za-z0-9_-]{43}$'
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_app_match_link' using errcode = '22023';
  end if;
  target_membership_id := atum_private.require_active_account_membership(target_user_id);
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.app-match:' || target_membership_id::text || ':' || target_app_id::text, 0
  ));
  select * into candidate
  from atum.app_match_candidates existing
  where existing.membership_id = target_membership_id
    and existing.app_id = target_app_id
  for update;
  if candidate.id is null or candidate.status not in ('matched', 'dismissed', 'linked') then
    raise exception 'app_match_not_authorized' using errcode = '42501';
  end if;

  select * into identity
  from atum_private.resolve_or_create_active_app_installation(
    target_app_id, target_user_id
  );
  if identity.installation_id is null then
    raise exception 'app_match_identity_unavailable' using errcode = '55000';
  end if;
  linked := atum_private.establish_active_app_account_link(
    target_app_id, target_user_id, identity.installation_id,
    identity.subject_token, expected_app_version_id,
    candidate_external_account_ref, stable_idempotency_key
  );
  target_link_id := (linked ->> 'link_id')::uuid;
  if target_link_id is null then
    raise exception 'app_match_link_result_invalid' using errcode = '55000';
  end if;

  update atum.app_match_candidates existing
  set status = 'linked', link_id = target_link_id,
      linked_at = coalesce(existing.linked_at, clock_timestamp())
  where existing.id = candidate.id;
  return linked;
end;
$$;

-- Forward-replace retirement so candidate discovery state cannot survive the
-- account tombstone as an apparently actionable match.
create or replace function atum_private.retire_account_membership(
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
  update atum.app_match_candidates candidate
  set status = 'retired', retired_at = clock_timestamp()
  where candidate.membership_id = membership.id
    and candidate.status <> 'retired';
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

create function atum.begin_app_match_probe(
  target_user_id uuid,
  target_app_id uuid,
  target_match_key_version integer
)
returns table (candidate_status text, probe_authorized boolean, probe_attempts smallint)
language sql security invoker set search_path = ''
as $$ select * from atum_private.begin_app_match_probe(
  target_user_id, target_app_id, target_match_key_version
); $$;

create function atum.record_app_match_probe(
  target_user_id uuid,
  target_app_id uuid,
  expected_probe_attempt integer,
  probe_outcome text
)
returns text language sql security invoker set search_path = ''
as $$ select atum_private.record_app_match_probe(
  target_user_id, target_app_id, expected_probe_attempt, probe_outcome
); $$;

create function atum.app_match_candidate_for_user(
  target_user_id uuid,
  target_app_id uuid
)
returns text language sql security invoker set search_path = ''
as $$ select atum_private.app_match_candidate_for_user(target_user_id, target_app_id); $$;

create function atum.dismiss_app_match_candidate(
  target_user_id uuid,
  target_app_id uuid
)
returns text language sql security invoker set search_path = ''
as $$ select atum_private.dismiss_app_match_candidate(target_user_id, target_app_id); $$;

create function atum.complete_app_match_link(
  target_user_id uuid,
  target_app_id uuid,
  expected_app_version_id uuid,
  candidate_external_account_ref text,
  stable_idempotency_key text
)
returns jsonb language sql security invoker set search_path = ''
as $$ select atum_private.complete_app_match_link(
  target_user_id, target_app_id, expected_app_version_id,
  candidate_external_account_ref, stable_idempotency_key
); $$;

revoke all on function atum_private.begin_app_match_probe(uuid,uuid,integer)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.record_app_match_probe(uuid,uuid,integer,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.app_match_candidate_for_user(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.dismiss_app_match_candidate(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.complete_app_match_link(uuid,uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.rearm_app_match_candidate(uuid,uuid,integer)
  from public, anon, authenticated, service_role;
revoke all on function atum.begin_app_match_probe(uuid,uuid,integer)
  from public, anon, authenticated, service_role;
revoke all on function atum.record_app_match_probe(uuid,uuid,integer,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.app_match_candidate_for_user(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.dismiss_app_match_candidate(uuid,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.complete_app_match_link(uuid,uuid,uuid,text,text)
  from public, anon, authenticated, service_role;

grant execute on function atum_private.begin_app_match_probe(uuid,uuid,integer)
  to service_role;
grant execute on function atum_private.record_app_match_probe(uuid,uuid,integer,text)
  to service_role;
grant execute on function atum_private.app_match_candidate_for_user(uuid,uuid)
  to service_role;
grant execute on function atum_private.dismiss_app_match_candidate(uuid,uuid)
  to service_role;
grant execute on function atum_private.complete_app_match_link(uuid,uuid,uuid,text,text)
  to service_role;
grant execute on function atum.begin_app_match_probe(uuid,uuid,integer)
  to service_role;
grant execute on function atum.record_app_match_probe(uuid,uuid,integer,text)
  to service_role;
grant execute on function atum.app_match_candidate_for_user(uuid,uuid)
  to service_role;
grant execute on function atum.dismiss_app_match_candidate(uuid,uuid)
  to service_role;
grant execute on function atum.complete_app_match_link(uuid,uuid,uuid,text,text)
  to service_role;

do $$
begin
  if exists (select 1 from atum.app_match_candidates) then
    raise exception 'app_match_candidates_must_start_empty';
  end if;
end;
$$;
