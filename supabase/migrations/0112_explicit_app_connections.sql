-- Explicit connection readiness projects existing authority. This migration
-- does not enable the new connection policy for any app, change cohorts,
-- identities or provider accounts. Launch policy alone is not a cutover marker:
-- production Moon already uses linked_only while Andy's protected chat cohort
-- has launch disabled. Keep the two permissions distinct on the existing row.
alter table atum.apps add column connection_required boolean not null default false;
comment on column atum.apps.connection_required is
  'Require explicit ready links for new app work; enable only after provider and existing-account recovery certification.';
create function atum.app_connection_state(target_user_id uuid, target_app_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  app atum.apps%rowtype;
  link jsonb;
  eligible boolean;
  receipt atum.app_claim_lifecycle_outbox%rowtype;
  readiness text := 'not_linked';
  cleanup text;
begin
  -- Callers can already hold room/job locks. Do not wait in the opposite
  -- order to withdrawal's identity -> room locks. Shared readers coexist;
  -- a concurrent identity mutation makes this read fail closed and retryable.
  if not pg_catalog.pg_try_advisory_xact_lock_shared(pg_catalog.hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  )) then return jsonb_build_object('state','unavailable','reason','identity_busy'); end if;
  link := atum_private.app_link_state(target_user_id, target_app_id);
  if link ->> 'state' = 'unavailable' then return link; end if;
  select * into app from atum.apps entry where entry.id = target_app_id;
  eligible := app.status = 'active'
    and exists (
      select 1 from atum.app_versions version_entry
      where version_entry.id = app.active_version_id and version_entry.app_id = app.id
        and version_entry.status = 'approved' and version_entry.conformance_status = 'passed'
    ) and (not app.connection_required or (app.launch_policy = 'linked_only' and exists (
      select 1 from atum.app_launch_eligible_apps eligibility
      where eligibility.app_id = app.id and (not eligibility.cohort_gated or exists (
        select 1 from atum.app_launch_cohort_members member
        where member.app_id = app.id and member.user_id = target_user_id
      ))
    )));
  if link ->> 'state' = 'linked' then
    select * into receipt from atum.app_claim_lifecycle_outbox event
    where event.app_id = app.id
      and event.installation_id = (link ->> 'installation_id')::uuid
      and event.link_epoch = (link ->> 'link_epoch')::integer
      and event.event_type = 'claim.redeemed' and event.wire_profile = 'atum.app-lifecycle/2'
    order by (event.delivered_at is not null) desc, event.created_at desc limit 1;
    -- Only the delivery worker can settle this receipt after validating the
    -- matching event ID and an applied/replayed provider acknowledgement.
    readiness := case
      when receipt.delivered_at is not null then 'ready'
      when receipt.id is null or receipt.dead_lettered_at is not null then 'unavailable'
      else 'pending'
    end;
  end if;
  if link ->> 'state' = 'unlinked' then
    select event.* into receipt from atum.app_claim_lifecycle_outbox event
    join atum.app_installations installation on installation.id = event.installation_id
    where installation.app_id = target_app_id and installation.user_id = target_user_id
      and event.link_epoch = installation.link_epoch and event.event_type = 'link.unlinked'
    order by (event.delivered_at is not null) desc, event.created_at desc limit 1;
    cleanup := case when receipt.delivered_at is not null then 'complete'
      when receipt.id is null or receipt.dead_lettered_at is not null then 'unconfirmed' else 'pending' end;
  end if;
  return link || case when cleanup is null then '{}'::jsonb else jsonb_build_object('cleanup',cleanup) end
    || pg_catalog.jsonb_build_object(
    'connection_required', app.connection_required,
    'available', coalesce(eligible, false),
    'readiness', readiness
  );
end;
$$;
revoke all on function atum.app_connection_state(uuid,uuid) from public, anon, authenticated;
grant execute on function atum.app_connection_state(uuid,uuid) to service_role;

-- Reuse the direct-job identity pins reserved by 0027 and activated for Andy
-- by 0042. Only the epoch is missing; it is part of the accepted invocation.
alter table atum.specialist_turn_jobs add column identity_link_epoch integer
  check (identity_link_epoch between 1 and 2147483647);

