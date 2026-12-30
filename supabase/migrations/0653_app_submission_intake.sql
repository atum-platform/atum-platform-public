-- 0653: Self-serve app submission intake
-- (Plug-and-Play Platform Architecture Wave C, Slice C2; plan sections 2.12, 2.14, 2.15).
--
-- 1. Eleven tables in `atum_private`: developers, developer tokens, origin owners,
--    submissions, expected files, domain challenges, domain rechecks, review records,
--    daily budgets, failed-auth windows and an insert-only intake event log (the audit
--    identity for binding, marking, transfer, developer and token operations, which 2.15
--    requires and whose rows have no actor columns of their own). Row security is on and
--    every privilege is revoked from public, anon, authenticated, service_role and the
--    authority role. Access is through functions only.
-- 2. A private quarantine bucket `app-submission-quarantine` (no public read and no
--    storage.objects policy). Object keys are `<submission_id>/<sha256>`, chosen by the
--    Shell. The database reads storage.objects to confirm presence; it never deletes there
--    (the Shell deletes through the Storage API, the 0349 form).
-- 3. Guards: a submission's expected input (document, digest, bundle identity, manifest,
--    origin, developer, predecessor, supersedes, file entries) is frozen from the first
--    insert; storage bookkeeping on file rows is mutable only while `uploading`; state
--    moves only along the transitions listed in app_submission_guard; set-once fields stay
--    set; review records, rechecks and intake events are insert-only.
-- 4. Entry points, every one SECURITY DEFINER with an empty search_path, revoked from
--    public/anon/authenticated/service_role/authority and granted exactly:
--      service_role : developer and token functions, begin, file_stored, complete,
--                     status, list, budget, challenge_issue, domain_verified, withdraw,
--                     admin_list, admin_read, review, intake_failure_check, cleanup
--      authority    : app_submission_read_for_stage, app_submission_mark,
--                     app_origin_bind_app, app_origin_transfer
--      executor     : atum_private.app_submission_lock_for_apply (no grant; only the
--                     function owner, the promotion transaction's login, runs it)
--
-- Lock order (2.12): every function that takes both rows locks the origin-owner row first
-- and the submission row second (domain proof, review, withdrawal, marking, transfer and
-- the apply lock), so they cannot deadlock. `app_submission_begin` serializes one
-- developer's begins on the developer row, so budgets hold under concurrency.
--
-- Client-trust invariant (AGENTS.md 3.1): `authenticated_actor` is `session_user` for an
-- authority or executor function, and the `admin:<user id>` principal the Shell verified
-- from the admin session for an admin-route function (that route is the only caller of
-- those service_role functions). `operator_label` is a separate, unauthenticated label.
-- Every id, digest, state, timestamp, counter and storage flag is server-set.
--
-- Error convention: developer and admin functions raise `app_intake:<code>[:<detail>]`
-- where <code> is an AppIntakeErrorCode (C1a); the authority and executor functions raise
-- `refused:<reason>` like 0651.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('atum_private.app_registry_label(text)') is null
    or to_regprocedure('atum_private.app_registry_statement(text)') is null
    or to_regprocedure('atum_private.app_registry_insert_only()') is null
    or to_regprocedure('atum_private.bot_api_constant_time_equal(bytea,bytea)') is null
    or to_regprocedure('atum_private.json_keys_exact(jsonb,text[],text[])') is null
    or to_regclass('atum_private.app_attestation_evidence') is null
    or to_regclass('atum.principals') is null
    or to_regclass('storage.buckets') is null
    or to_regclass('storage.objects') is null
    or not exists (select from pg_roles where rolname = 'atum_app_registry_authority') then
    raise exception '0653 refused: registry predecessors (0651, 0315, 0182, 0132, storage) are absent';
  end if;
end $$;

insert into storage.buckets(id, name, public, file_size_limit)
values ('app-submission-quarantine', 'app-submission-quarantine', false, 8388608)
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

-- ---------------------------------------------------------------------------
-- Tables (plan 2.12, 2.14)
-- ---------------------------------------------------------------------------

create table atum_private.app_developers(
  principal uuid primary key references atum.principals(id) on delete restrict,
  state text not null default 'active' check (state in ('active','suspended')),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  created_at timestamptz not null default clock_timestamp()
);

create table atum_private.app_developer_tokens(
  key_id text primary key check (key_id ~ '^[A-Za-z0-9]{12}$'),
  principal uuid not null references atum_private.app_developers(principal) on delete restrict,
  digest text not null unique check (digest ~ '^[0-9a-f]{64}$'),
  prefix text not null check (prefix = 'atumdev_' || key_id),
  expires_at timestamptz,
  revoke_after timestamptz,
  revoked_at timestamptz,
  predecessor_key_id text references atum_private.app_developer_tokens(key_id),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  created_at timestamptz not null default clock_timestamp(),
  last_used_at timestamptz,
  check (expires_at is null or expires_at > created_at),
  check (revoke_after is null or revoke_after between created_at and created_at + interval '400 days'),
  check (predecessor_key_id is distinct from key_id)
);
create index app_developer_tokens_principal on atum_private.app_developer_tokens(principal);

create table atum_private.app_submissions(
  id uuid primary key default gen_random_uuid(),
  developer uuid not null references atum_private.app_developers(principal) on delete restrict,
  normalized_origin text not null
    check (normalized_origin ~ '^https://[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?(:[0-9]{1,5})?$'),
  app_id uuid references atum.apps(id) on delete restrict,
  submission text not null check (octet_length(submission) between 2 and 2097152),
  submission_digest text not null check (submission_digest ~ '^[0-9a-f]{64}$'),
  bundle_id text not null check (bundle_id ~ '^[0-9a-f]{64}$'),
  manifest text not null check (octet_length(manifest) between 2 and 2097152),
  manifest_sha256 text not null check (manifest_sha256 ~ '^[0-9a-f]{64}$'),
  predecessor_version_id uuid,
  supersedes_submission_id uuid references atum_private.app_submissions(id),
  state text not null default 'uploading' check (state in (
    'uploading','received','awaiting_domain_proof','pending_review','changes_requested','rejected',
    'accepted','staged','live','rolled_back','withdrawn','superseded','expired')),
  problems jsonb not null default '[]'::jsonb check (jsonb_typeof(problems) = 'array' and jsonb_array_length(problems) <= 64),
  files_sealed boolean not null default false,
  begun_at timestamptz not null default clock_timestamp(),
  received_at timestamptz,
  reviewed_by text check (reviewed_by is null or reviewed_by ~ '^admin:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
  reviewed_at timestamptz,
  review_operator_label text check (review_operator_label is null or length(btrim(review_operator_label)) between 3 and 200),
  decision text check (decision in ('accept','request_changes','reject')),
  decision_reason text check (decision_reason in (
    'conformance_failed','local_conformance_unsupported','domain_proof_invalid','identity_unacceptable',
    'legal_unacceptable','requests_unacceptable','surface_unacceptable','look_unacceptable','policy','storage_fault')),
  withdrawal_requested_at timestamptz,
  state_changed_at timestamptz not null default clock_timestamp(),
  check (encode(sha256(convert_to(submission, 'UTF8')), 'hex') = submission_digest),
  check (encode(sha256(convert_to(manifest, 'UTF8')), 'hex') = manifest_sha256),
  check ((decision is null) = (reviewed_at is null) and (decision is null) = (reviewed_by is null)),
  check ((decision is null and decision_reason is null)
    or (decision = 'accept' and decision_reason is null)
    or (decision in ('request_changes','reject') and decision_reason is not null)),
  check (supersedes_submission_id is distinct from id)
);
-- Idempotency covers open submissions only, so a closed one never blocks a resubmission.
create unique index app_submissions_open_bundle on atum_private.app_submissions(developer, bundle_id)
  where state in ('uploading','received','awaiting_domain_proof','pending_review','accepted','staged');
create index app_submissions_developer on atum_private.app_submissions(developer, begun_at desc);
create index app_submissions_origin on atum_private.app_submissions(normalized_origin, state);
create index app_submissions_state on atum_private.app_submissions(state, begun_at);

create table atum_private.app_submission_files(
  submission_id uuid not null references atum_private.app_submissions(id) on delete restrict,
  path text not null check (char_length(path) <= 255
    and path ~ '^[A-Za-z0-9][A-Za-z0-9._-]*(/[A-Za-z0-9][A-Za-z0-9._-]*)*$'),
  role text not null check (role in ('manifest','submission','report','input','asset','source')),
  sha256 text not null check (sha256 ~ '^[0-9a-f]{64}$'),
  bytes bigint not null check (bytes between 0 and 8388608),
  storage_state text not null default 'expected' check (storage_state in ('expected','stored','missing')),
  stored_at timestamptz,
  verified_at timestamptz,
  primary key (submission_id, path),
  check ((storage_state = 'stored') = (verified_at is not null))
);
create index app_submission_files_object on atum_private.app_submission_files(submission_id, sha256);

create table atum_private.app_origin_owners(
  normalized_origin text primary key
    check (normalized_origin ~ '^https://[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?(:[0-9]{1,5})?$'),
  developer uuid not null references atum_private.app_developers(principal) on delete restrict,
  app_id uuid unique references atum.apps(id) on delete restrict,
  assigned_slug text unique check (assigned_slug ~ '^[a-z][a-z0-9]{1,62}$'),
  first_proof_submission uuid not null references atum_private.app_submissions(id),
  proven_at timestamptz not null default clock_timestamp(),
  latest_accepted_submission uuid references atum_private.app_submissions(id),
  transferred_from uuid references atum_private.app_developers(principal),
  transferred_authenticated_actor text,
  transferred_operator_label text check (transferred_operator_label is null
    or length(btrim(transferred_operator_label)) between 3 and 200),
  transferred_at timestamptz,
  check ((app_id is null) = (assigned_slug is null)),
  check ((transferred_at is null) = (transferred_from is null)
    and (transferred_at is null) = (transferred_authenticated_actor is null))
);

create table atum_private.app_submission_challenges(
  submission_id uuid primary key references atum_private.app_submissions(id) on delete restrict,
  normalized_origin text not null,
  token_digest text not null check (token_digest ~ '^[0-9a-f]{64}$'),
  issued_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  consumed_at timestamptz,
  -- A matching body for an origin another developer owns: the fresh proof a transfer needs.
  matched_at timestamptz,
  attempts integer not null default 0 check (attempts between 0 and 10),
  check (expires_at = issued_at + interval '30 minutes'),
  check (consumed_at is null or matched_at is null)
);

create table atum_private.app_submission_domain_rechecks(
  id bigint generated always as identity primary key,
  submission_id uuid not null references atum_private.app_submissions(id) on delete restrict,
  operation_id uuid not null,
  phase text not null check (phase in ('sign','apply')),
  checked_at timestamptz not null,
  outcome text not null check (outcome = 'passed'),
  authenticated_actor text not null,
  created_at timestamptz not null default clock_timestamp(),
  unique (operation_id, phase)
);
create index app_submission_domain_rechecks_submission
  on atum_private.app_submission_domain_rechecks(submission_id, created_at);

create table atum_private.app_review_records(
  review_digest text primary key check (review_digest ~ '^[0-9a-f]{64}$'),
  submission_id uuid not null unique references atum_private.app_submissions(id) on delete restrict,
  operation_id uuid not null unique,
  record text not null check (octet_length(record) between 2 and 262144),
  authenticated_actor text not null,
  created_at timestamptz not null default clock_timestamp(),
  check (encode(sha256(convert_to(record, 'UTF8')), 'hex') = review_digest)
);

create table atum_private.app_developer_budgets(
  developer uuid not null references atum_private.app_developers(principal) on delete restrict,
  day date not null,
  submissions integer not null default 0 check (submissions between 0 and 10),
  bytes bigint not null default 0 check (bytes between 0 and 33554432),
  primary key (developer, day)
);

create table atum_private.app_intake_failures(
  bucket text not null check (bucket in ('failed_auth_ip','failed_auth_key')),
  subject text not null check (octet_length(subject) between 1 and 255),
  window_start timestamptz not null,
  count integer not null check (count >= 0),
  primary key (bucket, subject, window_start)
);

create table atum_private.app_intake_events(
  id bigint generated always as identity primary key,
  event text not null check (event in (
    'developer_create','developer_set_state','token_issue','token_rotate','token_revoke',
    'origin_bind_app','origin_transfer','submission_mark')),
  subject text not null check (octet_length(subject) between 1 and 300),
  detail jsonb not null default '{}'::jsonb check (jsonb_typeof(detail) = 'object' and octet_length(detail::text) <= 8192),
  authenticated_actor text not null,
  operator_label text check (operator_label is null or length(btrim(operator_label)) between 3 and 200),
  created_at timestamptz not null default clock_timestamp()
);
create index app_intake_events_subject on atum_private.app_intake_events(subject, created_at);

do $$
declare t text;
begin
  foreach t in array array[
    'app_developers','app_developer_tokens','app_submissions','app_submission_files','app_origin_owners',
    'app_submission_challenges','app_submission_domain_rechecks','app_review_records',
    'app_developer_budgets','app_intake_failures','app_intake_events'] loop
    execute format('alter table atum_private.%I enable row level security', t);
    execute format('revoke all on atum_private.%I from public, anon, authenticated, service_role, atum_app_registry_authority', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- Guards
-- ---------------------------------------------------------------------------

create function atum_private.app_intake_no_delete() returns trigger
language plpgsql set search_path = '' as $$
begin
  raise exception 'app_intake_row_immutable' using errcode = '22023';
end $$;

do $$
declare t text;
begin
  foreach t in array array['app_review_records','app_submission_domain_rechecks','app_intake_events'] loop
    execute format('create trigger %I before update or delete on atum_private.%I
      for each row execute function atum_private.app_registry_insert_only()', t || '_insert_only', t);
  end loop;
  foreach t in array array[
    'app_developers','app_developer_tokens','app_submissions','app_submission_files','app_origin_owners',
    'app_submission_challenges','app_submission_domain_rechecks','app_review_records','app_intake_events'] loop
    execute format('create trigger %I before truncate on atum_private.%I
      for each statement execute function atum_private.app_intake_no_delete()', t || '_no_truncate', t);
  end loop;
  foreach t in array array['app_developers','app_developer_tokens','app_submissions','app_submission_files',
    'app_origin_owners','app_submission_challenges'] loop
    execute format('create trigger %I before delete on atum_private.%I
      for each row execute function atum_private.app_intake_no_delete()', t || '_no_delete', t);
  end loop;
end $$;

create function atum_private.app_developer_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if (new.principal, new.authenticated_actor, new.operator_label, new.created_at)
     is distinct from (old.principal, old.authenticated_actor, old.operator_label, old.created_at) then
    raise exception 'app_intake_row_immutable' using errcode = '22023';
  end if;
  return new;
end $$;
create trigger app_developers_guard before update on atum_private.app_developers
  for each row execute function atum_private.app_developer_guard();

create function atum_private.app_developer_token_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if (new.key_id, new.principal, new.digest, new.prefix, new.expires_at, new.predecessor_key_id,
      new.authenticated_actor, new.operator_label, new.created_at)
     is distinct from (old.key_id, old.principal, old.digest, old.prefix, old.expires_at, old.predecessor_key_id,
      old.authenticated_actor, old.operator_label, old.created_at)
    or (old.revoked_at is not null and new.revoked_at is distinct from old.revoked_at)
    or (old.revoke_after is not null and new.revoke_after is distinct from old.revoke_after) then
    raise exception 'app_intake_row_immutable' using errcode = '22023';
  end if;
  return new;
end $$;
create trigger app_developer_tokens_guard before update on atum_private.app_developer_tokens
  for each row execute function atum_private.app_developer_token_guard();

-- Frozen input from the first insert, set-once server fields, forward-only state.
create function atum_private.app_submission_guard() returns trigger
language plpgsql set search_path = '' as $$
declare
  allowed text[];
begin
  if tg_op = 'INSERT' then
    if new.state <> 'uploading' or new.files_sealed or new.app_id is not null or new.received_at is not null
      or new.reviewed_at is not null or new.withdrawal_requested_at is not null
      or new.problems <> '[]'::jsonb then
      raise exception 'app_submission_invalid_insert' using errcode = '22023';
    end if;
    new.begun_at := clock_timestamp();
    new.state_changed_at := new.begun_at;
    return new;
  end if;
  if (new.id, new.developer, new.normalized_origin, new.submission, new.submission_digest, new.bundle_id,
      new.manifest, new.manifest_sha256, new.predecessor_version_id, new.supersedes_submission_id, new.begun_at)
     is distinct from (old.id, old.developer, old.normalized_origin, old.submission, old.submission_digest,
      old.bundle_id, old.manifest, old.manifest_sha256, old.predecessor_version_id, old.supersedes_submission_id,
      old.begun_at) then
    raise exception 'app_submission_input_frozen' using errcode = '22023';
  end if;
  if (old.files_sealed and not new.files_sealed)
    or (old.app_id is not null and new.app_id is distinct from old.app_id)
    or (old.received_at is not null and new.received_at is distinct from old.received_at)
    or (old.reviewed_at is not null and (new.reviewed_by, new.reviewed_at, new.review_operator_label,
        new.decision, new.decision_reason) is distinct from (old.reviewed_by, old.reviewed_at,
        old.review_operator_label, old.decision, old.decision_reason))
    or (old.withdrawal_requested_at is not null and new.withdrawal_requested_at is distinct from old.withdrawal_requested_at) then
    raise exception 'app_submission_field_frozen' using errcode = '22023';
  end if;
  if new.state is distinct from old.state then
    allowed := case old.state
      when 'uploading' then array['received','withdrawn','expired','superseded']
      when 'received' then array['awaiting_domain_proof','withdrawn','expired','superseded']
      when 'awaiting_domain_proof' then array['pending_review','withdrawn','expired','superseded']
      when 'pending_review' then array['accepted','changes_requested','rejected','withdrawn','expired','superseded']
      when 'changes_requested' then array['withdrawn','superseded']
      when 'accepted' then array['staged','live','withdrawn','superseded']
      when 'staged' then array['live','withdrawn','superseded']
      when 'live' then array['rolled_back','superseded']
      when 'rolled_back' then array['live','superseded']
      else array[]::text[] end;
    if not (new.state = any(allowed)) then
      raise exception 'app_submission_state_transition:%->%', old.state, new.state using errcode = '22023';
    end if;
    if (new.state = 'received') <> (old.received_at is null and new.received_at is not null) then
      raise exception 'app_submission_receipt_mismatch' using errcode = '22023';
    end if;
    if new.state in ('accepted','changes_requested','rejected') and old.state = 'pending_review'
      and (new.reviewed_at is null or old.reviewed_at is not null) then
      raise exception 'app_submission_review_mismatch' using errcode = '22023';
    end if;
    new.state_changed_at := clock_timestamp();
  else
    if old.received_at is null and new.received_at is not null then
      raise exception 'app_submission_receipt_mismatch' using errcode = '22023';
    end if;
    new.state_changed_at := old.state_changed_at;
  end if;
  return new;
end $$;
create trigger app_submissions_guard before insert or update on atum_private.app_submissions
  for each row execute function atum_private.app_submission_guard();

-- Expected entries are frozen from the first insert and may be inserted only while the
-- submission is beginning. Storage bookkeeping is mutable only while `uploading`.
create function atum_private.app_submission_file_guard() returns trigger
language plpgsql set search_path = '' as $$
declare
  parent atum_private.app_submissions;
begin
  select * into parent from atum_private.app_submissions where id = new.submission_id;
  if tg_op = 'INSERT' then
    if parent.id is null or parent.files_sealed or parent.state <> 'uploading'
      or new.storage_state <> 'expected' or new.stored_at is not null or new.verified_at is not null then
      raise exception 'app_submission_input_frozen' using errcode = '22023';
    end if;
    return new;
  end if;
  if (new.submission_id, new.path, new.role, new.sha256, new.bytes)
     is distinct from (old.submission_id, old.path, old.role, old.sha256, old.bytes) then
    raise exception 'app_submission_input_frozen' using errcode = '22023';
  end if;
  if (new.storage_state, new.stored_at, new.verified_at) is distinct from (old.storage_state, old.stored_at, old.verified_at)
    and parent.state <> 'uploading' then
    raise exception 'app_submission_files_frozen' using errcode = '22023';
  end if;
  return new;
end $$;
create trigger app_submission_files_guard before insert or update on atum_private.app_submission_files
  for each row execute function atum_private.app_submission_file_guard();

create function atum_private.app_submission_challenge_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if (new.submission_id, new.normalized_origin) is distinct from (old.submission_id, old.normalized_origin)
    or (old.consumed_at is not null and (new.consumed_at, new.token_digest, new.issued_at, new.attempts)
        is distinct from (old.consumed_at, old.token_digest, old.issued_at, old.attempts))
    or new.attempts < old.attempts
    or (old.matched_at is not null and new.matched_at < old.matched_at) then
    raise exception 'app_submission_challenge_frozen' using errcode = '22023';
  end if;
  return new;
end $$;
create trigger app_submission_challenges_guard before update on atum_private.app_submission_challenges
  for each row execute function atum_private.app_submission_challenge_guard();

create function atum_private.app_origin_owner_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if (new.normalized_origin, new.first_proof_submission, new.proven_at)
     is distinct from (old.normalized_origin, old.first_proof_submission, old.proven_at)
    or (old.app_id is not null and (new.app_id, new.assigned_slug) is distinct from (old.app_id, old.assigned_slug))
    or (new.developer is distinct from old.developer and new.transferred_at is not distinct from old.transferred_at) then
    raise exception 'app_origin_owner_frozen' using errcode = '22023';
  end if;
  return new;
end $$;
create trigger app_origin_owners_guard before update on atum_private.app_origin_owners
  for each row execute function atum_private.app_origin_owner_guard();

-- ---------------------------------------------------------------------------
-- Private helpers
-- ---------------------------------------------------------------------------

create function atum_private.app_intake_ts(p timestamptz) returns text
language sql stable set search_path = '' as $$
  select to_char(p at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
$$;

-- `admin:<user id>`: the admin principal the Shell verified from the session.
create function atum_private.app_intake_admin(p_admin text, p_label text) returns text
language plpgsql immutable set search_path = '' as $$
begin
  if p_admin is null or p_admin !~ '^admin:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'app_intake:unauthorized:admin' using errcode = '42501';
  end if;
  if p_label is not null and length(btrim(p_label)) not between 3 and 200 then
    raise exception 'app_intake:invalid_request:operator_label' using errcode = '22023';
  end if;
  return p_admin;
end $$;

create function atum_private.app_intake_object_present(p_submission uuid, p_sha256 text) returns boolean
language sql stable set search_path = '' as $$
  select exists (select 1 from storage.objects o
    where o.bucket_id = 'app-submission-quarantine' and o.name = p_submission::text || '/' || p_sha256)
$$;

create function atum_private.app_submission_open_states() returns text[]
language sql immutable set search_path = '' as $$
  select array['uploading','received','awaiting_domain_proof','pending_review','accepted','staged']
$$;

create function atum_private.app_submission_files_json(p_submission uuid, p_admin boolean) returns jsonb
language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'role', f.role, 'path', f.path, 'sha256', f.sha256, 'bytes', f.bytes, 'storage_state', f.storage_state)
    || case when p_admin then jsonb_build_object(
      'stored_at', atum_private.app_intake_ts(f.stored_at), 'verified_at', atum_private.app_intake_ts(f.verified_at))
      else '{}'::jsonb end
    order by f.path collate "C"), '[]'::jsonb)
  from atum_private.app_submission_files f where f.submission_id = p_submission
$$;

-- A developer's view of one of their own submissions (C1a AppIntakeSubmissionSchema). It never
-- carries an app id, slug assignment, grant, tier, reviewer, token or token digest.
create function atum_private.app_submission_view(s atum_private.app_submissions) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', s.id,
    'state', s.state,
    'origin', s.normalized_origin,
    'requested_slug', (s.submission::jsonb) #>> '{identity,requested_slug}',
    'app_revision', (s.submission::jsonb) ->> 'app_revision',
    'submission_digest', s.submission_digest,
    'bundle_id', s.bundle_id,
    'manifest_sha256', s.manifest_sha256,
    'predecessor_version_id', s.predecessor_version_id,
    'supersedes_submission_id', s.supersedes_submission_id,
    'files', atum_private.app_submission_files_json(s.id, false),
    'domain_proof', (
      select jsonb_build_object(
        'path', '/.well-known/atum-app-verification/' || s.id::text,
        'expires_at', case when c.consumed_at is null then atum_private.app_intake_ts(c.expires_at) end,
        'attempts_remaining', greatest(0, 10 - c.attempts),
        'proven_at', atum_private.app_intake_ts(c.consumed_at))
      from atum_private.app_submission_challenges c where c.submission_id = s.id),
    'decision', case when s.decision is null then null else jsonb_build_object(
      'decision', s.decision, 'reason', s.decision_reason, 'decided_at', atum_private.app_intake_ts(s.reviewed_at)) end,
    'problems', s.problems,
    'withdrawal_requested_at', atum_private.app_intake_ts(s.withdrawal_requested_at),
    'begun_at', atum_private.app_intake_ts(s.begun_at),
    'received_at', atum_private.app_intake_ts(s.received_at),
    'state_changed_at', atum_private.app_intake_ts(s.state_changed_at))
$$;

-- The admin read contract: the developer view plus everything review needs.
create function atum_private.app_submission_admin_view(s atum_private.app_submissions, p_full boolean) returns jsonb
language sql stable set search_path = '' as $$
  select atum_private.app_submission_view(s) || jsonb_build_object(
    'developer', s.developer,
    'app_id', s.app_id,
    'reviewed_by', s.reviewed_by,
    'review_operator_label', s.review_operator_label,
    'files', atum_private.app_submission_files_json(s.id, true),
    'owner', (select jsonb_build_object(
        'developer', o.developer, 'app_id', o.app_id, 'assigned_slug', o.assigned_slug,
        'first_proof_submission', o.first_proof_submission,
        'latest_accepted_submission', o.latest_accepted_submission,
        'proven_at', atum_private.app_intake_ts(o.proven_at),
        'transferred_from', o.transferred_from, 'transferred_at', atum_private.app_intake_ts(o.transferred_at))
      from atum_private.app_origin_owners o where o.normalized_origin = s.normalized_origin))
  || case when p_full then jsonb_build_object(
    'submission', s.submission::jsonb,
    'manifest', s.manifest,
    'review_record', (select jsonb_build_object('review_digest', r.review_digest, 'operation_id', r.operation_id,
        'created_at', atum_private.app_intake_ts(r.created_at))
      from atum_private.app_review_records r where r.submission_id = s.id)) else '{}'::jsonb end
$$;

-- Own resources only: the submission must belong to the authenticated principal. Raises
-- not_found for another developer's id, so a developer can never name one.
create function atum_private.app_submission_origin_of(p_principal uuid, p_submission uuid) returns text
language plpgsql stable set search_path = '' as $$
declare origin text;
begin
  select s.normalized_origin into origin from atum_private.app_submissions s
  where s.id = p_submission and (p_principal is null or s.developer = p_principal);
  if origin is null then
    raise exception 'app_intake:not_found' using errcode = 'P0002';
  end if;
  return origin;
end $$;

create function atum_private.app_intake_event(
  p_event text, p_subject text, p_detail jsonb, p_actor text, p_label text) returns void
language sql set search_path = '' as $$
  insert into atum_private.app_intake_events(event, subject, detail, authenticated_actor, operator_label)
  values (p_event, p_subject, coalesce(p_detail, '{}'::jsonb), p_actor, p_label)
$$;

-- ---------------------------------------------------------------------------
-- Developers and tokens (service_role, admin routes; 0315 token shape and rotation)
-- ---------------------------------------------------------------------------

create function atum.app_developer_create(p_admin text, p_operator_label text, p_principal uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor text := atum_private.app_intake_admin(p_admin, p_operator_label);
  stored atum_private.app_developers;
  inserted integer := 0;
begin
  select * into stored from atum_private.app_developers where principal = p_principal;
  if not found then
    if not exists (select 1 from atum.principals p
                   where p.id = p_principal and p.kind in ('human','organization') and p.state = 'active') then
      raise exception 'app_intake:not_found:principal' using errcode = 'P0002';
    end if;
    insert into atum_private.app_developers(principal, authenticated_actor, operator_label)
    values (p_principal, actor, p_operator_label)
    on conflict (principal) do nothing;
    get diagnostics inserted = row_count;
    if inserted = 1 then
      perform atum_private.app_intake_event('developer_create', p_principal::text, null, actor, p_operator_label);
    end if;
    select * into stored from atum_private.app_developers where principal = p_principal;
  end if;
  return jsonb_build_object('principal', stored.principal, 'state', stored.state,
    'created_at', atum_private.app_intake_ts(stored.created_at), 'replayed', inserted = 0);
end $$;

create function atum.app_developer_set_state(p_admin text, p_operator_label text, p_principal uuid, p_state text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor text := atum_private.app_intake_admin(p_admin, p_operator_label);
  stored atum_private.app_developers;
begin
  if p_state is null or p_state not in ('active','suspended') then
    raise exception 'app_intake:invalid_request:state' using errcode = '22023';
  end if;
  select * into stored from atum_private.app_developers where principal = p_principal for update;
  if not found then
    raise exception 'app_intake:not_found' using errcode = 'P0002';
  end if;
  if stored.state <> p_state then
    update atum_private.app_developers set state = p_state where principal = p_principal returning * into stored;
    perform atum_private.app_intake_event('developer_set_state', p_principal::text,
      jsonb_build_object('state', p_state), actor, p_operator_label);
  end if;
  return jsonb_build_object('principal', stored.principal, 'state', stored.state);
end $$;

create function atum_private.app_developer_token_json(t atum_private.app_developer_tokens) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('key_id', t.key_id, 'prefix', t.prefix, 'principal', t.principal,
    'created_at', atum_private.app_intake_ts(t.created_at), 'expires_at', atum_private.app_intake_ts(t.expires_at),
    'revoke_after', atum_private.app_intake_ts(t.revoke_after), 'revoked_at', atum_private.app_intake_ts(t.revoked_at),
    'predecessor_key_id', t.predecessor_key_id)
$$;

create function atum.app_developer_token_issue(
  p_admin text, p_operator_label text, p_principal uuid, p_key_id text, p_digest text, p_expires_at timestamptz)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor text := atum_private.app_intake_admin(p_admin, p_operator_label);
  t atum_private.app_developer_tokens;
begin
  if p_key_id is null or p_key_id !~ '^[A-Za-z0-9]{12}$' or p_digest is null or p_digest !~ '^[0-9a-f]{64}$'
    or (p_expires_at is not null and (p_expires_at <= clock_timestamp() or p_expires_at > clock_timestamp() + interval '400 days')) then
    raise exception 'app_intake:invalid_request:token' using errcode = '22023';
  end if;
  perform 1 from atum_private.app_developers where principal = p_principal and state = 'active' for share;
  if not found then
    raise exception 'app_intake:not_found' using errcode = 'P0002';
  end if;
  insert into atum_private.app_developer_tokens(key_id, principal, digest, prefix, expires_at, authenticated_actor, operator_label)
  values (p_key_id, p_principal, p_digest, 'atumdev_' || p_key_id, p_expires_at, actor, p_operator_label)
  returning * into t;
  perform atum_private.app_intake_event('token_issue', p_key_id, jsonb_build_object('principal', p_principal), actor, p_operator_label);
  return atum_private.app_developer_token_json(t);
end $$;

-- 0315 rotation: the predecessor stays valid until `p_revoke_predecessor_at`, at most 24 hours
-- ahead, or is revoked at once when that is null.
create function atum.app_developer_token_rotate(
  p_admin text, p_operator_label text, p_principal uuid, p_predecessor_key_id text,
  p_key_id text, p_digest text, p_expires_at timestamptz, p_revoke_predecessor_at timestamptz)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor text := atum_private.app_intake_admin(p_admin, p_operator_label);
  t atum_private.app_developer_tokens;
begin
  if p_key_id is null or p_key_id !~ '^[A-Za-z0-9]{12}$' or p_digest is null or p_digest !~ '^[0-9a-f]{64}$'
    or p_predecessor_key_id is null or p_predecessor_key_id !~ '^[A-Za-z0-9]{12}$' or p_predecessor_key_id = p_key_id
    or (p_expires_at is not null and (p_expires_at <= clock_timestamp() or p_expires_at > clock_timestamp() + interval '400 days'))
    or (p_revoke_predecessor_at is not null and (p_revoke_predecessor_at < clock_timestamp()
      or p_revoke_predecessor_at > clock_timestamp() + interval '24 hours')) then
    raise exception 'app_intake:invalid_request:token' using errcode = '22023';
  end if;
  perform 1 from atum_private.app_developers where principal = p_principal and state = 'active' for share;
  if not found then
    raise exception 'app_intake:not_found' using errcode = 'P0002';
  end if;
  update atum_private.app_developer_tokens
  set revoke_after = p_revoke_predecessor_at,
      revoked_at = case when p_revoke_predecessor_at is null then clock_timestamp() end
  where key_id = p_predecessor_key_id and principal = p_principal and revoked_at is null and revoke_after is null
    and (expires_at is null or expires_at > clock_timestamp());
  if not found then
    raise exception 'app_intake:not_found:predecessor' using errcode = 'P0002';
  end if;
  insert into atum_private.app_developer_tokens(key_id, principal, digest, prefix, expires_at, predecessor_key_id,
    authenticated_actor, operator_label)
  values (p_key_id, p_principal, p_digest, 'atumdev_' || p_key_id, p_expires_at, p_predecessor_key_id, actor, p_operator_label)
  returning * into t;
  perform atum_private.app_intake_event('token_rotate', p_key_id, jsonb_build_object('principal', p_principal,
    'predecessor_key_id', p_predecessor_key_id, 'revoke_predecessor_at', p_revoke_predecessor_at), actor, p_operator_label);
  return atum_private.app_developer_token_json(t);
end $$;

create function atum.app_developer_token_revoke(p_admin text, p_operator_label text, p_key_id text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor text := atum_private.app_intake_admin(p_admin, p_operator_label);
  t atum_private.app_developer_tokens;
  replayed boolean;
begin
  select * into t from atum_private.app_developer_tokens where key_id = p_key_id for update;
  if not found then
    raise exception 'app_intake:not_found' using errcode = 'P0002';
  end if;
  replayed := t.revoked_at is not null;
  if not replayed then
    update atum_private.app_developer_tokens set revoked_at = clock_timestamp() where key_id = p_key_id returning * into t;
    perform atum_private.app_intake_event('token_revoke', p_key_id, jsonb_build_object('principal', t.principal), actor, p_operator_label);
  end if;
  return atum_private.app_developer_token_json(t) || jsonb_build_object('replayed', replayed);
end $$;

-- Constant-time compare (the 0315 helper). Revoked, expired, past-overlap and suspended all
-- answer the same refusal. Returns only the principal and key id, never stored material.
create function atum.app_developer_token_authenticate(p_key_id text, p_digest text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  t atum_private.app_developer_tokens;
  dev_state text;
  principal_state text;
begin
  if p_key_id is null or p_key_id !~ '^[A-Za-z0-9]{12}$' or p_digest is null or p_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'app_intake:unauthorized' using errcode = '42501';
  end if;
  select * into t from atum_private.app_developer_tokens where key_id = p_key_id;
  select d.state, p.state into dev_state, principal_state
  from atum_private.app_developers d
  join atum.principals p on p.id = d.principal
  where d.principal = t.principal;
  if t.key_id is null
    or not atum_private.bot_api_constant_time_equal(decode(t.digest, 'hex'), decode(p_digest, 'hex'))
    or t.revoked_at is not null
    or (t.expires_at is not null and t.expires_at <= clock_timestamp())
    or (t.revoke_after is not null and t.revoke_after <= clock_timestamp())
    or dev_state is distinct from 'active'
    or principal_state is distinct from 'active' then
    raise exception 'app_intake:unauthorized' using errcode = '42501';
  end if;
  update atum_private.app_developer_tokens set last_used_at = clock_timestamp() where key_id = t.key_id;
  return jsonb_build_object('principal', t.principal, 'key_id', t.key_id);
end $$;

-- Failed-auth windows: 60 per source address and 20 per key id per hour. A cost of 0 only
-- reports whether the subject is still allowed; 1 records one failure.
create function atum.app_intake_failure_check(p_bucket text, p_subject text, p_cost integer default 1)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  cap integer;
  window_at timestamptz := date_trunc('hour', clock_timestamp());
  n integer;
begin
  cap := case p_bucket when 'failed_auth_ip' then 60 when 'failed_auth_key' then 20 end;
  if cap is null or coalesce(octet_length(p_subject), 0) not between 1 and 255 or p_cost is null or p_cost not in (0, 1) then
    raise exception 'app_intake:invalid_request:failure_bucket' using errcode = '22023';
  end if;
  if p_cost = 0 then
    select f.count into n from atum_private.app_intake_failures f
    where f.bucket = p_bucket and f.subject = p_subject and f.window_start = window_at;
    n := coalesce(n, 0);
  else
    insert into atum_private.app_intake_failures as f(bucket, subject, window_start, count)
    values (p_bucket, p_subject, window_at, 1)
    on conflict (bucket, subject, window_start) do update set count = f.count + 1
    returning f.count into n;
  end if;
  return jsonb_build_object(
    'allowed', case when p_cost = 0 then n < cap else n <= cap end,
    'count', n,
    'retry_after_seconds', greatest(1, ceil(extract(epoch from window_at + interval '1 hour' - clock_timestamp()))::integer));
end $$;

-- ---------------------------------------------------------------------------
-- Developer intake (service_role; own resources only)
-- ---------------------------------------------------------------------------

-- The bundle manifest's declared files, checked against the submission. The Shell has
-- already parsed both with the C1a schemas and recomputed bundle_id; this is the
-- independent database check (2.14), and the only source of the frozen entries.
create function atum_private.app_submission_manifest_problem(p_submission text, p_manifest text) returns text
language plpgsql stable set search_path = '' as $$
declare
  sub jsonb;
  man jsonb;
  hex_re constant text := '^[0-9a-f]{64}$';
  path_re constant text := '^[A-Za-z0-9][A-Za-z0-9._-]*(/[A-Za-z0-9][A-Za-z0-9._-]*)*$';
  n integer;
begin
  if p_submission is null or octet_length(p_submission) not between 2 and 2097152
    or p_manifest is null or octet_length(p_manifest) not between 2 and 2097152 then
    return 'size';
  end if;
  begin
    sub := p_submission::jsonb;
    man := p_manifest::jsonb;
  exception when others then
    return 'json';
  end;
  if p_submission is not json object with unique keys or p_manifest is not json object with unique keys
    or right(p_manifest, 1) <> E'\n' or right(p_manifest, 2) = E'\n\n' or right(p_submission, 1) = E'\n' then
    return 'json';
  end if;
  if sub -> 'profile' is distinct from '"atum.app-submission/2"'::jsonb then return 'submission.profile'; end if;
  if not atum_private.app_registry_json_string(sub -> 'declared_origin',
      '^https://[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?(:[0-9]{1,5})?$') then return 'submission.declared_origin'; end if;
  if not atum_private.app_registry_json_string(sub -> 'app_revision', '^[0-9a-f]{40}$') then return 'submission.app_revision'; end if;
  if not atum_private.app_registry_json_string(sub #> '{identity,requested_slug}', '^[a-z][a-z0-9]{1,31}$') then
    return 'submission.identity.requested_slug';
  end if;
  if man -> 'profile' is distinct from '"atum.app-submission-bundle/2"'::jsonb then return 'manifest.profile'; end if;
  if not atum_private.app_registry_json_string(man -> 'bundle_id', hex_re) then return 'manifest.bundle_id'; end if;
  if man ->> 'submission_digest' is distinct from atum_private.app_registry_sha256(p_submission) then
    return 'manifest.submission_digest';
  end if;
  if man ->> 'submission_sha256' is distinct from atum_private.app_registry_sha256(p_submission || E'\n') then
    return 'manifest.submission_sha256';
  end if;
  if man ->> 'app_revision' is distinct from sub ->> 'app_revision' then return 'manifest.app_revision'; end if;
  if jsonb_typeof(man -> 'bundle_files') is distinct from 'array'
    or jsonb_array_length(man -> 'bundle_files') not between 5 and 128 + 17 + 3 then
    return 'manifest.bundle_files';
  end if;
  if exists (select 1 from jsonb_array_elements(man -> 'bundle_files') e
    where not (atum_private.json_keys_exact(e, array['role','path','sha256','bytes'])
      and atum_private.app_registry_json_string(e -> 'role', '^(submission|report|input|asset|source)$')
      and atum_private.app_registry_json_string(e -> 'path', path_re) and char_length(e ->> 'path') <= 255
      and atum_private.app_registry_json_string(e -> 'sha256', hex_re)
      and atum_private.json_int(e -> 'bytes', 0, 8388608) is not null)) then
    return 'manifest.bundle_files.entry';
  end if;
  -- Named twice, or the manifest listed inside itself, including case-folded collisions.
  select count(distinct lower(e ->> 'path')) into n from jsonb_array_elements(man -> 'bundle_files') e;
  if n <> jsonb_array_length(man -> 'bundle_files')
    or exists (select 1 from jsonb_array_elements(man -> 'bundle_files') e where lower(e ->> 'path') = 'manifest.json') then
    return 'manifest.bundle_files.duplicate';
  end if;
  -- One upload hash cannot have two sizes (the object key is <submission>/<sha256>).
  if exists (select 1 from jsonb_array_elements(man -> 'bundle_files') e
    group by e ->> 'sha256' having count(distinct e -> 'bytes') > 1) then
    return 'manifest.bundle_files.hash_size';
  end if;
  if (select count(*) from jsonb_array_elements(man -> 'bundle_files') e
      where e ->> 'role' = 'submission' and e ->> 'path' = 'submission.json'
        and e ->> 'sha256' = man ->> 'submission_sha256'
        and (e ->> 'bytes')::bigint = octet_length(p_submission) + 1) <> 1
    or (select count(*) from jsonb_array_elements(man -> 'bundle_files') e where e ->> 'role' = 'submission') <> 1 then
    return 'manifest.bundle_files.submission';
  end if;
  if (select count(*) from jsonb_array_elements(man -> 'bundle_files') e
      where e ->> 'role' = 'report' and e ->> 'path' = 'conformance-report.json' and (e ->> 'bytes')::bigint > 0) <> 1
    or (select count(*) from jsonb_array_elements(man -> 'bundle_files') e where e ->> 'role' = 'report') <> 1 then
    return 'manifest.bundle_files.report';
  end if;
  if (select count(*) from jsonb_array_elements(man -> 'bundle_files') e
      where e ->> 'role' = 'source' and e ->> 'path' = 'source.tar' and (e ->> 'bytes')::bigint between 1 and 4194304) <> 1
    or (select count(*) from jsonb_array_elements(man -> 'bundle_files') e where e ->> 'role' = 'source') <> 1 then
    return 'manifest.bundle_files.source';
  end if;
  if not exists (select 1 from jsonb_array_elements(man -> 'bundle_files') e where e ->> 'role' = 'input')
    or exists (select 1 from jsonb_array_elements(man -> 'bundle_files') e
               where e ->> 'role' = 'input' and e ->> 'path' !~ '^atum/') then
    return 'manifest.bundle_files.input';
  end if;
  if not exists (select 1 from jsonb_array_elements(man -> 'bundle_files') e where e ->> 'role' = 'asset')
    or exists (select 1 from jsonb_array_elements(man -> 'bundle_files') e
               where e ->> 'role' = 'asset' and (e ->> 'path' !~ '^assets/[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'
                 or (e ->> 'bytes')::bigint = 0)) then
    return 'manifest.bundle_files.asset';
  end if;
  -- The icon the submission names must be carried.
  if not exists (select 1 from jsonb_array_elements(man -> 'bundle_files') e
    where e ->> 'role' = 'asset' and e ->> 'path' = 'assets/' || (sub #>> '{identity,icon,file}')
      and e ->> 'sha256' = sub #>> '{identity,icon,sha256}' and e -> 'bytes' = sub #> '{identity,icon,bytes}') then
    return 'manifest.bundle_files.icon';
  end if;
  if (select sum((e ->> 'bytes')::bigint) from jsonb_array_elements(man -> 'bundle_files') e)
     + octet_length(p_manifest) > 8388608 then
    return 'manifest.bundle_files.size';
  end if;
  return null;
end $$;

create function atum.app_submission_begin(
  p_principal uuid, p_submission text, p_manifest text,
  p_predecessor_version_id uuid, p_supersedes_submission_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  dev atum_private.app_developers;
  problem text;
  man jsonb;
  origin text;
  existing atum_private.app_submissions;
  owner atum_private.app_origin_owners;
  created atum_private.app_submissions;
  used integer;
begin
  -- Serializes one developer's begins, so the open-count and daily budgets hold.
  select * into dev from atum_private.app_developers where principal = p_principal for update;
  if not found or dev.state <> 'active'
    or not exists (select 1 from atum.principals p where p.id = dev.principal and p.state = 'active') then
    raise exception 'app_intake:unauthorized' using errcode = '42501';
  end if;
  problem := atum_private.app_submission_manifest_problem(p_submission, p_manifest);
  if problem is not null then
    raise exception 'app_intake:invalid_request:%', problem using errcode = '22023';
  end if;
  man := p_manifest::jsonb;
  origin := (p_submission::jsonb) ->> 'declared_origin';

  -- A retry of an open submission returns it and reserves nothing.
  select * into existing from atum_private.app_submissions s
  where s.developer = p_principal and s.bundle_id = man ->> 'bundle_id'
    and s.state = any(atum_private.app_submission_open_states());
  if found then
    return atum_private.app_submission_view(existing) || jsonb_build_object('replayed', true);
  end if;

  -- Early feedback only; the binding comparison is under lock at acceptance (2.12).
  -- A non-owner can never name another developer's submission as a predecessor.
  select * into owner from atum_private.app_origin_owners where normalized_origin = origin;
  if (owner.developer is distinct from p_principal and p_supersedes_submission_id is not null)
    or (owner.developer = p_principal and p_supersedes_submission_id is distinct from owner.latest_accepted_submission) then
    raise exception 'app_intake:stale_revision' using errcode = 'PT409';
  end if;

  if (select count(*) from atum_private.app_submissions s
      where s.developer = p_principal and s.state = any(atum_private.app_submission_open_states())) >= 3 then
    raise exception 'app_intake:budget_exceeded:open_submissions' using errcode = 'PT429';
  end if;
  used := null;
  insert into atum_private.app_developer_budgets as b(developer, day, submissions, bytes)
  values (p_principal, (clock_timestamp() at time zone 'UTC')::date, 1, 0)
  on conflict (developer, day) do update set submissions = b.submissions + 1 where b.submissions < 10
  returning b.submissions into used;
  if used is null then
    raise exception 'app_intake:budget_exceeded:daily_submissions' using errcode = 'PT429';
  end if;

  insert into atum_private.app_submissions(developer, normalized_origin, submission, submission_digest, bundle_id,
    manifest, manifest_sha256, predecessor_version_id, supersedes_submission_id)
  values (p_principal, origin, p_submission, atum_private.app_registry_sha256(p_submission), man ->> 'bundle_id',
    p_manifest, atum_private.app_registry_sha256(p_manifest), p_predecessor_version_id, p_supersedes_submission_id)
  returning * into created;
  insert into atum_private.app_submission_files(submission_id, path, role, sha256, bytes)
  select created.id, 'MANIFEST.json', 'manifest', created.manifest_sha256, octet_length(p_manifest)
  union all
  select created.id, e ->> 'path', e ->> 'role', e ->> 'sha256', (e ->> 'bytes')::bigint
  from jsonb_array_elements(man -> 'bundle_files') e;
  update atum_private.app_submissions set files_sealed = true where id = created.id returning * into created;
  return atum_private.app_submission_view(created) || jsonb_build_object('replayed', false);
end $$;

create function atum.app_developer_budget(p_principal uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'day', d.day,
    'submissions', coalesce(b.submissions, 0),
    'bytes', coalesce(b.bytes, 0),
    'remaining_submissions', 10 - coalesce(b.submissions, 0),
    'remaining_bytes', 33554432 - coalesce(b.bytes, 0),
    'open_submissions', (select count(*) from atum_private.app_submissions s
      where s.developer = p_principal and s.state = any(atum_private.app_submission_open_states())))
  from (select (clock_timestamp() at time zone 'UTC')::date as day) d
  left join atum_private.app_developer_budgets b on b.developer = p_principal and b.day = d.day
$$;

-- Receipt for one expected path. Only while `uploading`; the object must already be in the
-- quarantine bucket; the hash and size must equal the frozen entry. A repair of a `missing`
-- object is the same call. Bytes count against the daily budget once per stored object.
create function atum.app_submission_file_stored(
  p_principal uuid, p_submission uuid, p_path text, p_sha256 text, p_bytes bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s atum_private.app_submissions;
  f atum_private.app_submission_files;
  used bigint;
begin
  select * into s from atum_private.app_submissions where id = p_submission and developer = p_principal for update;
  if not found then
    raise exception 'app_intake:not_found' using errcode = 'P0002';
  end if;
  if s.state <> 'uploading' then
    raise exception 'app_intake:invalid_state' using errcode = 'PT409';
  end if;
  select * into f from atum_private.app_submission_files where submission_id = s.id and path = p_path for update;
  if not found then
    raise exception 'app_intake:file_not_expected' using errcode = '22023';
  end if;
  if p_sha256 is distinct from f.sha256 or p_bytes is distinct from f.bytes then
    raise exception 'app_intake:file_mismatch' using errcode = '22023';
  end if;
  if not atum_private.app_intake_object_present(s.id, f.sha256) then
    raise exception 'app_intake:temporarily_unavailable:object_missing' using errcode = 'PT503';
  end if;
  if f.storage_state <> 'stored' then
    if not exists (select 1 from atum_private.app_submission_files o
                   where o.submission_id = s.id and o.sha256 = f.sha256 and o.storage_state = 'stored') then
      used := null;
      insert into atum_private.app_developer_budgets as b(developer, day, submissions, bytes)
      values (s.developer, (clock_timestamp() at time zone 'UTC')::date, 0, f.bytes)
      on conflict (developer, day) do update set bytes = b.bytes + excluded.bytes
        where b.bytes + excluded.bytes <= 33554432
      returning b.bytes into used;
      if used is null then
        raise exception 'app_intake:budget_exceeded:daily_bytes' using errcode = 'PT429';
      end if;
    end if;
    update atum_private.app_submission_files
    set storage_state = 'stored', stored_at = clock_timestamp(), verified_at = clock_timestamp()
    where submission_id = s.id and path = f.path;
  end if;
  return jsonb_build_object('path', f.path, 'sha256', f.sha256, 'bytes', f.bytes,
    'replayed', f.storage_state = 'stored', 'submission', atum_private.app_submission_view(s));
end $$;

-- `uploading` -> `received` only when every expected file is stored and its object is
-- present. Otherwise lists what is missing and changes no state.
create function atum.app_submission_complete(p_principal uuid, p_submission uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s atum_private.app_submissions;
  missing jsonb;
begin
  select * into s from atum_private.app_submissions where id = p_submission and developer = p_principal for update;
  if not found then
    raise exception 'app_intake:not_found' using errcode = 'P0002';
  end if;
  if s.state <> 'uploading' then
    if s.received_at is not null then
      return jsonb_build_object('complete', true, 'replayed', true, 'submission', atum_private.app_submission_view(s));
    end if;
    raise exception 'app_intake:invalid_state' using errcode = 'PT409';
  end if;
  -- A receipt whose object has since disappeared is not a stored file.
  update atum_private.app_submission_files f set storage_state = 'missing', verified_at = null
  where f.submission_id = s.id and f.storage_state = 'stored'
    and not atum_private.app_intake_object_present(s.id, f.sha256);
  select jsonb_agg(jsonb_build_object('role', f.role, 'path', f.path, 'sha256', f.sha256, 'bytes', f.bytes,
      'storage_state', f.storage_state) order by f.path collate "C")
  into missing
  from atum_private.app_submission_files f where f.submission_id = s.id and f.storage_state <> 'stored';
  if missing is not null then
    return jsonb_build_object('complete', false, 'missing', missing, 'submission', atum_private.app_submission_view(s));
  end if;
  update atum_private.app_submissions set state = 'received', received_at = clock_timestamp()
  where id = s.id returning * into s;
  return jsonb_build_object('complete', true, 'replayed', false, 'submission', atum_private.app_submission_view(s));
end $$;

create function atum.app_submission_status(p_principal uuid, p_submission uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s atum_private.app_submissions;
begin
  select * into s from atum_private.app_submissions where id = p_submission and developer = p_principal;
  if not found then
    raise exception 'app_intake:not_found' using errcode = 'P0002';
  end if;
  return atum_private.app_submission_view(s);
end $$;

create function atum.app_submission_list(p_principal uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(atum_private.app_submission_view(x.s) order by (x.s).begun_at desc, (x.s).id), '[]'::jsonb)
  from (select s from atum_private.app_submissions s where s.developer = p_principal
        order by s.begun_at desc, s.id limit 100) x
$$;

-- Issues a challenge for a complete bundle (`received`), or rotates an unconsumed one.
-- The Shell generates the 32-byte token and shows it once; only its digest is stored.
create function atum.app_submission_challenge_issue(
  p_principal uuid, p_submission uuid, p_token_digest text, p_reissue boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  origin text := atum_private.app_submission_origin_of(p_principal, p_submission);
  s atum_private.app_submissions;
  c atum_private.app_submission_challenges;
  now_at timestamptz := clock_timestamp();
begin
  if p_token_digest is null or p_token_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'app_intake:invalid_request:token_digest' using errcode = '22023';
  end if;
  perform 1 from atum_private.app_origin_owners where normalized_origin = origin for update;
  select * into s from atum_private.app_submissions where id = p_submission for update;
  if s.state = 'received' then
    insert into atum_private.app_submission_challenges(submission_id, normalized_origin, token_digest, issued_at, expires_at)
    values (s.id, s.normalized_origin, p_token_digest, now_at, now_at + interval '30 minutes')
    returning * into c;
    update atum_private.app_submissions set state = 'awaiting_domain_proof', problems = '[]'::jsonb
    where id = s.id returning * into s;
  elsif s.state = 'awaiting_domain_proof' and coalesce(p_reissue, false) then
    select * into c from atum_private.app_submission_challenges where submission_id = s.id for update;
    if c.attempts >= 10 then
      raise exception 'app_intake:invalid_state:proof_attempts_exhausted' using errcode = 'PT409';
    end if;
    update atum_private.app_submission_challenges
    set token_digest = p_token_digest, issued_at = now_at, expires_at = now_at + interval '30 minutes',
        matched_at = null
    where submission_id = s.id returning * into c;
  elsif s.state = 'awaiting_domain_proof' then
    return jsonb_build_object('issued', false, 'submission', atum_private.app_submission_view(s));
  else
    raise exception 'app_intake:invalid_state' using errcode = 'PT409';
  end if;
  return jsonb_build_object('issued', true, 'expires_at', atum_private.app_intake_ts(c.expires_at),
    'submission', atum_private.app_submission_view(s));
end $$;

-- One proof attempt. `p_token_digest` is the SHA-256 of the body the Shell's guarded fetch
-- read, or null when the fetch failed. Every attempt that reaches the comparison counts and
-- commits. A match claims the origin atomically: the first valid proof inserts the owner row
-- and any other developer gets `origin_owned`.
create function atum.app_submission_domain_verified(p_principal uuid, p_submission uuid, p_token_digest text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  origin text := atum_private.app_submission_origin_of(p_principal, p_submission);
  owner atum_private.app_origin_owners;
  s atum_private.app_submissions;
  c atum_private.app_submission_challenges;
  outcome text;
begin
  if p_token_digest is not null and p_token_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'app_intake:invalid_request:token_digest' using errcode = '22023';
  end if;
  select * into owner from atum_private.app_origin_owners where normalized_origin = origin for update;
  select * into s from atum_private.app_submissions where id = p_submission for update;
  select * into c from atum_private.app_submission_challenges where submission_id = s.id for update;
  if c.consumed_at is not null then
    return jsonb_build_object('outcome', 'verified', 'replayed', true, 'submission', atum_private.app_submission_view(s));
  end if;
  if s.state <> 'awaiting_domain_proof' or c.submission_id is null then
    raise exception 'app_intake:invalid_state' using errcode = 'PT409';
  end if;
  if c.attempts >= 10 then
    raise exception 'app_intake:invalid_state:proof_attempts_exhausted' using errcode = 'PT409';
  end if;
  update atum_private.app_submission_challenges set attempts = attempts + 1 where submission_id = s.id;
  outcome := case
    when c.expires_at <= clock_timestamp() then 'expired'
    when p_token_digest is null
      or not atum_private.bot_api_constant_time_equal(decode(c.token_digest, 'hex'), decode(p_token_digest, 'hex')) then 'mismatch'
  end;
  if outcome is null then
    if owner.normalized_origin is null then
      insert into atum_private.app_origin_owners(normalized_origin, developer, first_proof_submission)
      values (origin, s.developer, s.id)
      on conflict (normalized_origin) do nothing;
      select * into owner from atum_private.app_origin_owners where normalized_origin = origin for update;
    end if;
    if owner.developer <> s.developer then
      outcome := 'origin_owned';
      update atum_private.app_submission_challenges set matched_at = clock_timestamp() where submission_id = s.id;
    else
      outcome := 'verified';
      update atum_private.app_submission_challenges set consumed_at = clock_timestamp(), matched_at = null where submission_id = s.id;
      update atum_private.app_submissions set state = 'pending_review', problems = '[]'::jsonb
      where id = s.id returning * into s;
    end if;
  end if;
  if outcome <> 'verified' then
    update atum_private.app_submissions set problems = jsonb_build_array(jsonb_build_object(
      'code', 'domain_proof_' || outcome, 'path', null, 'message', case outcome
        when 'expired' then 'The challenge expired. Request a new token and serve it.'
        when 'mismatch' then 'The proof path did not answer 200 with exactly the challenge token.'
        else 'Another developer has proven control of this origin.' end))
    where id = s.id returning * into s;
  end if;
  return jsonb_build_object('outcome', outcome, 'replayed', false, 'submission', atum_private.app_submission_view(s));
end $$;

-- 2.12 racing withdrawal: any state before `live` becomes `withdrawn`; once live, the request
-- is recorded and never changes live state.
create function atum.app_submission_withdraw(p_principal uuid, p_submission uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  origin text := atum_private.app_submission_origin_of(p_principal, p_submission);
  s atum_private.app_submissions;
  replayed boolean := false;
begin
  perform 1 from atum_private.app_origin_owners where normalized_origin = origin for update;
  select * into s from atum_private.app_submissions where id = p_submission for update;
  if s.state in ('uploading','received','awaiting_domain_proof','pending_review','changes_requested','accepted','staged') then
    update atum_private.app_submissions set state = 'withdrawn' where id = s.id returning * into s;
  elsif s.state in ('live','rolled_back') then
    if s.withdrawal_requested_at is null then
      update atum_private.app_submissions set withdrawal_requested_at = clock_timestamp() where id = s.id returning * into s;
    else
      replayed := true;
    end if;
  elsif s.state = 'withdrawn' then
    replayed := true;
  else
    raise exception 'app_intake:invalid_state' using errcode = 'PT409';
  end if;
  return atum_private.app_submission_view(s) || jsonb_build_object('replayed', replayed);
end $$;

-- ---------------------------------------------------------------------------
-- Admin routes (service_role; actor from the verified admin session)
-- ---------------------------------------------------------------------------

create function atum.app_submission_admin_list(p_state text default null, p_limit integer default 100)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if p_limit is null or p_limit not between 1 and 100
    or (p_state is not null and p_state not in ('uploading','received','awaiting_domain_proof','pending_review',
      'changes_requested','rejected','accepted','staged','live','rolled_back','withdrawn','superseded','expired')) then
    raise exception 'app_intake:invalid_request:filter' using errcode = '22023';
  end if;
  return (select coalesce(jsonb_agg(atum_private.app_submission_admin_view(x.s, false)
      order by (x.s).begun_at desc, (x.s).id), '[]'::jsonb)
    from (select s from atum_private.app_submissions s where p_state is null or s.state = p_state
          order by s.begun_at desc, s.id limit p_limit) x);
end $$;

create function atum.app_submission_admin_read(p_submission uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s atum_private.app_submissions;
begin
  select * into s from atum_private.app_submissions where id = p_submission;
  if not found then
    raise exception 'app_intake:not_found' using errcode = 'P0002';
  end if;
  return atum_private.app_submission_admin_view(s, true);
end $$;

-- Closed decisions and reasons. `accept` locks the origin-owner row, then the submission,
-- requires the owner's latest accepted submission to be not distinct from this submission's
-- `supersedes_submission_id`, and advances it in the same transaction (2.12).
create function atum.app_submission_review(
  p_admin text, p_operator_label text, p_submission uuid, p_decision text, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor text := atum_private.app_intake_admin(p_admin, p_operator_label);
  origin text := atum_private.app_submission_origin_of(null, p_submission);
  owner atum_private.app_origin_owners;
  s atum_private.app_submissions;
begin
  if p_decision is null or p_decision not in ('accept','request_changes','reject')
    or (p_decision = 'accept') <> (p_reason is null)
    or (p_reason is not null and p_reason not in ('conformance_failed','local_conformance_unsupported',
      'domain_proof_invalid','identity_unacceptable','legal_unacceptable','requests_unacceptable',
      'surface_unacceptable','look_unacceptable','policy','storage_fault')) then
    raise exception 'app_intake:invalid_request:decision' using errcode = '22023';
  end if;
  select * into owner from atum_private.app_origin_owners where normalized_origin = origin for update;
  select * into s from atum_private.app_submissions where id = p_submission for update;
  if s.state <> 'pending_review' then
    if s.decision = p_decision and s.decision_reason is not distinct from p_reason and s.reviewed_by = actor then
      return atum_private.app_submission_admin_view(s, false) || jsonb_build_object('replayed', true);
    end if;
    raise exception 'app_intake:invalid_state' using errcode = 'PT409';
  end if;
  if p_decision = 'accept' then
    if owner.normalized_origin is null or owner.developer <> s.developer then
      raise exception 'app_intake:origin_owned' using errcode = 'PT403';
    end if;
    if owner.latest_accepted_submission is distinct from s.supersedes_submission_id then
      raise exception 'app_intake:stale_revision' using errcode = 'PT409';
    end if;
    update atum_private.app_origin_owners set latest_accepted_submission = s.id where normalized_origin = origin;
  end if;
  update atum_private.app_submissions
  set state = case p_decision when 'accept' then 'accepted' when 'reject' then 'rejected' else 'changes_requested' end,
      decision = p_decision, decision_reason = p_reason, reviewed_by = actor, reviewed_at = clock_timestamp(),
      review_operator_label = p_operator_label
  where id = s.id returning * into s;
  return atum_private.app_submission_admin_view(s, false) || jsonb_build_object('replayed', false);
end $$;

-- ---------------------------------------------------------------------------
-- Authority (atum_app_registry_authority)
-- ---------------------------------------------------------------------------

create function atum.app_submission_read_for_stage(p_submission uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s atum_private.app_submissions;
begin
  perform atum_private.app_registry_label(null);
  select * into s from atum_private.app_submissions where id = p_submission;
  if not found then
    raise exception 'refused:submission_missing' using errcode = 'P0002';
  end if;
  -- Before staging, the binding exists on the origin only. A direct apply
  -- must sign the same app id it will resolve again under the owner lock.
  if s.state = 'accepted' and s.app_id is null then
    select o.app_id into s.app_id from atum_private.app_origin_owners o
    where o.normalized_origin = s.normalized_origin and o.developer = s.developer;
  end if;
  return atum_private.app_submission_admin_view(s, true) || jsonb_build_object(
    'challenge', (select jsonb_build_object('token_digest', c.token_digest,
        'proven_at', atum_private.app_intake_ts(c.consumed_at), 'normalized_origin', c.normalized_origin)
      from atum_private.app_submission_challenges c where c.submission_id = s.id),
    'reviewed_at', atum_private.app_intake_ts(s.reviewed_at),
    'review_record', (select jsonb_build_object('review_digest', r.review_digest, 'operation_id', r.operation_id,
        'record', r.record) from atum_private.app_review_records r where r.submission_id = s.id),
    'rechecks', (select coalesce(jsonb_agg(jsonb_build_object('operation_id', k.operation_id, 'phase', k.phase,
        'checked_at', atum_private.app_intake_ts(k.checked_at), 'outcome', k.outcome) order by k.id), '[]'::jsonb)
      from atum_private.app_submission_domain_rechecks k where k.submission_id = s.id));
end $$;

-- Marks `staged` (from accepted, after the origin is bound) and `superseded`; `rolled_back`
-- (from live) is the executor's, inside the rollback transaction.
create function atum.app_submission_mark(p_operator_label text, p_submission uuid, p_state text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  origin text;
  owner atum_private.app_origin_owners;
  s atum_private.app_submissions;
  previous text;
begin
  if p_state is null or p_state not in ('staged','superseded','rolled_back') then
    raise exception 'refused:submission_mark_invalid' using errcode = '22023';
  end if;
  if p_state = 'rolled_back' and not has_function_privilege(session_user,
      'atum_private.app_submission_lock_for_apply(uuid,uuid,text,text,jsonb)', 'EXECUTE') then
    raise exception 'app_registry_executor_required' using errcode = '42501';
  end if;
  select x.normalized_origin into origin from atum_private.app_submissions x where x.id = p_submission;
  if origin is null then
    raise exception 'refused:submission_missing' using errcode = 'P0002';
  end if;
  select * into owner from atum_private.app_origin_owners where normalized_origin = origin for update;
  select * into s from atum_private.app_submissions where id = p_submission for update;
  previous := s.state;
  if s.state = p_state and p_state <> 'staged' then
    return atum_private.app_submission_admin_view(s, false) || jsonb_build_object('replayed', true);
  end if;
  if p_state = 'staged' then
    if s.state not in ('accepted','staged') then
      raise exception 'refused:submission_state' using errcode = 'PT409';
    end if;
    if owner.app_id is null or owner.developer <> s.developer or owner.latest_accepted_submission is distinct from s.id then
      raise exception 'refused:submission_not_bound' using errcode = 'PT409';
    end if;
    -- Early comparison, including retries. Apply repeats it under the app lock.
    if s.predecessor_version_id is distinct from (select a.active_version_id from atum.apps a where a.id = owner.app_id) then
      raise exception 'refused:review_record_drift:predecessor_version_id' using errcode = '22023';
    end if;
    if s.state = 'staged' then
      return atum_private.app_submission_admin_view(s, false) || jsonb_build_object('replayed', true);
    end if;
    update atum_private.app_submissions set state = 'staged', app_id = owner.app_id where id = s.id returning * into s;
  elsif p_state = 'rolled_back' then
    if s.state <> 'live' then
      raise exception 'refused:submission_state' using errcode = 'PT409';
    end if;
    update atum_private.app_submissions set state = 'rolled_back' where id = s.id returning * into s;
  else
    if s.state in ('rejected','withdrawn','expired') then
      raise exception 'refused:submission_state' using errcode = 'PT409';
    end if;
    update atum_private.app_submissions set state = 'superseded' where id = s.id returning * into s;
  end if;
  perform atum_private.app_intake_event('submission_mark', s.id::text,
    jsonb_build_object('from', previous, 'to', p_state), session_user, label);
  return atum_private.app_submission_admin_view(s, false) || jsonb_build_object('replayed', false);
end $$;

-- Binds a proven origin to the app the authority reserved (app_registry_reserve). One app
-- has one origin; a bound origin is never rebound.
create function atum.app_origin_bind_app(p_operator_label text, p_origin text, p_app_id uuid, p_slug text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  owner atum_private.app_origin_owners;
  target atum.apps;
begin
  select * into owner from atum_private.app_origin_owners where normalized_origin = p_origin for update;
  if not found then
    raise exception 'refused:origin_missing' using errcode = 'P0002';
  end if;
  -- Read without a row lock: the promotion body locks the app before the owner row.
  select * into target from atum.apps where id = p_app_id;
  if not found or target.slug is distinct from p_slug then
    raise exception 'refused:app_missing' using errcode = 'P0002';
  end if;
  if owner.app_id is not null then
    if owner.app_id = p_app_id and owner.assigned_slug = p_slug then
      return to_jsonb(owner) || jsonb_build_object('replayed', true);
    end if;
    raise exception 'refused:origin_bound' using errcode = 'PT409';
  end if;
  if exists (select 1 from atum_private.app_origin_owners o where o.app_id = p_app_id or o.assigned_slug = p_slug) then
    raise exception 'refused:app_bound' using errcode = 'PT409';
  end if;
  update atum_private.app_origin_owners set app_id = p_app_id, assigned_slug = p_slug
  where normalized_origin = p_origin returning * into owner;
  perform atum_private.app_intake_event('origin_bind_app', p_origin,
    jsonb_build_object('app_id', p_app_id, 'slug', p_slug), session_user, label);
  return to_jsonb(owner) || jsonb_build_object('replayed', false);
end $$;

-- Transfer after a fresh proof by the new developer: one of their submissions for this
-- origin is awaiting proof and its served token matched within the last 24 hours. The
-- previous owner's open submissions become `superseded`. The accepted-revision chain
-- restarts with the new owner, whose next acceptance names no previous revision.
create function atum.app_origin_transfer(p_operator_label text, p_origin text, p_to_developer uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  label text := atum_private.app_registry_label(p_operator_label);
  owner atum_private.app_origin_owners;
  superseded integer;
begin
  if p_reason is null or length(btrim(p_reason)) not between 3 and 200 then
    raise exception 'refused:transfer_invalid' using errcode = '22023';
  end if;
  select * into owner from atum_private.app_origin_owners where normalized_origin = p_origin for update;
  if not found then
    raise exception 'refused:origin_missing' using errcode = 'P0002';
  end if;
  if owner.developer = p_to_developer then
    raise exception 'refused:transfer_same_developer' using errcode = 'PT409';
  end if;
  if not exists (select 1 from atum_private.app_developers d where d.principal = p_to_developer and d.state = 'active') then
    raise exception 'refused:developer_missing' using errcode = 'P0002';
  end if;
  if not exists (select 1 from atum_private.app_submissions s
                 join atum_private.app_submission_challenges c on c.submission_id = s.id
                 where s.developer = p_to_developer and s.normalized_origin = p_origin
                   and s.state = 'awaiting_domain_proof' and c.matched_at > clock_timestamp() - interval '24 hours') then
    raise exception 'refused:transfer_proof_required' using errcode = 'PT409';
  end if;
  with victims as (
    select s.id from atum_private.app_submissions s
    where s.normalized_origin = p_origin and s.developer = owner.developer
      and s.state in ('uploading','received','awaiting_domain_proof','pending_review','changes_requested','accepted','staged')
    order by s.id for update)
  update atum_private.app_submissions s set state = 'superseded' from victims v where s.id = v.id;
  get diagnostics superseded = row_count;
  update atum_private.app_origin_owners
  set developer = p_to_developer, transferred_from = owner.developer,
      transferred_authenticated_actor = session_user, transferred_operator_label = label,
      transferred_at = clock_timestamp(), latest_accepted_submission = null
  where normalized_origin = p_origin returning * into owner;
  perform atum_private.app_intake_event('origin_transfer', p_origin, jsonb_build_object(
    'from', owner.transferred_from, 'to', p_to_developer, 'reason', p_reason, 'superseded', superseded), session_user, label);
  return to_jsonb(owner) || jsonb_build_object('superseded', superseded);
end $$;

-- ---------------------------------------------------------------------------
-- Executor: the locked comparison and storage at apply (2.12 steps 1-6)
-- ---------------------------------------------------------------------------

create function atum_private.app_submission_lock_for_apply(
  p_operation uuid, p_submission uuid, p_review_record text, p_statement text, p_rechecks jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s_stmt jsonb;
  rec jsonb;
  digest text;
  origin text;
  owner atum_private.app_origin_owners;
  s atum_private.app_submissions;
  c atum_private.app_submission_challenges;
  stored atum_private.app_review_records;
  pinned uuid;
  drift text;
  sign_at timestamptz;
  apply_at timestamptz;
  reactivation boolean := false;
  hex_re constant text := '^[0-9a-f]{64}$';
begin
  if not has_function_privilege(session_user,
      'atum_private.app_submission_lock_for_apply(uuid,uuid,text,text,jsonb)', 'EXECUTE') then
    raise exception 'app_registry_executor_required' using errcode = '42501';
  end if;
  if p_operation is null or p_submission is null then
    raise exception 'refused:lock_for_apply_invalid' using errcode = '22023';
  end if;

  -- 1. Digest: the record passed in is the one the statement signed.
  s_stmt := atum_private.app_registry_statement(p_statement);
  if s_stmt ->> 'origin' <> 'submission' then
    raise exception 'refused:approval_statement_invalid:origin' using errcode = '22023';
  end if;
  if p_review_record is null or octet_length(p_review_record) not between 2 and 262144 then
    raise exception 'refused:review_record_invalid' using errcode = '22023';
  end if;
  digest := atum_private.app_registry_sha256(p_review_record);
  if digest is distinct from s_stmt ->> 'review_digest' then
    raise exception 'refused:review_digest_mismatch' using errcode = '22023';
  end if;
  begin
    rec := p_review_record::jsonb;
  exception when others then
    raise exception 'refused:review_record_invalid' using errcode = '22023';
  end;
  if p_review_record is not json object with unique keys
    or not atum_private.json_keys_exact(rec, array['profile','submission_id','submission_digest','bundle_id',
      'manifest_sha256','files','normalized_origin','developer','app_id','app_revision','supersedes_submission_id',
      'predecessor_version_id','operator_fields_sha256','grants','attestation','domain_proof','reviewed_by','reviewed_at'])
    or rec -> 'profile' is distinct from '"atum.app-review-record/1"'::jsonb
    or not atum_private.json_keys_exact(rec -> 'attestation',
      array['evidence_digest','deployed_revision','target_origin','protocol_tree_sha256','run_id'])
    or not atum_private.json_keys_exact(rec -> 'domain_proof', array['token_digest','proven_at'])
    or not atum_private.app_registry_json_string(rec -> 'operator_fields_sha256', hex_re)
    or not atum_private.app_registry_json_string(rec #> '{attestation,protocol_tree_sha256}', hex_re)
    or not atum_private.app_registry_json_string(rec #> '{attestation,run_id}', '^[A-Za-z0-9._-]{1,128}$')
    or jsonb_typeof(rec -> 'grants') is distinct from 'object'
    or jsonb_typeof(rec -> 'files') is distinct from 'array' then
    raise exception 'refused:review_record_invalid' using errcode = '22023';
  end if;
  if rec ->> 'submission_id' is distinct from p_submission::text then
    raise exception 'refused:review_record_drift:submission_id' using errcode = '22023';
  end if;
  -- The approval is for this app; its evidence is the attestation the record names.
  if s_stmt ->> 'app_id' is distinct from rec ->> 'app_id' then
    raise exception 'refused:review_record_drift:app_id' using errcode = '22023';
  end if;
  if s_stmt ->> 'evidence_digest' is distinct from rec #>> '{attestation,evidence_digest}' then
    raise exception 'refused:review_record_drift:evidence_digest' using errcode = '22023';
  end if;

  -- 2. Locks: origin-owner row first, submission row second.
  select x.normalized_origin into origin from atum_private.app_submissions x where x.id = p_submission;
  if origin is null then
    raise exception 'refused:submission_missing' using errcode = 'P0002';
  end if;
  if rec ->> 'normalized_origin' is distinct from origin then
    raise exception 'refused:review_record_drift:normalized_origin' using errcode = '22023';
  end if;
  select * into owner from atum_private.app_origin_owners where normalized_origin = origin for update;
  select * into s from atum_private.app_submissions where id = p_submission for update;
  select * into c from atum_private.app_submission_challenges where submission_id = s.id;

  -- A withdrawal that committed first wins (2.12 racing withdrawal).
  if s.state = 'withdrawn' then
    raise exception 'refused:submission_withdrawn' using errcode = 'PT409';
  end if;

  -- 3. Every bound input, one field at a time.
  if s.state = 'accepted' and s.app_id is null then
    s.app_id := owner.app_id;
  end if;
  if s.app_id is not null then
    select a.active_version_id into pinned from atum.apps a where a.id = s.app_id for update;
  end if;
  drift := case
    when rec ->> 'submission_digest' is distinct from s.submission_digest then 'submission_digest'
    when rec ->> 'bundle_id' is distinct from s.bundle_id then 'bundle_id'
    when rec ->> 'manifest_sha256' is distinct from s.manifest_sha256 then 'manifest_sha256'
    when rec -> 'files' is distinct from (
      select coalesce(jsonb_agg(jsonb_build_object('path', f.path, 'role', f.role, 'sha256', f.sha256, 'bytes', f.bytes)
        order by f.path collate "C"), '[]'::jsonb)
      from atum_private.app_submission_files f where f.submission_id = s.id) then 'files'
    when rec ->> 'developer' is distinct from s.developer::text then 'developer'
    when owner.normalized_origin is null or owner.developer is distinct from s.developer then 'owner_developer'
    when s.app_id is null or rec ->> 'app_id' is distinct from s.app_id::text then 'app_id'
    when owner.app_id is distinct from s.app_id then 'owner_app_id'
    when rec ->> 'app_revision' is distinct from (s.submission::jsonb) ->> 'app_revision' then 'app_revision'
    when rec -> 'supersedes_submission_id' is distinct from coalesce(to_jsonb(s.supersedes_submission_id), 'null'::jsonb)
      then 'supersedes_submission_id'
    when rec -> 'predecessor_version_id' is distinct from coalesce(to_jsonb(s.predecessor_version_id), 'null'::jsonb)
      then 'predecessor_version_id'
    when s.predecessor_version_id is distinct from pinned then 'predecessor_version_id'
    when c.submission_id is null or c.consumed_at is null
      or rec #>> '{domain_proof,token_digest}' is distinct from c.token_digest then 'domain_proof.token_digest'
    when rec #>> '{domain_proof,proven_at}' is distinct from atum_private.app_intake_ts(c.consumed_at) then 'domain_proof.proven_at'
    when s.reviewed_by is null or rec ->> 'reviewed_by' is distinct from s.reviewed_by then 'reviewed_by'
    when rec ->> 'reviewed_at' is distinct from atum_private.app_intake_ts(s.reviewed_at) then 'reviewed_at'
    when s.decision is distinct from 'accept' then 'decision'
    when not exists (select 1 from atum_private.app_attestation_evidence e
                     where e.evidence_digest = rec #>> '{attestation,evidence_digest}' and e.app_id = s.app_id)
      then 'attestation.evidence_digest'
    when rec #>> '{attestation,target_origin}' is distinct from s.normalized_origin then 'attestation.target_origin'
    when rec #>> '{attestation,deployed_revision}' is distinct from (s.submission::jsonb) ->> 'app_revision'
      then 'attestation.deployed_revision'
  end;
  if drift is not null then
    raise exception 'refused:review_record_drift:%', drift using errcode = '22023';
  end if;

  -- 4. The latest accepted revision is still this one.
  if owner.latest_accepted_submission is distinct from s.id then
    raise exception 'refused:stale_revision' using errcode = 'PT409';
  end if;

  -- Rechecks: one `sign` (from the approval sidecar) and one `apply`, both passed, the apply
  -- recheck at most five minutes old and never in the future.
  if not atum_private.json_keys_exact(p_rechecks, array['sign','apply'])
    or not atum_private.json_keys_exact(p_rechecks -> 'sign', array['checked_at','outcome'])
    or not atum_private.json_keys_exact(p_rechecks -> 'apply', array['checked_at','outcome'])
    or p_rechecks #>> '{sign,outcome}' is distinct from 'passed'
    or p_rechecks #>> '{apply,outcome}' is distinct from 'passed'
    or not atum_private.app_registry_json_string(p_rechecks #> '{sign,checked_at}',
      '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?Z$')
    or not atum_private.app_registry_json_string(p_rechecks #> '{apply,checked_at}',
      '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?Z$') then
    raise exception 'refused:recheck_invalid' using errcode = '22023';
  end if;
  sign_at := (p_rechecks #>> '{sign,checked_at}')::timestamptz;
  apply_at := (p_rechecks #>> '{apply,checked_at}')::timestamptz;
  if apply_at < clock_timestamp() - interval '5 minutes' or apply_at > clock_timestamp() + interval '30 seconds' then
    raise exception 'refused:recheck_stale' using errcode = 'PT409';
  end if;
  if sign_at > apply_at or sign_at < s.reviewed_at then
    raise exception 'refused:recheck_invalid' using errcode = '22023';
  end if;

  -- 5. State, and 6. storage.
  select * into stored from atum_private.app_review_records where submission_id = s.id;
  if s.state in ('accepted','staged') then
    if stored.review_digest is not null then
      raise exception 'refused:review_record_exists' using errcode = 'PT409';
    end if;
    insert into atum_private.app_review_records(review_digest, submission_id, operation_id, record, authenticated_actor)
    values (digest, s.id, p_operation, p_review_record, session_user);
  elsif s.state = 'rolled_back' then
    -- Reactivation: a fresh operation and a stored record with the same bytes; no row added.
    if stored.review_digest is null or stored.review_digest <> digest or stored.record <> p_review_record then
      raise exception 'refused:review_record_drift:stored_record' using errcode = '22023';
    end if;
    if stored.operation_id = p_operation
      or exists (select 1 from atum_private.app_submission_domain_rechecks k where k.operation_id = p_operation) then
      raise exception 'refused:operation_conflict' using errcode = 'PT409';
    end if;
    reactivation := true;
  else
    raise exception 'refused:submission_state' using errcode = 'PT409';
  end if;
  insert into atum_private.app_submission_domain_rechecks(submission_id, operation_id, phase, checked_at, outcome, authenticated_actor)
  values (s.id, p_operation, 'sign', sign_at, 'passed', session_user),
         (s.id, p_operation, 'apply', apply_at, 'passed', session_user);
  -- The origin's previous live revision is superseded by this one.
  update atum_private.app_submissions x set state = 'superseded'
  where x.normalized_origin = s.normalized_origin and x.id <> s.id and x.state in ('live','rolled_back');
  update atum_private.app_submissions set state = 'live', app_id = s.app_id where id = s.id returning * into s;
  return jsonb_build_object('submission_id', s.id, 'state', s.state, 'review_digest', digest,
    'operation_id', p_operation, 'reactivation', reactivation);
end $$;

-- ---------------------------------------------------------------------------
-- Cleanup (service_role; the Shell's cron deletes the listed objects through Storage)
-- ---------------------------------------------------------------------------

-- Expires stale submissions (no completion within 24 hours, no proof within 7 days, 30
-- days without a decision), marks stored files of `uploading` submissions whose object is
-- gone as `missing`, and lists quarantine objects to delete: those of rejected, withdrawn,
-- superseded, changes-requested and expired submissions, and `<uuid>/<sha256>` objects with
-- no expected file. Other key shapes (stage renditions) are left alone. Submission rows,
-- file rows, challenges and review records are kept as audit; only bytes are deleted.
create function atum.app_submission_cleanup(p_now timestamptz default clock_timestamp(), p_limit integer default 1000)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  expired integer;
  missing integer;
  failures integer;
  doomed text[];
begin
  if p_now is null or p_limit is null or p_limit not between 1 and 1000 then
    raise exception 'app_intake:invalid_request:cleanup' using errcode = '22023';
  end if;
  update atum_private.app_submissions s set state = 'expired'
  where (s.state = 'uploading' and s.begun_at < p_now - interval '24 hours')
     or (s.state in ('received','awaiting_domain_proof') and s.received_at < p_now - interval '7 days')
     or (s.state = 'pending_review' and s.received_at < p_now - interval '30 days');
  get diagnostics expired = row_count;

  update atum_private.app_submission_files f set storage_state = 'missing', verified_at = null
  from atum_private.app_submissions s
  where s.id = f.submission_id and s.state = 'uploading' and f.storage_state = 'stored'
    and not atum_private.app_intake_object_present(s.id, f.sha256);
  get diagnostics missing = row_count;

  -- Only `<uuid>/<sha256>` keys are cast, so other key shapes never reach the uuid cast.
  with keyed as materialized (
    select o.name, o.created_at, split_part(o.name, '/', 1) as sub_text, split_part(o.name, '/', 2) as sha
    from storage.objects o
    where o.bucket_id = 'app-submission-quarantine'
      and o.name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{64}$'),
  candidates as (
    select k.name, k.created_at from keyed k
    where not exists (select 1 from atum_private.app_submission_files f
            where f.submission_id = k.sub_text::uuid and f.sha256 = k.sha)
       or exists (select 1 from atum_private.app_submissions s
            where s.id = k.sub_text::uuid
              and s.state in ('rejected','withdrawn','superseded','changes_requested','expired'))
    order by k.created_at, k.name
    limit p_limit)
  select coalesce(array_agg(c.name order by c.created_at, c.name), '{}'::text[]) into doomed from candidates c;

  delete from atum_private.app_intake_failures where window_start < p_now - interval '2 hours';
  get diagnostics failures = row_count;
  return jsonb_build_object('expired', expired, 'missing', missing, 'failure_windows_deleted', failures,
    'delete', to_jsonb(doomed));
end $$;

-- ---------------------------------------------------------------------------
-- Privileges: revoke everything, then grant exact signatures (the 0651 form)
-- ---------------------------------------------------------------------------

revoke all on function
  atum_private.app_intake_no_delete(),
  atum_private.app_developer_guard(),
  atum_private.app_developer_token_guard(),
  atum_private.app_submission_guard(),
  atum_private.app_submission_file_guard(),
  atum_private.app_submission_challenge_guard(),
  atum_private.app_origin_owner_guard(),
  atum_private.app_intake_ts(timestamptz),
  atum_private.app_intake_admin(text, text),
  atum_private.app_intake_object_present(uuid, text),
  atum_private.app_submission_open_states(),
  atum_private.app_submission_files_json(uuid, boolean),
  atum_private.app_submission_view(atum_private.app_submissions),
  atum_private.app_submission_admin_view(atum_private.app_submissions, boolean),
  atum_private.app_submission_origin_of(uuid, uuid),
  atum_private.app_intake_event(text, text, jsonb, text, text),
  atum_private.app_developer_token_json(atum_private.app_developer_tokens),
  atum_private.app_submission_manifest_problem(text, text),
  atum_private.app_submission_lock_for_apply(uuid, uuid, text, text, jsonb),
  atum.app_developer_create(text, text, uuid),
  atum.app_developer_set_state(text, text, uuid, text),
  atum.app_developer_token_issue(text, text, uuid, text, text, timestamptz),
  atum.app_developer_token_rotate(text, text, uuid, text, text, text, timestamptz, timestamptz),
  atum.app_developer_token_revoke(text, text, text),
  atum.app_developer_token_authenticate(text, text),
  atum.app_intake_failure_check(text, text, integer),
  atum.app_submission_begin(uuid, text, text, uuid, uuid),
  atum.app_developer_budget(uuid),
  atum.app_submission_file_stored(uuid, uuid, text, text, bigint),
  atum.app_submission_complete(uuid, uuid),
  atum.app_submission_status(uuid, uuid),
  atum.app_submission_list(uuid),
  atum.app_submission_challenge_issue(uuid, uuid, text, boolean),
  atum.app_submission_domain_verified(uuid, uuid, text),
  atum.app_submission_withdraw(uuid, uuid),
  atum.app_submission_admin_list(text, integer),
  atum.app_submission_admin_read(uuid),
  atum.app_submission_review(text, text, uuid, text, text),
  atum.app_submission_read_for_stage(uuid),
  atum.app_submission_mark(text, uuid, text),
  atum.app_origin_bind_app(text, text, uuid, text),
  atum.app_origin_transfer(text, text, uuid, text),
  atum.app_submission_cleanup(timestamptz, integer)
  from public, anon, authenticated, service_role, atum_app_registry_authority;

grant execute on function
  atum.app_developer_create(text, text, uuid),
  atum.app_developer_set_state(text, text, uuid, text),
  atum.app_developer_token_issue(text, text, uuid, text, text, timestamptz),
  atum.app_developer_token_rotate(text, text, uuid, text, text, text, timestamptz, timestamptz),
  atum.app_developer_token_revoke(text, text, text),
  atum.app_developer_token_authenticate(text, text),
  atum.app_intake_failure_check(text, text, integer),
  atum.app_submission_begin(uuid, text, text, uuid, uuid),
  atum.app_developer_budget(uuid),
  atum.app_submission_file_stored(uuid, uuid, text, text, bigint),
  atum.app_submission_complete(uuid, uuid),
  atum.app_submission_status(uuid, uuid),
  atum.app_submission_list(uuid),
  atum.app_submission_challenge_issue(uuid, uuid, text, boolean),
  atum.app_submission_domain_verified(uuid, uuid, text),
  atum.app_submission_withdraw(uuid, uuid),
  atum.app_submission_admin_list(text, integer),
  atum.app_submission_admin_read(uuid),
  atum.app_submission_review(text, text, uuid, text, text),
  atum.app_submission_cleanup(timestamptz, integer)
  to service_role;

grant execute on function
  atum.app_submission_read_for_stage(uuid),
  atum.app_submission_mark(text, uuid, text),
  atum.app_origin_bind_app(text, text, uuid, text),
  atum.app_origin_transfer(text, text, uuid, text)
  to atum_app_registry_authority;

-- atum_private.app_submission_lock_for_apply is deliberately granted to no role: only its
-- owner, the promotion executor, runs it inside the promotion transaction.

comment on table atum_private.app_developers is '0653: self-serve developers, created by an admin route';
comment on table atum_private.app_developer_tokens is '0653: developer bearer-token digests; 0315 rotation with <= 24h overlap';
comment on table atum_private.app_submissions is '0653: submissions; input frozen at begin, forward-only state';
comment on table atum_private.app_submission_files is '0653: expected bundle files frozen at begin; storage receipts while uploading';
comment on table atum_private.app_origin_owners is '0653: durable origin ownership and the accepted-revision pointer';
comment on table atum_private.app_submission_challenges is '0653: one domain challenge per submission, stored as a digest';
comment on table atum_private.app_submission_domain_rechecks is '0653: sign and apply domain rechecks; insert-only';
comment on table atum_private.app_review_records is '0653: frozen review records stored at apply; insert-only, content-addressed';
comment on table atum_private.app_developer_budgets is '0653: per-developer daily submission and byte budgets';
comment on table atum_private.app_intake_failures is '0653: hourly failed-authentication windows per source and key id';
comment on table atum_private.app_intake_events is '0653: audit identity for intake binding, marking, transfer and token operations; insert-only';

commit;
