-- 0080: app launch slice 4 — the `active_member` policy mints shadow subjects
-- just in time (docs/APP-LAUNCH-SLICE4-PLAN.md rev 2).
--
-- Under `active_member` a member who never linked the app still launches it:
-- the pairwise identity authority (0027) creates the subject and installation
-- idempotently under the identity lock, the RPC classifies what came back
-- under lock (active installation, active primary subject, link_epoch 0, no
-- link rows), and signs `{link_state: 'shadow', pairwise_subject,
-- installation_id}` with no epoch. An unlinked identity is refused (never a
-- silent relink), and a revoked installation is refused rather than
-- reactivated: reactivation stays an explicit reconnect. `linked_only`
-- behaves exactly as 0079.
--
-- Retention: terminal launch rows (redeemed, expired, invalidated) and their
-- frozen redemptions are purged after a bounded age by a service-only sweep;
-- the content-free event ledger stays.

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
  -- Still Moon only until slice 5 introduces database-owned eligibility.
  if app.id <> '00000000-0000-4000-8000-000000000002'::uuid or app.slug <> 'moon' then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  if app.launch_policy = 'disabled' then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  if app.launch_policy not in ('linked_only', 'active_member') then
    raise exception 'app_launch_policy_unsupported' using errcode = '55000';
  end if;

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

-- Events outlive the rows they describe: purging a code leaves its
-- content-free events with a null launch id instead of blocking the purge.
alter table atum.app_launch_events
  drop constraint if exists app_launch_events_launch_id_fkey;
alter table atum.app_launch_events
  add constraint app_launch_events_launch_id_fkey
  foreign key (launch_id) references atum.app_launch_codes (id) on delete set null;

-- ---------------------------------------------------------------------------
-- Retention: purge terminal launch rows (and their frozen redemptions) older
-- than a bounded age. Codes, hashes, payloads, and wires go with them; the
-- content-free event ledger is untouched. Service-only; the sweeper cron
-- calls it with the operational default.
-- ---------------------------------------------------------------------------
create function atum.purge_terminal_app_launch_rows(
  older_than interval default interval '30 days',
  bounded_limit integer default 500
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  purged integer;
begin
  if older_than is null or older_than < interval '1 day'
     or bounded_limit is null or bounded_limit not between 1 and 10000 then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;
  with victims as (
    select entry.id from atum.app_launch_codes entry
    where entry.state in ('redeemed', 'expired', 'invalidated')
      and coalesce(entry.redeemed_at, entry.expires_at) < clock_timestamp() - older_than
    order by entry.issued_at
    limit bounded_limit
  ), gone_redemptions as (
    delete from atum.app_launch_redemptions redemption
    where redemption.launch_id in (select id from victims)
  ), gone as (
    delete from atum.app_launch_codes entry
    where entry.id in (select id from victims)
    returning entry.id
  )
  select count(*)::integer into purged from gone;
  return purged;
end;
$$;

revoke all on function atum.purge_terminal_app_launch_rows(interval, integer)
  from public, anon, authenticated, service_role,
       atum_lifecycle_signing_authority, atum_launch_signing_authority;
grant execute on function atum.purge_terminal_app_launch_rows(interval, integer) to service_role;