create or replace function atum.guard_specialist_turn_job_invocation()
returns trigger
language plpgsql
set search_path = ''
as $$
declare connection jsonb;
begin
  if tg_op = 'INSERT' then
    if new.retry_generation <> 0
       or new.supersedes_job_id is not null
       or new.terminal_reply_id is not null then
      raise exception 'invalid_initial_invocation_state' using errcode = '22023';
    end if;
    if new.identity_installation_id is not null or new.identity_subject_id is not null or new.identity_link_epoch is not null then
      raise exception 'r3_identity_pins_are_reserved' using errcode = '22023';
    end if;
    if new.invocation_app_version_id is not null then
      perform 1 from atum.app_versions version_entry
      where version_entry.id = new.invocation_app_version_id
        and version_entry.app_id = new.app_id
        and version_entry.status = 'approved'
        and version_entry.conformance_status = 'passed'
      for share of version_entry;
      if not found then raise exception 'invalid_invocation_app_version' using errcode = '22023'; end if;
    end if;
    connection := atum.app_connection_state(new.user_id, new.app_id);
    if connection ->> 'state' = 'unavailable' then
      -- A busy or inconsistent authority is not evidence of a legacy account.
      -- Abort admission so a later request can obtain the actual identity pins.
      raise exception 'app_connection_unavailable' using errcode = '40001';
    end if;
    if exists (select 1 from atum.apps app where app.id = new.app_id and app.connection_required)
      or connection ->> 'state' = 'linked' then
      if connection ->> 'state' is distinct from 'linked'
        or connection ->> 'available' is distinct from 'true'
        or (connection ->> 'connection_required' = 'true' and connection ->> 'readiness' is distinct from 'ready') then
        raise exception 'app_connection_required' using errcode = '42501';
      end if;
      new.identity_installation_id := (connection ->> 'installation_id')::uuid;
      select installation.subject_id into new.identity_subject_id
      from atum.app_installations installation where installation.id = new.identity_installation_id;
      new.identity_link_epoch := (connection ->> 'link_epoch')::integer;
    end if;
    return new;
  end if;

  if new.identity_link_epoch is distinct from old.identity_link_epoch then
    raise exception 'invocation_identity_is_immutable' using errcode = '22023';
  end if;
  if new.status = 'completed' and old.status <> 'completed'
    and (old.identity_link_epoch is not null or exists (
      select 1 from atum.apps app where app.id = old.app_id and app.connection_required
    )) then
    connection := atum.app_connection_state(old.user_id, old.app_id);
    if old.identity_link_epoch is null or connection ->> 'state' is distinct from 'linked'
      or connection ->> 'installation_id' is distinct from old.identity_installation_id::text
      or connection ->> 'link_epoch' is distinct from old.identity_link_epoch::text
      or connection ->> 'available' is distinct from 'true'
      or (connection ->> 'connection_required' = 'true' and connection ->> 'readiness' is distinct from 'ready') then
      -- The reply and job completion share one transaction. Refusal rolls
      -- back the late reply, resources and any attached action together.
      raise exception 'app_connection_changed' using errcode = '42501';
    end if;
  end if;

  if new.invocation_app_version_id is distinct from old.invocation_app_version_id then
    raise exception 'invocation_app_version_is_immutable' using errcode = '22023';
  end if;
  if new.identity_installation_id is distinct from old.identity_installation_id
     or new.identity_subject_id is distinct from old.identity_subject_id then
    if old.identity_installation_id is not null
       or old.identity_subject_id is not null
       or new.identity_installation_id is null
       or new.identity_subject_id is null
       or old.specialist <> 'andy'
       or old.status <> 'processing'
       or not exists (
         select 1 from atum.app_installations installation
         join atum.app_subjects subject on subject.id = installation.subject_id
         where installation.id = new.identity_installation_id
           and installation.subject_id = new.identity_subject_id
           and installation.app_id = old.app_id
           and installation.user_id = old.user_id
           and installation.status = 'active'
           and subject.status = 'active'
       ) then
      raise exception 'invocation_identity_is_immutable' using errcode = '22023';
    end if;
  end if;
  if new.supersedes_job_id is distinct from old.supersedes_job_id then
    raise exception 'invocation_predecessor_is_immutable' using errcode = '22023';
  end if;
  if new.retry_generation < old.retry_generation then
    raise exception 'retry_generation_cannot_move_backward' using errcode = '22023';
  end if;
  if old.terminal_reply_id is not null
     and new.terminal_reply_id is distinct from old.terminal_reply_id then
    raise exception 'terminal_reply_is_immutable' using errcode = '22023';
  end if;
  if old.terminal_reply_id is null and new.terminal_reply_id is not null then
    if new.status <> 'completed' or not exists (
      select 1 from atum.messages message
      where message.id = new.terminal_reply_id
        and message.conversation_id = new.conversation_id
        and message.sender_type = 'specialist'
        and message.sender_id = new.specialist
        and message.metadata ->> 'turn_id' = new.source_message_id::text
        and message.metadata ->> 'dispatch_job_id' = new.id::text
    ) then raise exception 'invalid_terminal_reply' using errcode = '22023'; end if;
  end if;
  return new;
end;
$$;

