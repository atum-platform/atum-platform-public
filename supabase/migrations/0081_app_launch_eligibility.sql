-- 0081: app launch slice 5 — database-owned launch eligibility and cohort
-- (docs/APP-LAUNCH-SLICE5-PLAN.md rev 2, D1 + consult decisions).
--
-- `issue_app_launch_code` no longer hard-codes Moon. An app may be launched
-- only while it has a row in `atum.app_launch_eligible_apps`; a cohort-gated
-- eligible app additionally refuses any member outside
-- `atum.app_launch_cohort_members` before any identity or launch row is
-- created for that member. Moon is seeded eligible and ungated because it is
-- already live; Andy is not seeded. `configure_app_launch_policy` now
-- requires eligibility for a non-disabled policy. Eligibility changes go
-- through `configure_app_launch_eligibility` (service-only, audited):
-- disabling blocks issuance, disables the app's declarations, invalidates
-- outstanding codes, leaves consumed codes terminal, and records actor,
-- reason, and time. The shell keeps its earlier, non-authoritative canary
-- refusal for Andy; the database is the authority.

create table atum.app_launch_eligible_apps (
  app_id uuid primary key references atum.apps (id) on delete restrict,
  cohort_gated boolean not null default true,
  reason text not null check (char_length(reason) between 1 and 200),
  enabled_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table atum.app_launch_cohort_members (
  app_id uuid not null references atum.app_launch_eligible_apps (app_id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  reason text not null check (char_length(reason) between 1 and 200),
  added_at timestamptz not null default now(),
  primary key (app_id, user_id)
);

create table atum.app_launch_eligibility_events (
  id bigint generated always as identity primary key,
  app_id uuid not null references atum.apps (id) on delete restrict,
  action text not null check (action in ('enabled', 'disabled', 'cohort_member_added', 'cohort_member_removed')),
  actor text not null check (char_length(actor) between 1 and 200),
  reason text not null check (char_length(reason) between 1 and 200),
  cohort_gated boolean,
  user_id uuid,
  invalidated_codes integer,
  created_at timestamptz not null default now()
);

alter table atum.app_launch_eligible_apps enable row level security;
alter table atum.app_launch_cohort_members enable row level security;
alter table atum.app_launch_eligibility_events enable row level security;
revoke all on atum.app_launch_eligible_apps from public, anon, authenticated;
revoke all on atum.app_launch_cohort_members from public, anon, authenticated;
revoke all on atum.app_launch_eligibility_events from public, anon, authenticated;

-- Moon is live: eligible, no cohort gate. Andy is deliberately absent.
insert into atum.app_launch_eligible_apps (app_id, cohort_gated, reason)
values ('00000000-0000-4000-8000-000000000002', false, 'live before slice 5 (moon)');
insert into atum.app_launch_eligibility_events (app_id, action, actor, reason, cohort_gated)
values ('00000000-0000-4000-8000-000000000002', 'enabled', 'migration:0081', 'live before slice 5 (moon)', false);

-- The acting principal for the audit, from inside SECURITY DEFINER bodies
-- (where current_user is the definer, never the caller): the JWT subject
-- when PostgREST carries one; otherwise the role PostgREST switched to
-- (`current_setting('role')`, e.g. a subjectless service-role token); and
-- for direct SQL the session user.
create function atum_private.app_launch_actor()
returns text
language sql
stable
set search_path = ''
as $$
  select left(coalesce(
    nullif(current_setting('request.jwt.claim.sub', true), ''),
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub',
    'role:' || nullif(nullif(current_setting('role', true), 'none'), ''),
    'session:' || session_user::text
  ), 200);
$$;

-- ---------------------------------------------------------------------------
-- Eligibility: enable (upsert with the cohort gate) or disable (block
-- issuance, disable declarations, invalidate outstanding codes). Every call
-- is audited with the acting principal, reason, and time.
-- ---------------------------------------------------------------------------
create function atum.configure_app_launch_eligibility(
  target_app_id uuid,
  target_enabled boolean,
  target_reason text,
  target_cohort_gated boolean default true
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  app atum.apps%rowtype;
  invalidated integer := 0;
  disabled_endpoints integer := 0;
begin
  if target_app_id is null or target_enabled is null or target_cohort_gated is null
     or target_reason is null or char_length(target_reason) not between 1 and 200 then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;
  select * into app from atum.apps entry where entry.id = target_app_id for update;
  if app.id is null then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;

  if target_enabled then
    insert into atum.app_launch_eligible_apps (app_id, cohort_gated, reason)
    values (target_app_id, target_cohort_gated, target_reason)
    on conflict (app_id) do update
      set cohort_gated = excluded.cohort_gated, reason = excluded.reason, updated_at = now();
    insert into atum.app_launch_eligibility_events (app_id, action, actor, reason, cohort_gated)
    values (target_app_id, 'enabled', atum_private.app_launch_actor(), target_reason, target_cohort_gated);
    return pg_catalog.jsonb_build_object('eligible', true, 'cohort_gated', target_cohort_gated);
  end if;

  -- Disable: the eligibility row goes first (issuance refuses from here),
  -- then policy, declarations, and outstanding codes. Consumed codes stay
  -- terminal; cohort rows cascade with the eligibility row.
  delete from atum.app_launch_eligible_apps entry where entry.app_id = target_app_id;
  update atum.apps entry set launch_policy = 'disabled' where entry.id = target_app_id;
  update atum.app_launch_endpoints entry set enabled = false, updated_at = now()
  where entry.app_id = target_app_id and entry.enabled;
  get diagnostics disabled_endpoints = row_count;
  invalidated := atum.invalidate_outstanding_app_launch_codes(target_app_id, 'endpoint_disabled');
  insert into atum.app_launch_eligibility_events (app_id, action, actor, reason, cohort_gated, invalidated_codes)
  values (target_app_id, 'disabled', atum_private.app_launch_actor(), target_reason, null, invalidated);
  return pg_catalog.jsonb_build_object(
    'eligible', false, 'invalidated_codes', invalidated, 'disabled_endpoints', disabled_endpoints
  );
end;
$$;

create function atum.set_app_launch_cohort_member(
  target_app_id uuid,
  target_user_id uuid,
  target_member boolean,
  target_reason text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if target_app_id is null or target_user_id is null or target_member is null
     or target_reason is null or char_length(target_reason) not between 1 and 200 then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;
  -- Lock order matches issuance, policy, and disable: the app row first
  -- (the audit row's foreign key would otherwise take it last), then the
  -- eligibility row.
  perform 1 from atum.apps app where app.id = target_app_id for update;
  if not found then raise exception 'app_launch_app_unavailable' using errcode = '55000'; end if;
  if not exists (select 1 from atum.app_launch_eligible_apps entry where entry.app_id = target_app_id for update) then
    raise exception 'app_launch_app_ineligible' using errcode = '55000';
  end if;
  if target_member then
    insert into atum.app_launch_cohort_members (app_id, user_id, reason)
    values (target_app_id, target_user_id, target_reason)
    on conflict (app_id, user_id) do nothing;
    if not found then return false; end if;
    insert into atum.app_launch_eligibility_events (app_id, action, actor, reason, user_id)
    values (target_app_id, 'cohort_member_added', atum_private.app_launch_actor(), target_reason, target_user_id);
    return true;
  end if;
  delete from atum.app_launch_cohort_members member
  where member.app_id = target_app_id and member.user_id = target_user_id;
  if not found then return false; end if;
  insert into atum.app_launch_eligibility_events (app_id, action, actor, reason, user_id)
  values (target_app_id, 'cohort_member_removed', atum_private.app_launch_actor(), target_reason, target_user_id);
  return true;
end;
$$;

-- Policy requires eligibility for anything but `disabled`.
create or replace function atum.configure_app_launch_policy(target_app_id uuid, target_policy text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if target_app_id is null or target_policy not in ('disabled', 'linked_only', 'active_member') then
    raise exception 'app_launch_invalid_policy' using errcode = '22023';
  end if;
  -- Lock order matches issuance and disable: the app row first, then the
  -- eligibility row, so concurrent administration cannot deadlock.
  perform 1 from atum.apps app where app.id = target_app_id for update;
  if not found then raise exception 'app_launch_app_unavailable' using errcode = '55000'; end if;
  if target_policy <> 'disabled' and not exists (
    select 1 from atum.app_launch_eligible_apps entry where entry.app_id = target_app_id for share
  ) then
    raise exception 'app_launch_app_ineligible' using errcode = '55000';
  end if;
  update atum.apps app set launch_policy = target_policy where app.id = target_app_id;
  return true;
end;
$$;

-- Issuance: eligibility and cohort are checked after membership and before
-- the identity locks, so an ineligible app or an out-of-cohort member never
-- reaches the identity authority. Everything else is 0080 verbatim.
create or replace function atum.issue_app_launch_code(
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
  subject_state text;
  subject_token text;
  subject_installation uuid;
  subject_epoch integer;
  resolved record;
  eligibility atum.app_launch_eligible_apps%rowtype;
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

  select * into app from atum.apps entry where entry.id = target_app_id for share;
  if app.id is null or app.status <> 'active' or app.active_version_id is null then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  -- Database-owned eligibility replaces the Moon-only check (slice 5). The
  -- row is shared-locked so a concurrent disable serialises behind this
  -- issuance or refuses it, never both.
  select * into eligibility
  from atum.app_launch_eligible_apps entry
  where entry.app_id = target_app_id
  for share;
  if eligibility.app_id is null then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  -- A cohort-gated app refuses a member outside its cohort before any
  -- identity or launch row exists for that member.
  if eligibility.cohort_gated and not exists (
    select 1 from atum.app_launch_cohort_members member
    where member.app_id = target_app_id and member.user_id = target_user_id
  ) then
    raise exception 'app_launch_not_in_cohort' using errcode = '42501';
  end if;
  if app.launch_policy = 'disabled' then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  if app.launch_policy not in ('linked_only', 'active_member') then
    raise exception 'app_launch_policy_unsupported' using errcode = '55000';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.launch:' || target_app_id::text || ':' || target_user_id::text, 0
  ));

  declaration := atum.app_launch_declaration(target_app_id);
  if declaration is null then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  if not (declaration -> 'session_route_ids') ? target_route_id then
    raise exception 'app_launch_route_unknown' using errcode = '22023';
  end if;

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
  if link ->> 'state' = 'unlinked' then
    -- Never a silent relink, under either policy.
    raise exception 'app_launch_unlinked' using errcode = '42501';
  end if;

  if link ->> 'state' = 'linked' then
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
    subject_state := 'linked';
    subject_token := link ->> 'pairwise_subject';
    subject_installation := (link ->> 'installation_id')::uuid;
    subject_epoch := (link ->> 'link_epoch')::integer;
  elsif link ->> 'state' = 'never_linked' then
    if app.launch_policy <> 'active_member' then
      raise exception 'app_launch_not_linked' using errcode = '42501';
    end if;
    -- A revoked installation is never reactivated by a launch: reconnect is
    -- an explicit action. The resolver would reactivate it, so refuse first.
    if exists (
      select 1 from atum.app_installations installation
      where installation.app_id = target_app_id
        and installation.user_id = target_user_id
        and installation.status = 'revoked'
    ) then
      raise exception 'app_launch_link_unavailable' using errcode = '55000';
    end if;
    -- Idempotent under the identity lock this transaction already holds:
    -- creates the primary subject and the installation on the first open,
    -- returns the same pair afterwards.
    select * into resolved
    from atum.resolve_or_create_app_installation(target_app_id, target_user_id);
    if resolved.installation_id is null then
      raise exception 'app_launch_link_unavailable' using errcode = '55000';
    end if;
    -- Classify what came back, under lock: active installation, active
    -- primary subject, epoch 0, and zero link rows. Anything else is not a
    -- shadow identity and is refused.
    if not exists (
      select 1 from atum.app_installations installation
      join atum.app_subjects subject on subject.id = installation.subject_id
      where installation.id = resolved.installation_id
        and installation.app_id = target_app_id
        and installation.user_id = target_user_id
        and installation.status = 'active'
        and installation.link_epoch = 0
        and subject.id = resolved.app_subject_id
        and subject.status = 'active'
        and subject.is_primary
        and subject.subject_token = resolved.subject_token
        and not exists (
          select 1 from atum.app_account_links account_link
          where account_link.installation_id = installation.id
        )
      for share of installation
    ) then
      raise exception 'app_launch_link_unavailable' using errcode = '55000';
    end if;
    subject_state := 'shadow';
    subject_token := resolved.subject_token;
    subject_installation := resolved.installation_id;
    subject_epoch := null;
  else
    -- `unavailable` for any reason other than membership (identity
    -- inconsistent, multiple active links, authority not claimed) is refused.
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
    'subject', case subject_state
      when 'linked' then pg_catalog.jsonb_build_object(
        'installation_id', subject_installation,
        'link_epoch', subject_epoch,
        'link_state', 'linked',
        'pairwise_subject', subject_token
      )
      else pg_catalog.jsonb_build_object(
        'installation_id', subject_installation,
        'link_state', 'shadow',
        'pairwise_subject', subject_token
      )
    end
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
    subject_installation, subject_token,
    subject_state, subject_epoch, target_route_id, candidate_code_hash,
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

revoke all on function atum_private.app_launch_actor()
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.configure_app_launch_eligibility(uuid, boolean, text, boolean)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
revoke all on function atum.set_app_launch_cohort_member(uuid, uuid, boolean, text)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
grant execute on function atum.configure_app_launch_eligibility(uuid, boolean, text, boolean) to service_role;
grant execute on function atum.set_app_launch_cohort_member(uuid, uuid, boolean, text) to service_role;
