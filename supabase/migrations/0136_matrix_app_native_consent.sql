-- Matrix-native consent and principal app lifecycle, over canonical authority.
begin;

create or replace function atum_private.app_connection_state_owned(
  target_user_id uuid,
  target_principal uuid,
  target_app_id uuid
)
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
  if not pg_catalog.pg_try_advisory_xact_lock_shared(atum_private.app_owner_lock_key('identity',target_app_id,target_user_id,target_principal)) then return jsonb_build_object('state','unavailable','reason','identity_busy'); end if;
  link := atum_private.app_link_state_owned(target_user_id,target_principal,target_app_id);
  if link ->> 'state' = 'unavailable' then return link; end if;
  -- A status/session read is a point-in-time observation, not a grant mutation.
  -- Do not write tuple locks/MultiXacts on the shared app row for every reader.
  -- Launch issuance and redemption serialize with app updates explicitly.
  select * into app from atum.apps entry where entry.id = target_app_id;
  eligible := app.status = 'active'
    and exists (
      select 1 from atum.app_versions version_entry
      where version_entry.id = app.active_version_id and version_entry.app_id = app.id
        and version_entry.status = 'approved' and version_entry.conformance_status = 'passed'
    ) and ((target_principal is null and not app.connection_required) or ((app.launch_policy = 'linked_only'
      or (target_principal is not null and not app.connection_required and app.launch_policy='active_member')) and exists (
      select 1 from atum.app_launch_eligible_apps eligibility
      where eligibility.app_id = app.id and (not eligibility.cohort_gated or exists (
        select 1 from atum.app_launch_cohort_members member
        where member.app_id = app.id and (target_principal is null and member.user_id=target_user_id)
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
    where installation.app_id = target_app_id and (installation.user_id is not distinct from target_user_id and installation.principal is not distinct from target_principal)
      and event.link_epoch = installation.link_epoch and event.event_type = 'link.unlinked'
    order by (event.delivered_at is not null) desc, event.created_at desc limit 1;
    cleanup := case when receipt.delivered_at is not null then 'complete'
      when receipt.id is null or receipt.dead_lettered_at is not null then 'unconfirmed' else 'pending' end;
  end if;
  return link || case when cleanup is null then '{}'::jsonb else jsonb_build_object('cleanup',cleanup) end
    || pg_catalog.jsonb_build_object(
    'connection_required', target_principal is not null or app.connection_required,
    'available', coalesce(eligible, false),
    'readiness', readiness
  );
end;
$$;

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
    -- Mutation order remains identity -> app -> code. A busy authority is
    -- retryable; neither the code nor the idempotency tuple is consumed.
    if not pg_try_advisory_xact_lock_shared(atum_private.app_owner_lock_key(
      'identity',code.app_id,code.user_id,code.principal)) then
      return jsonb_build_object('outcome','unavailable');
    end if;
    begin
      perform 1 from atum.apps where id=code.app_id for share nowait;
    exception when lock_not_available then
      return jsonb_build_object('outcome','unavailable');
    end;
    connection := atum_private.app_connection_state_owned(code.user_id,code.principal,code.app_id);
    if connection ->> 'state' = 'unavailable' then
      -- Preserve the code/idempotency tuple for retry; no invalidation or spend.
      return jsonb_build_object('outcome','unavailable');
    end if;
    if code.principal is not null and (
      atum.app_launch_declaration(code.app_id)->>'app_version_id' is distinct from code.app_version_id::text
      or not coalesce((atum.app_launch_declaration(code.app_id)->'session_route_ids') ? code.route_id,false)
    ) then return jsonb_build_object('outcome','invalid'); end if;
    if connection ->> 'available' is distinct from 'true'
      or (code.link_state = 'linked' and (
        connection ->> 'state' is distinct from 'linked'
        or connection ->> 'installation_id' is distinct from code.installation_id::text
        or connection ->> 'link_epoch' is distinct from code.link_epoch::text
      )) or (code.link_state = 'shadow' and (
        connection ->> 'state' is distinct from 'never_linked'
        or connection ->> 'connection_required' is distinct from 'false'
      )) or ((code.principal is not null or connection ->> 'connection_required' = 'true') and connection ->> 'readiness' is distinct from 'ready') then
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

create or replace function atum_private.member_disconnect_app_account_owned(
  target_user_id uuid,
  target_principal uuid,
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
  if num_nonnulls(target_user_id,target_principal) <> 1 or target_app_id is null then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'invalid_target'
    );
  end if;

  -- Serialize the membership check, authority read, server-owned replay key,
  -- and transition with every other identity mutation for this app/member.
  perform pg_catalog.pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app_id,target_user_id,target_principal));

  if target_principal is not null then
    -- Withdrawal remains possible after suspension; it never creates a grant.
    perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
      where p.id=target_principal and p.kind='human' for share of p,i;
    if not found then raise exception 'matrix_denied' using errcode='42501'; end if;
  elsif not exists (
    select 1 from atum.account_memberships membership
    where membership.user_id=target_user_id and membership.status='active'
  ) then
    return pg_catalog.jsonb_build_object(
      'state', 'unavailable',
      'reason', 'membership_inactive'
    );
  end if;

  -- Withdrawal applies to pending browser/launch work too, even when no
  -- installation or settled account link has ever existed.
  if target_principal is null then
    perform atum_private.cancel_app_link_initiations(target_user_id,target_app_id,'member_disconnected');
  else
    update atum.app_link_initiations set state='cancelled',ticket_hash=null,
      cancelled_at=clock_timestamp(),cancel_reason='member_disconnected'
    where principal=target_principal and app_id=target_app_id and state in ('issued','bound');
  end if;
  update atum.app_launch_codes code set state = 'invalidated', code_hash = null,
    invalidated_at = clock_timestamp(), invalidation_reason = 'operator'
  where code.app_id = target_app_id and (code.user_id is not distinct from target_user_id and code.principal is not distinct from target_principal) and code.state in ('prepared','signed');

  select * into target_installation
  from atum.app_installations installation
  where installation.app_id = target_app_id
    and (installation.user_id is not distinct from target_user_id and installation.principal is not distinct from target_principal)
    and installation.status in ('active', 'revoked')
  for update;

  if target_installation.id is null then
    if exists (
      select 1 from atum.app_installations installation
      where installation.app_id = target_app_id
        and (installation.user_id is not distinct from target_user_id and installation.principal is not distinct from target_principal)
    ) or exists (
      select 1 from atum.app_subjects subject
      where subject.app_id = target_app_id
        and (subject.user_id is not distinct from target_user_id and subject.principal is not distinct from target_principal)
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

  transition_result := atum_private.unlink_app_account_owned(
    target_app_id,
    target_user_id,
    target_principal,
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
     or initiation.user_id is distinct from target_user_id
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

-- Suspension must commit local denial and durable partner withdrawal together.
-- Existing mutations can hold an app identity lock before waiting on this
-- principal row. Never wait in that reverse order: abort with 40001, allowing
-- the operator to retry the whole state transition after the contender settles.
create function atum_private.suspend_principal_app_connections()
returns trigger language plpgsql security definer set search_path='' as $$
declare target_app uuid;
begin
  for target_app in
    select app_id from atum.app_installations where principal=new.id
    union select app_id from atum.app_link_initiations where principal=new.id and state in ('issued','bound')
    union select app_id from atum.app_launch_codes where principal=new.id and state in ('prepared','signed')
    order by app_id
  loop
    if not pg_try_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app,null,new.id)) then
      raise exception 'matrix_principal_busy' using errcode='40001';
    end if;
    update atum.app_link_initiations set state='cancelled',ticket_hash=null,
      cancelled_at=clock_timestamp(),cancel_reason='membership_suspended'
    where principal=new.id and app_id=target_app and state in ('issued','bound');
    update atum.app_launch_codes set state='invalidated',code_hash=null,
      invalidated_at=clock_timestamp(),invalidation_reason='operator'
    where principal=new.id and app_id=target_app and state in ('prepared','signed');
    perform atum_private.unlink_app_account_owned(target_app,null,new.id,'membership_suspended',
      'principal-suspend:'||new.id::text||':'||target_app::text||':'||
      coalesce((select link_epoch::text from atum.app_installations
        where principal=new.id and app_id=target_app and status in ('active','revoked')),'0'));
  end loop;
  return new;
end $$;
revoke all on function atum_private.suspend_principal_app_connections() from public,anon,authenticated,service_role;
create trigger principals_suspend_app_connections after update of state on atum.principals
for each row when (new.kind='human' and new.state='suspended' and old.state is distinct from new.state)
execute function atum_private.suspend_principal_app_connections();

alter table atum.app_link_initiations
  add column attached_claim_id uuid,
  add constraint matrix_claim_attachment_same_app_fk foreign key(attached_claim_id,app_id) references atum.app_claims(id,app_id),
  add constraint matrix_claim_attachment_owner check(attached_claim_id is null or principal is not null);
create unique index matrix_claim_attachment_unique on atum.app_link_initiations(attached_claim_id)
  where attached_claim_id is not null;
-- Claim freshness is event time, not the start of a possibly long transaction.
alter table atum.app_claims alter column created_at set default clock_timestamp();

create or replace function atum_private.redeem_app_claim_owned(
  target_claim_id uuid,
  target_user_id uuid,
  target_principal uuid,
  stable_idempotency_key text,
  canonical_request_digest text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  claim atum.app_claims%rowtype;
  observed text;
  replay atum.app_claim_idempotency%rowtype;
  target_membership_id uuid;
  identity record;
  linked jsonb;
  target_link_id uuid;
  linked_subject text;
  redeemed atum.app_claims%rowtype;
  result jsonb;
begin
  if target_claim_id is null or num_nonnulls(target_user_id,target_principal) <> 1
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 8 and 200
     or stable_idempotency_key !~ '^[A-Za-z0-9][A-Za-z0-9._:-]*$'
     or canonical_request_digest is null
     or canonical_request_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'claim_invalid_request' using errcode = '22023';
  end if;

  -- Membership is checked before any claim state is disclosed so an inactive
  -- member can never distinguish a live claim from an unknown one.
  target_membership_id := atum_private.require_app_owner(target_user_id,target_principal);

  select * into claim from atum.app_claims entry where entry.id = target_claim_id;
  if claim.id is null then
    raise exception 'claim_not_found' using errcode = 'P0002';
  end if;

  -- Identity precedes claim rows, matching withdrawal and initiation.
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',claim.app_id,target_user_id,target_principal));
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.claim:' || claim.app_id::text || ':' || claim.external_account_ref, 0
  ));
  observed := atum_private.observe_app_claim_expiry(claim.id);
  select * into claim from atum.app_claims entry where entry.id = target_claim_id;

  -- Attachment is a durable reservation, even after its initiation expires or
  -- is cancelled. Possession of a captured token cannot switch identity domains.
  if exists(select 1 from atum.app_link_initiations i where i.attached_claim_id=claim.id
    and i.principal is distinct from target_principal) then
    raise exception 'claim_reserved' using errcode='42501';
  end if;

  if observed = 'redeemed' then
    -- Same-user replay returns the original body. Another user learns only
    -- that the claim is spent, never who spent it.
    if row(claim.redeemed_user_id,claim.principal) is distinct from row(target_user_id,target_principal) then
      raise exception 'claim_already_redeemed' using errcode = '23505';
    end if;
    select * into replay from atum.app_claim_idempotency entry
    where entry.claim_id = claim.id and entry.operation = 'claim.redeem';
    if replay.id is not null and replay.request_digest <> canonical_request_digest then
      raise exception 'claim_idempotency_conflict' using errcode = '23505';
    end if;
    return pg_catalog.jsonb_build_object(
      'claim_id', claim.id,
      'installation_id', claim.installation_id,
      'link_id', claim.link_id,
      'pairwise_subject', claim.pairwise_subject,
      'redeemed_at', claim.redeemed_at,
      'replay', true
    );
  end if;
  if observed = 'expired' then raise exception 'claim_expired' using errcode = '55000'; end if;
  if observed = 'revoked' then raise exception 'claim_revoked' using errcode = '55000'; end if;
  if observed = 'superseded' then raise exception 'claim_superseded' using errcode = '55000'; end if;
  if observed is distinct from 'pending' then
    raise exception 'claim_not_pending' using errcode = '55000';
  end if;

  select * into replay from atum.app_claim_idempotency entry
  where entry.app_version_id = claim.app_version_id
    and entry.operation = 'claim.redeem'
    and entry.idempotency_key = stable_idempotency_key;
  if replay.id is not null then
    raise exception 'claim_idempotency_conflict' using errcode = '23505';
  end if;

  if target_principal is not null then
    perform atum_private.require_matrix_app_link_eligible(claim.app_id);
    select * into identity from atum.matrix_app_installation(target_principal,claim.app_id);
  else
    select * into identity from atum_private.resolve_or_create_active_app_installation(claim.app_id,target_user_id);
  end if;
  if identity.installation_id is null then
    raise exception 'claim_identity_unavailable' using errcode = '55000';
  end if;

  -- One effect per claim: the link idempotency key is derived from the claim,
  -- so a lifecycle retry or a redeem race can never mint a second link.
  linked := atum_private.establish_app_account_link_owned(
    claim.app_id, target_user_id, target_principal, identity.installation_id,
    identity.subject_token, claim.app_version_id,
    claim.external_account_ref, 'claim:' || claim.id::text
  );
  target_link_id := (linked ->> 'link_id')::uuid;
  linked_subject := linked ->> 'subject';
  if target_link_id is null or linked_subject is null then
    raise exception 'claim_link_result_invalid' using errcode = '55000';
  end if;

  update atum.app_claims entry
  set status = 'redeemed', redeemed_user_id = target_user_id, principal=target_principal,
      installation_id = identity.installation_id, link_id = target_link_id,
      pairwise_subject = linked_subject, redeemed_at = clock_timestamp()
  where entry.id = claim.id
  returning * into redeemed;

  -- A match candidate is an optional precursor, not a precondition. When one
  -- exists it converges to the same terminal state as the direct claim path.
  update atum.app_match_candidates candidate
  set status = 'linked', link_id = target_link_id,
      linked_at = coalesce(candidate.linked_at, clock_timestamp())
  where candidate.membership_id = target_membership_id
    and candidate.app_id = claim.app_id
    and candidate.status in ('matched', 'dismissed', 'linked');

  result := pg_catalog.jsonb_build_object(
    'claim_id', redeemed.id,
    'installation_id', redeemed.installation_id,
    'link_id', redeemed.link_id,
    'pairwise_subject', redeemed.pairwise_subject,
    'redeemed_at', redeemed.redeemed_at,
    'replay', false
  );

  insert into atum.app_claim_idempotency (
    app_id, app_version_id, operation, idempotency_key,
    request_digest, claim_id, result
  ) values (
    redeemed.app_id, redeemed.app_version_id, 'claim.redeem', stable_idempotency_key,
    canonical_request_digest, redeemed.id, result
  );

  -- Never call the app synchronously. The outbox row is the only notification
  -- path and carries no Atum user id, email, phone, or raw app identifier.
  insert into atum.app_claim_lifecycle_outbox (
    claim_id, app_id, app_version_id, event_type, payload, occurred_at
  ) values (
    redeemed.id, redeemed.app_id, redeemed.app_version_id, 'claim.redeemed',
    pg_catalog.jsonb_build_object(
      'claim_id', redeemed.id,
      'installation_id', redeemed.installation_id,
      'pairwise_subject', redeemed.pairwise_subject,
      'external_account_ref_hash', redeemed.external_account_ref
    ),
    redeemed.redeemed_at
  )
  on conflict (claim_id, event_type) do nothing;

  return result;
end;
$$;

create or replace function atum_private.redeem_app_claim_owned(
  target_claim_id uuid,
  target_user_id uuid,
  target_principal uuid,
  stable_idempotency_key text,
  canonical_request_digest text,
  target_initiation_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  claim atum.app_claims%rowtype;
  initiation atum.app_link_initiations%rowtype;
  policy text;
  observed text;
  result jsonb;
begin
  perform atum_private.require_app_owner(target_user_id,target_principal);
  select * into claim from atum.app_claims entry where entry.id = target_claim_id;
  if claim.id is null then
    return atum_private.redeem_app_claim_owned(
      target_claim_id, target_user_id, target_principal, stable_idempotency_key, canonical_request_digest
    );
  end if;
  if claim.status = 'redeemed' and row(claim.redeemed_user_id,claim.principal) is not distinct from row(target_user_id,target_principal) then
    return atum_private.redeem_app_claim_owned(
      target_claim_id, target_user_id, target_principal, stable_idempotency_key, canonical_request_digest
    );
  end if;
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',claim.app_id,target_user_id,target_principal));
  -- A contender may have settled this exact claim while we waited. Re-read
  -- before interpreting its now-consumed initiation as a new request.
  select * into claim from atum.app_claims entry where entry.id=target_claim_id;
  if claim.status='redeemed' and row(claim.redeemed_user_id,claim.principal)
    is not distinct from row(target_user_id,target_principal) then
    return atum_private.redeem_app_claim_owned(target_claim_id,target_user_id,target_principal,
      stable_idempotency_key,canonical_request_digest);
  end if;
  select app.link_initiation_policy into policy from atum.apps app where app.id = claim.app_id;
  if (policy = 'required' or target_principal is not null) and target_initiation_id is null then
    raise exception 'link_initiation_required' using errcode = '42501';
  end if;

  if target_initiation_id is not null then
    select * into initiation from atum.app_link_initiations entry
    where entry.id = target_initiation_id;
    if initiation.id is not null and row(initiation.user_id,initiation.principal) is distinct from row(target_user_id,target_principal) then
      raise exception 'link_initiation_account_mismatch' using errcode = '42501';
    end if;
    observed := atum_private.observe_app_link_initiation_expiry(target_initiation_id);
    select * into initiation from atum.app_link_initiations entry
    where entry.id = target_initiation_id;
  end if;

  if (policy = 'required' or target_principal is not null) and (
    initiation.id is null or observed is distinct from 'bound'
    or initiation.app_id <> claim.app_id
  ) then
    raise exception 'link_initiation_not_bound' using errcode = '42501';
  end if;

  if target_principal is not null and initiation.attached_claim_id is distinct from claim.id then
    raise exception 'matrix_claim_not_attached' using errcode='42501';
  end if;

  result := atum_private.redeem_app_claim_owned(
    target_claim_id, target_user_id, target_principal, stable_idempotency_key, canonical_request_digest
  );
  if initiation.id is not null and observed = 'bound'
     and row(initiation.user_id,initiation.principal) is not distinct from row(target_user_id,target_principal) and initiation.app_id = claim.app_id then
    perform atum_private.consume_app_link_initiation_owned(
      initiation.id, target_user_id, target_principal, claim.app_id, claim.id
    );
  end if;
  return result;
end;
$$;

-- Browser possession handoff only. No identity, link, consent or outbox grant.
create function atum.matrix_attach_app_claim(target_principal uuid,target_initiation_id uuid,candidate_token_hash text)
returns boolean language plpgsql security definer set search_path='' as $$
declare initiation atum.app_link_initiations; claim atum.app_claims; verdict record;
begin
  if target_principal is null or target_initiation_id is null
    or candidate_token_hash is null or candidate_token_hash !~ '^[0-9a-f]{64}$' then return false; end if;
  select * into verdict from atum.check_rate_limit('matrix-claim-attach:'||target_initiation_id::text,20,600);
  if not verdict.allowed then return false; end if;
  perform atum_private.require_app_owner(null,target_principal);
  select * into initiation from atum.app_link_initiations where id=target_initiation_id and principal=target_principal;
  if not found then return false; end if;
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',initiation.app_id,null,target_principal));
  if atum_private.observe_app_link_initiation_expiry(initiation.id) is distinct from 'bound' then return false; end if;
  select * into initiation from atum.app_link_initiations where id=target_initiation_id for update;
  select * into claim from atum.app_claims where token_hash=candidate_token_hash for update;
  if not found or claim.app_id<>initiation.app_id or claim.status<>'pending'
    or claim.expires_at<=clock_timestamp() or claim.created_at<initiation.bound_at
    or (initiation.attached_claim_id is not null and initiation.attached_claim_id<>claim.id)
    or exists(select 1 from atum.app_link_initiations i where i.attached_claim_id=claim.id and i.id<>initiation.id)
    then return false; end if;
  update atum.app_link_initiations set attached_claim_id=claim.id where id=initiation.id;
  return true;
end $$;
revoke all on function atum.matrix_attach_app_claim(uuid,uuid,text) from public,anon,authenticated;
grant execute on function atum.matrix_attach_app_claim(uuid,uuid,text) to service_role;

create function atum.matrix_confirm_app_link(target_principal uuid,target_app_id uuid,target_initiation_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare initiation atum.app_link_initiations;
begin
  perform atum_private.require_app_owner(null,target_principal);
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app_id,null,target_principal));
  select * into initiation from atum.app_link_initiations
    where id=target_initiation_id and principal=target_principal and app_id=target_app_id for update;
  if not found or initiation.attached_claim_id is null or initiation.state not in ('bound','consumed')
    then raise exception 'matrix_claim_not_attached' using errcode='42501'; end if;
  return atum_private.redeem_app_claim_owned(initiation.attached_claim_id,null,target_principal,
    'matrix-confirm:'||initiation.id::text,
    encode(sha256(convert_to(jsonb_build_array('matrix-confirm',target_principal,target_app_id,
      initiation.id,initiation.attached_claim_id)::text,'UTF8')),'hex'),initiation.id);
end $$;
revoke all on function atum.matrix_confirm_app_link(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_confirm_app_link(uuid,uuid,uuid) to service_role;

-- Narrow projection for the authenticated native caller, never a claim/token.
create function atum.matrix_app_link_status(target_principal uuid,target_app_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare initiation atum.app_link_initiations; step text;
begin
  perform atum_private.require_app_owner(null,target_principal);
  select * into initiation from atum.app_link_initiations
    where principal=target_principal and app_id=target_app_id order by issued_at desc,id desc limit 1;
  if not found then return jsonb_build_object('step','idle'); end if;
  step:=case
    when initiation.state='consumed' then 'consumed'
    when initiation.state='issued' and initiation.ticket_expires_at>clock_timestamp() then 'in_progress'
    when initiation.state='bound' and initiation.binding_expires_at>clock_timestamp() then
      case when initiation.attached_claim_id is null then 'in_progress'
        when exists(select 1 from atum.app_claims where id=initiation.attached_claim_id
          and status='pending' and expires_at>clock_timestamp()) then 'awaiting_confirmation'
        else 'incomplete' end
    else 'incomplete' end;
  return jsonb_build_object('step',step,'initiation_id',initiation.id);
end $$;
revoke all on function atum.matrix_app_link_status(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_app_link_status(uuid,uuid) to service_role;

-- New browser callers check the flag before the canonical one-use transition.
-- The legacy two-argument service-only API is unchanged; old deployments must
-- not receive Matrix traffic. No principal tickets are issued with the flag off.
create function atum.bind_app_link_initiation_v2(candidate_ticket_hash text,candidate_provider_attempt_hash text,allow_principal boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if allow_principal is distinct from true and exists(select 1 from atum.app_link_initiations
    where ticket_hash=candidate_ticket_hash and principal is not null) then return null; end if;
  return atum_private.bind_app_link_initiation_v2(candidate_ticket_hash,candidate_provider_attempt_hash);
end $$;
revoke all on function atum.bind_app_link_initiation_v2(text,text,boolean) from public,anon,authenticated;
grant execute on function atum.bind_app_link_initiation_v2(text,text,boolean) to service_role;

commit;