-- The dispatcher reads identity from the accepted job, never inferring it from
-- a different link after an old queued request is retried.
create function atum.prepare_app_connection_turn(target_job_id uuid, target_lease_token uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare job atum.specialist_turn_jobs%rowtype; connection jsonb;
begin
  select * into job from atum.specialist_turn_jobs entry
  where entry.id = target_job_id and entry.status = 'processing'
    and entry.lease_token = target_lease_token and entry.lease_expires_at > clock_timestamp()
  for update;
  if job.id is null or atum.is_group_conversation(job.conversation_id) then
    return jsonb_build_object('state','unavailable','reason','turn_cancelled');
  end if;
  connection := atum.app_connection_state(job.user_id,job.app_id);
  if connection ->> 'state' = 'unavailable' then return connection; end if;
  if job.identity_link_epoch is not null or connection ->> 'connection_required' = 'true'
    or connection ->> 'state' = 'linked' then
    if job.identity_link_epoch is null
      or connection ->> 'state' is distinct from 'linked'
      or connection ->> 'installation_id' is distinct from job.identity_installation_id::text
      or connection ->> 'link_epoch' is distinct from job.identity_link_epoch::text then
      return jsonb_build_object('state','unavailable','reason','app_connection_changed');
    end if;
    if connection ->> 'available' is distinct from 'true' then
      return jsonb_build_object('state','unavailable','reason','app_unavailable');
    end if;
    if connection ->> 'connection_required' = 'true' and connection ->> 'readiness' is distinct from 'ready' then
      return jsonb_build_object('state','unavailable','reason','provider_not_ready');
    end if;
  end if;
  return connection;
end; $$;
revoke all on function atum.prepare_app_connection_turn(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.prepare_app_connection_turn(uuid,uuid) to service_role;

-- Serialize withdrawal with initiation issue and claim consumption.
create or replace function atum.member_disconnect_app_account(
  target_user_id uuid,
  target_app_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_installation atum.app_installations%rowtype;
  target_link atum.app_account_links%rowtype;
  authoritative_link_count integer;
  transition_result boolean;
  stable_idempotency_key text;
begin
  if target_user_id is null or target_app_id is null then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'invalid_target'
    );
  end if;

  -- Serialize the membership check, authority read, server-owned replay key,
  -- and transition with every other identity mutation for this app/member.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));

  if not exists (
    select 1
    from atum.account_memberships membership
    where membership.user_id = target_user_id
      and membership.status = 'active'
  ) then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'membership_inactive'
    );
  end if;

  -- Withdrawal applies to pending browser/launch work too, even when no
  -- installation or settled account link has ever existed.
  perform atum_private.cancel_app_link_initiations(target_user_id, target_app_id, 'member_disconnected');
  update atum.app_launch_codes code set state = 'invalidated', code_hash = null,
    invalidated_at = clock_timestamp(), invalidation_reason = 'operator'
  where code.app_id = target_app_id and code.user_id = target_user_id and code.state in ('prepared','signed');

  select * into target_installation
  from atum.app_installations installation
  where installation.app_id = target_app_id
    and installation.user_id = target_user_id
    and installation.status in ('active', 'revoked')
  for update;

  if target_installation.id is null then
    if exists (
      select 1 from atum.app_installations installation
      where installation.app_id = target_app_id
        and installation.user_id = target_user_id
    ) or exists (
      select 1 from atum.app_subjects subject
      where subject.app_id = target_app_id
        and subject.user_id = target_user_id
    ) then
      return pg_catalog.jsonb_build_object(
        'state', 'unavailable',
        'reason', 'identity_inconsistent'
      );
    end if;
    return pg_catalog.jsonb_build_object('state', 'never_linked');
  end if;

  select count(*)::integer into authoritative_link_count
  from atum.app_account_links link
  where link.installation_id = target_installation.id
    and link.authority_state in ('provisional', 'active');

  if authoritative_link_count > 1 then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'multiple_authoritative_links'
    );
  end if;

  if authoritative_link_count = 0 then
    if exists (
      select 1 from atum.app_account_links link
      where link.installation_id = target_installation.id
        and link.authority_state = 'unlinked'
    ) then
      return pg_catalog.jsonb_build_object('state', 'unlinked');
    end if;
    if target_installation.link_epoch = 0 and not exists (
      select 1 from atum.app_account_links link
      where link.installation_id = target_installation.id
    ) then
      return pg_catalog.jsonb_build_object('state', 'never_linked');
    end if;
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'identity_inconsistent'
    );
  end if;

  select * into target_link
  from atum.app_account_links link
  where link.installation_id = target_installation.id
    and link.authority_state in ('provisional', 'active')
  for update;

  stable_idempotency_key := 'member-disconnect:'
    || target_installation.id::text
    || ':'
    || target_installation.link_epoch::text;
  if target_link.authority_state = 'provisional' then
    stable_idempotency_key := stable_idempotency_key
      || ':provisional:' || target_link.id::text;
  end if;

  transition_result := atum.unlink_app_account(
    target_app_id,
    target_user_id,
    'member_disconnected',
    stable_idempotency_key
  );

  if not transition_result or exists (
    select 1 from atum.app_account_links link
    where link.installation_id = target_installation.id
      and link.authority_state in ('provisional', 'active')
  ) then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'authority_transition_failed'
    );
  end if;

  -- Return a fixed public state. Re-resolving here could misreport a committed
  -- withdrawal if the app is disabled concurrently, and could expose identity
  -- material if an invariant is broken.
  return pg_catalog.jsonb_build_object('state', 'unlinked');
end;
$$;

create or replace function atum_private.issue_app_link_initiation(
  target_user_id uuid,
  target_app_id uuid,
  candidate_origin text,
  candidate_ticket_hash text,
  ticket_ttl_seconds integer default 120,
  binding_ttl_seconds integer default 1800
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  new_id uuid := gen_random_uuid();
  app_slug text;
  verdict record;
  issued atum.app_link_initiations%rowtype;
begin
  if target_user_id is null or target_app_id is null
     or candidate_origin not in ('desktop', 'browser')
     or candidate_ticket_hash is null or candidate_ticket_hash !~ '^[0-9a-f]{64}$'
     or ticket_ttl_seconds not between 60 and 300
     or binding_ttl_seconds not between 300 and 3600 then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  perform atum_private.require_active_account_membership(target_user_id);
  select app.slug into app_slug from atum.apps app
  where app.id = target_app_id and app.status = 'active';
  if app_slug is null then
    raise exception 'link_initiation_app_unavailable' using errcode = '55000';
  end if;
  select * into verdict from atum.check_rate_limit(
    'app-link-start:' || target_user_id::text, 10, 600
  );
  if not verdict.allowed then
    raise exception 'link_initiation_rate_limited' using errcode = 'P0001';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.link-initiation:' || target_user_id::text || ':' || target_app_id::text, 0
  ));
  update atum.app_link_initiations entry
  set state = 'superseded', ticket_hash = null
  where entry.user_id = target_user_id and entry.app_id = target_app_id
    and entry.state in ('issued', 'bound');
  insert into atum.app_link_initiations (
    id, user_id, app_id, origin, ticket_hash, state, ticket_expires_at, binding_ttl_seconds
  ) values (
    new_id, target_user_id, target_app_id, candidate_origin,
    candidate_ticket_hash, 'issued', clock_timestamp() + make_interval(secs => ticket_ttl_seconds),
    binding_ttl_seconds
  ) returning * into issued;
  update atum.app_link_initiations entry
  set superseded_by_initiation_id = issued.id
  where entry.user_id = target_user_id and entry.app_id = target_app_id
    and entry.state = 'superseded' and entry.superseded_by_initiation_id is null
    and entry.id <> issued.id;
  return pg_catalog.jsonb_build_object(
    'initiation_id', issued.id,
    'ticket_expires_at', issued.ticket_expires_at,
    'binding_ttl_seconds', binding_ttl_seconds
  );
end;
$$;

create or replace function atum_private.autocomplete_app_claim(
  target_claim_id uuid,
  target_user_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text,
  target_initiation_id uuid,
  silent_window_seconds integer default 600
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  claim atum.app_claims%rowtype;
  initiation atum.app_link_initiations%rowtype;
  observed text;
  consent_source text;
  result jsonb;
begin
  if target_initiation_id is null or silent_window_seconds is null
     or silent_window_seconds not between 60 and 600 then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  perform atum_private.require_active_account_membership(target_user_id);
  select * into claim from atum.app_claims entry where entry.id = target_claim_id;
  if claim.id is null then
    return atum_private.redeem_app_claim(
      target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
    );
  end if;
  if claim.status = 'redeemed' and claim.redeemed_user_id = target_user_id then
    return atum_private.redeem_app_claim(
      target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
    );
  end if;

  -- Identity precedes initiation row locks, matching Disconnect and the
  -- ordinary claim redemption path. No row/identity deadlock on browser return.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.identity:' || claim.app_id::text || ':' || target_user_id::text, 0
  ));
  observed := atum_private.observe_app_link_initiation_expiry(target_initiation_id);
  select * into initiation from atum.app_link_initiations entry
  where entry.id = target_initiation_id;
  if initiation.id is null or observed is distinct from 'bound'
     or initiation.origin not in ('desktop', 'browser')
     or initiation.user_id <> target_user_id
     or initiation.app_id <> claim.app_id
     or initiation.bound_at < clock_timestamp() - make_interval(secs => silent_window_seconds) then
    raise exception 'link_initiation_not_eligible' using errcode = '42501';
  end if;

  consent_source := case initiation.origin
    when 'desktop' then 'desktop_initiation'
    else 'provider_authorization'
  end;
  result := atum_private.redeem_app_claim(
    target_claim_id, target_user_id, stable_idempotency_key, canonical_request_digest
  );
  perform atum_private.consume_app_link_initiation(
    initiation.id, target_user_id, claim.app_id, claim.id, consent_source
  );
  return result;
end;
$$;

create function atum_private.guard_connected_app_launch()
returns trigger language plpgsql security definer set search_path = '' as $$
declare connection jsonb;
begin
  connection := atum.app_connection_state(new.user_id,new.app_id);
  if exists (select 1 from atum.apps app where app.id = new.app_id and app.connection_required) and (
    connection ->> 'state' is distinct from 'linked'
    or connection ->> 'readiness' is distinct from 'ready'
    or connection ->> 'available' is distinct from 'true'
    or connection ->> 'installation_id' is distinct from new.installation_id::text
    or connection ->> 'link_epoch' is distinct from new.link_epoch::text
  ) then raise exception 'app_launch_not_linked' using errcode = '42501'; end if;
  return new;
end; $$;
create trigger app_launch_codes_connected_authority before insert on atum.app_launch_codes
for each row execute function atum_private.guard_connected_app_launch();
revoke all on function atum_private.guard_connected_app_launch() from public,anon,authenticated,service_role;

create or replace function atum.redeem_app_launch_code(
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
  connection jsonb;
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

  -- Find the code without locking it, then acquire identity before code
  -- locks, as issuance/withdrawal do. Frozen replay bytes do not revive access.
  select entry.* into code from atum.app_launch_codes entry
  where entry.app_id = target_app_id and (entry.code_hash = candidate_code_hash or entry.id in (
    select redemption.launch_id from atum.app_launch_redemptions redemption
    where redemption.app_id = target_app_id and redemption.idempotency_key = stable_idempotency_key
      and redemption.request_digest = canonical_request_digest
  ));
  if code.id is not null then
    connection := atum.app_connection_state(code.user_id,code.app_id);
    if connection ->> 'state' = 'unavailable' then
      -- Preserve the code/idempotency tuple for retry; no invalidation or spend.
      return jsonb_build_object('outcome','unavailable');
    end if;
    if connection ->> 'available' is distinct from 'true'
      or (code.link_state = 'linked' and (
        connection ->> 'state' is distinct from 'linked'
        or connection ->> 'installation_id' is distinct from code.installation_id::text
        or connection ->> 'link_epoch' is distinct from code.link_epoch::text
      )) or (code.link_state = 'shadow' and (
        connection ->> 'state' is distinct from 'never_linked'
        or connection ->> 'connection_required' is distinct from 'false'
      )) or (connection ->> 'connection_required' = 'true' and connection ->> 'readiness' is distinct from 'ready') then
      return jsonb_build_object('outcome','invalid');
    end if;
  end if;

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
-- Connection authority for the existing room/advisory paths.
create or replace function atum.group_specialist_availability(actor_user_id uuid, target_specialist text)
returns text language plpgsql stable security definer set search_path = '' as $$
declare app atum.apps%rowtype; link_state jsonb; resolved_state text;
begin
  select * into app from atum.apps
    where slug = lower(btrim(target_specialist)) and slug not in ('troly', 'legacy');
  if not found then
    raise exception 'specialist_not_registered' using errcode = 'P0001';
  end if;
  if app.status<>'active' or coalesce(app.room_context_profile,'') not in ('atum.turn-room/1','atum.turn-room/2') then
    return 'specialist_room_unsupported';
  end if;
  link_state := atum.app_connection_state(actor_user_id, app.id);
  if app.connection_required and (link_state ->> 'available' is distinct from 'true'
    or link_state ->> 'readiness' is distinct from 'ready') then return 'specialist_not_linked'; end if;
  resolved_state := link_state ->> 'state';
  if resolved_state = 'linked' then return 'available'; end if;
  if resolved_state in ('never_linked', 'unlinked')
    or (resolved_state = 'unavailable' and link_state ->> 'reason' = 'membership_inactive') then
    return 'specialist_not_linked';
  end if;
  raise exception 'specialist_link_state_invalid' using errcode = 'P0001',
    detail = coalesce(link_state ->> 'reason', resolved_state, 'missing_state');
end; $$;

create or replace function atum.private_advisory_specialist_availability(actor_user_id uuid,target_specialist text)
returns text language plpgsql stable security definer set search_path='' as $$
declare app atum.apps%rowtype; link_state jsonb;
begin
  select * into app from atum.apps where slug=lower(btrim(target_specialist));
  if not found then return 'not_registered'; end if;
  if app.status<>'active' or app.advisory_context_profile is distinct from 'atum.turn-advisory/1' then return 'unsupported'; end if;
  link_state:=atum.app_connection_state(actor_user_id,app.id);
  if app.connection_required and (link_state ->> 'available' is distinct from 'true'
    or link_state ->> 'readiness' is distinct from 'ready') then return 'unavailable'; end if;
  if link_state->>'state'='linked' then return 'available'; end if;
  if link_state->>'state' in ('never_linked','unlinked') then return 'not_linked'; end if;
  return 'unavailable';
end; $$;

alter table atum.private_advisory_turn_jobs
  add column invocation_installation_id uuid references atum.app_installations(id),
  add column invocation_link_epoch integer check (invocation_link_epoch between 1 and 2147483647);

create function atum_private.private_advisory_connection_valid(job atum.private_advisory_turn_jobs)
returns boolean language plpgsql security definer set search_path='' as $$
declare connection jsonb;
begin
  if job.target_type <> 'specialist' then return true; end if;
  connection:=atum.app_connection_state(job.owner_user_id,job.app_id);
  return job.invocation_installation_id is not null and job.invocation_link_epoch is not null
    and connection ->> 'state' = 'linked'
    and connection ->> 'installation_id' = job.invocation_installation_id::text
    and connection ->> 'link_epoch' = job.invocation_link_epoch::text
    and connection ->> 'available' = 'true'
    and (connection ->> 'connection_required' = 'false' or connection ->> 'readiness' = 'ready');
end; $$;
revoke all on function atum_private.private_advisory_connection_valid(atum.private_advisory_turn_jobs) from public,anon,authenticated,service_role;

create function atum_private.guard_private_advisory_connection()
returns trigger language plpgsql security definer set search_path='' as $$
declare connection jsonb;
begin
  if tg_op='INSERT' then
    if new.invocation_installation_id is not null or new.invocation_link_epoch is not null then
      raise exception 'invocation_identity_is_reserved' using errcode='22023';
    end if;
    if new.target_type='specialist' then
      connection:=atum.app_connection_state(new.owner_user_id,new.app_id);
      if connection ->> 'state' is distinct from 'linked'
        or connection ->> 'available' is distinct from 'true'
        or (connection ->> 'connection_required' = 'true' and connection ->> 'readiness' is distinct from 'ready') then
        raise exception 'app_connection_required' using errcode='42501';
      end if;
      new.invocation_installation_id:=(connection ->> 'installation_id')::uuid;
      new.invocation_link_epoch:=(connection ->> 'link_epoch')::integer;
    end if;
  else
    if (new.invocation_installation_id,new.invocation_link_epoch,new.owner_user_id,new.app_id,new.target_type)
      is distinct from (old.invocation_installation_id,old.invocation_link_epoch,old.owner_user_id,old.app_id,old.target_type) then
      raise exception 'invocation_identity_is_immutable' using errcode='22023';
    end if;
    if new.status='completed' and old.status<>'completed' and atum_private.private_advisory_connection_valid(old) is not true then
      raise exception 'app_connection_changed' using errcode='42501';
    end if;
  end if;
  return new;
end; $$;
create trigger guard_private_advisory_connection before insert or update on atum.private_advisory_turn_jobs
for each row execute function atum_private.guard_private_advisory_connection();
revoke all on function atum_private.guard_private_advisory_connection() from public,anon,authenticated,service_role;

create or replace function atum.preflight_private_advisory_turn_job(target_job_id uuid,target_lease_token uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare job atum.private_advisory_turn_jobs%rowtype; room atum.conversations%rowtype; source atum.messages%rowtype;
  room_id uuid; link_state jsonb; transcript jsonb; watermark jsonb; invalidations jsonb:='[]'::jsonb;
begin
  -- Read only the room id first, then acquire the shared room lock before
  -- locking the job.  Control and roster operations use this same order.
  select conversation_id into room_id from atum.private_advisory_turn_jobs where id=target_job_id;
  if not found then return null; end if;
  perform atum.lock_group_conversation(room_id);
  select * into job from atum.private_advisory_turn_jobs where id=target_job_id for update;
  if not found or job.status<>'running' or job.lease_token is distinct from target_lease_token or job.lease_expires_at<=clock_timestamp() then return null; end if;
  select * into room from atum.conversations where id=job.conversation_id for update;
  if room.context_mode<>'private_advisory' or room.retired_at is not null or room.audience_revision<>job.audience_revision
    or not exists(select 1 from atum.private_advisory_advisors a where a.conversation_id=job.conversation_id and a.removed_at is null
      and a.target_type=job.target_type and coalesce(a.specialist_id,a.assistant_id::text)=coalesce(job.specialist_id,job.assistant_id::text)) then
    update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='audience_changed',updated_at=clock_timestamp() where id=job.id;
    return null;
  end if;
  select * into source from atum.messages where id=job.source_message_id and recalled_at is null;
  if not found then update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='source_recalled',updated_at=clock_timestamp() where id=job.id; return null; end if;
  if job.target_type='specialist' then
    link_state:=atum.app_connection_state(job.owner_user_id,job.app_id);
    if atum_private.private_advisory_connection_valid(job) is not true then update atum.private_advisory_turn_jobs set status='cancelled',lease_token=null,lease_expires_at=null,last_error_code='link_changed',updated_at=clock_timestamp() where id=job.id; return null; end if;
  end if;
  -- A retry sends the immutable canonical envelope frozen by the dispatcher.
  -- The audience/link/source fences above remain live on every retry.
  if job.request_snapshot is not null then return job.request_snapshot; end if;
  select coalesce(jsonb_agg(row_value order by (row_value->>'sequence')::bigint),'[]'::jsonb) into transcript
    from (select jsonb_build_object('id',m.id,'version',m.version,'sequence',row_number() over(order by m.created_at,m.id),
      'speaker',jsonb_build_object('kind',case when m.sender_type='user' then 'owner' else m.sender_type::text end,'id',m.sender_id),'text',atum_private.private_advisory_context_text(m.content)) row_value
      from (select * from (select m.*,sum(char_length(m.content)) over(order by m.created_at desc,m.id desc) as context_chars
        from atum.messages m where m.conversation_id=job.conversation_id and m.recalled_at is null order by m.created_at desc,m.id desc limit 80) newest
        where context_chars<=120000 order by created_at,id) m) current_window;
  if transcript='[]'::jsonb then return null; end if;
  watermark:=jsonb_build_object('sequence',((transcript->(jsonb_array_length(transcript)-1))->>'sequence')::bigint,
    'message_id',(transcript->(jsonb_array_length(transcript)-1))->>'id');
  select coalesce(jsonb_agg(jsonb_build_object('message_id',i.message_id,'version',i.version,'kind',i.kind) order by i.context_revision,i.message_id),'[]'::jsonb) into invalidations
    from (select * from atum_private.private_advisory_context_invalidations where conversation_id=job.conversation_id and context_revision<=room.advisory_context_revision order by context_revision desc,message_id desc limit 80) i;
  return jsonb_build_object('job_id',job.id,'turn_id',job.id,'conversation_id',job.conversation_id,'source_message_id',job.source_message_id,
    'request',jsonb_build_object('message_id',source.id,'text',source.content,'locale',coalesce(source.metadata->>'locale','en')),
    'round',jsonb_build_object('id',job.round_id,'slot',job.slot),'audience_revision',job.audience_revision,
    'target',jsonb_build_object('type',job.target_type,'id',coalesce(job.specialist_id,job.assistant_id::text)),
    'subject',case when job.target_type='specialist' then jsonb_build_object('subject_id',link_state->>'pairwise_subject','installation_id',link_state->>'installation_id','link_epoch',(link_state->>'link_epoch')::integer,'locale',coalesce(source.metadata->>'locale','en'),'display_name',coalesce((select display_name from atum.handles where user_id=job.owner_user_id),'Owner')) else null end,
    'context',jsonb_build_object('mode','private_advisory','conversation_id',job.conversation_id,
      'audience_revision',job.audience_revision,'advisor',jsonb_build_object('kind',job.target_type,
        'id',coalesce(job.specialist_id,job.assistant_id::text)),
      'context_revision',room.advisory_context_revision,'invalidations',invalidations,'messages',transcript,'watermark',watermark));
end; $$;

create or replace function atum.enforce_message_safety()
returns trigger language plpgsql security definer set search_path='' as $$
declare advisory atum.private_advisory_turn_jobs%rowtype; addressed atum.addressed_turn_jobs%rowtype;
  sender_user_id uuid; peer_user_ids uuid[]; peer_user_id uuid; target_mode atum.conversation_mode;
  user_participant_count integer; specialist_participant_count integer; anonymous_settings_count integer;
begin
  if atum.is_private_advisory_conversation(new.conversation_id) and tg_op='INSERT' then
    if not atum_private.try_lock_group_conversation(new.conversation_id) then
      raise exception 'temporarily_unavailable' using errcode='40001'; end if;
    if new.forwarded_from_message_id is not null or new.kind<>'text' or new.payload is not null then raise exception 'group_media_unavailable' using errcode='55000'; end if;
    if new.sender_type='user' then perform atum_private.private_advisory_assert_owner(new.sender_id::uuid,new.conversation_id); return new; end if;
    select * into advisory from atum.private_advisory_turn_jobs j where j.id::text=new.metadata->>'private_advisory_job_id'
      and j.conversation_id=new.conversation_id and j.status='running' and j.lease_token is not null and j.lease_expires_at>clock_timestamp()
      and j.target_type=new.sender_type::text and coalesce(j.specialist_id,j.assistant_id::text)=new.sender_id and j.source_message_id=new.reply_to_message_id;
    if not found or atum_private.private_advisory_connection_valid(advisory) is not true then raise exception 'private_advisory_delivery_unavailable' using errcode='55000'; end if;
    return new;
  end if;
  if atum.is_group_conversation(new.conversation_id) and tg_op='INSERT' then
    if not atum_private.try_lock_group_conversation(new.conversation_id) then
      raise exception 'temporarily_unavailable' using errcode='40001'; end if;
    if new.forwarded_from_message_id is not null or new.kind<>'text' or new.payload is not null then raise exception 'group_media_unavailable' using errcode='55000'; end if;
    if new.sender_type='user' then perform atum.group_assert_writable(new.sender_id::uuid,new.conversation_id); return new; end if;
    select * into addressed from atum.addressed_turn_jobs j where j.id::text=new.metadata->>'addressed_job_id' and j.conversation_id=new.conversation_id and j.status='processing'
      and j.lease_token is not null and j.lease_expires_at>clock_timestamp() and j.actor_membership_epoch is not null and j.target_type=new.sender_type::text
      and coalesce(j.assistant_id::text,j.specialist_id)=new.sender_id and j.source_message_id=new.reply_to_message_id;
    if not found or not atum_private.addressed_job_valid(addressed) then raise exception 'group_target_delivery_unavailable' using errcode='55000'; end if;
    return new;
  end if;
  if new.forwarded_from_message_id is not null and exists(select 1 from atum.messages m where m.id=new.forwarded_from_message_id and atum.is_group_conversation(m.conversation_id)) then raise exception 'group_forward_unavailable' using errcode='55000'; end if;
  select mode into target_mode from atum.conversations where id=new.conversation_id;
  if target_mode is null then raise exception 'conversation not found' using errcode='23503'; end if;
  if tg_op='UPDATE' and target_mode='normal' then return new; end if;
  if target_mode='anonymous' and new.sender_type<>'user' then raise exception 'anonymous conversations do not allow AI or specialist messages' using errcode='22023'; end if;
  if new.sender_type<>'user' then return new; end if;
  if new.sender_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' then raise exception 'invalid user sender' using errcode='22023'; end if;
  sender_user_id:=new.sender_id::uuid;
  if not exists(select 1 from atum.conversation_participants p where p.conversation_id=new.conversation_id and p.participant_type='user' and p.user_id=sender_user_id) then raise exception 'message sender is not a participant' using errcode='42501'; end if;
  select coalesce(array_agg(p.user_id order by p.user_id),'{}'::uuid[]) into peer_user_ids from atum.conversation_participants p where p.conversation_id=new.conversation_id and p.participant_type='user' and p.user_id<>sender_user_id;
  foreach peer_user_id in array peer_user_ids loop perform pg_advisory_xact_lock(hashtextextended(least(sender_user_id::text,peer_user_id::text)||':'||greatest(sender_user_id::text,peer_user_id::text),0)); end loop;
  if atum.conversation_has_block(new.conversation_id,sender_user_id) then raise exception 'interaction_blocked' using errcode='P0001'; end if;
  if new.forwarded_from_message_id is not null and exists(select 1 from atum.messages m join atum.conversations c on c.id=m.conversation_id where m.id=new.forwarded_from_message_id and c.mode='anonymous') then raise exception 'anonymous messages cannot leave their conversation' using errcode='22023'; end if;
  if target_mode='anonymous' then
    select count(*) filter(where p.participant_type='user'),count(*) filter(where p.participant_type='specialist') into user_participant_count,specialist_participant_count from atum.conversation_participants p where p.conversation_id=new.conversation_id;
    select count(*) into anonymous_settings_count from atum.conversation_participant_settings s where s.conversation_id=new.conversation_id and s.anon_key is not null;
    if user_participant_count<>2 or specialist_participant_count<>0 or anonymous_settings_count<>2 or new.kind<>'text' or new.payload is not null or new.forwarded_from_message_id is not null or coalesce(new.metadata,'{}'::jsonb)-'client_message_id'-'locale'<>'{}'::jsonb then raise exception 'invalid anonymous message' using errcode='22023'; end if;
  end if;
  return new;
end; $$;

create function atum.app_launch_session_authorized(target_app_id uuid,target_launch_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare code atum.app_launch_codes%rowtype; connection jsonb; app atum.apps%rowtype;
begin
  select * into code from atum.app_launch_codes where id=target_launch_id and app_id=target_app_id;
  if not found or code.state<>'redeemed' then return false; end if;
  connection:=atum.app_connection_state(code.user_id,code.app_id);
  select * into app from atum.apps where id=code.app_id;
  if connection->>'available' is distinct from 'true' or app.launch_policy='disabled'
    or app.active_version_id is distinct from code.app_version_id
    or not exists(select 1 from atum.app_launch_eligible_apps eligibility where eligibility.app_id=app.id
      and (not eligibility.cohort_gated or exists(select 1 from atum.app_launch_cohort_members member
        where member.app_id=app.id and member.user_id=code.user_id)))
    or not exists(select 1 from atum.app_launch_endpoints endpoint where endpoint.app_id=app.id
      and endpoint.app_version_id=code.app_version_id and endpoint.enabled and code.route_id=any(endpoint.session_route_ids))
    then return false; end if;
  if code.link_state='shadow' then
    return not app.connection_required and app.launch_policy='active_member' and connection->>'state'='never_linked';
  end if;
  return connection->>'state'='linked'
    and connection->>'installation_id'=code.installation_id::text
    and connection->>'link_epoch'=code.link_epoch::text
    and (not app.connection_required or connection->>'readiness'='ready');
end; $$;
revoke all on function atum.app_launch_session_authorized(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.app_launch_session_authorized(uuid,uuid) to service_role;
