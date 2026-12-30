-- Matrix owns the existing app connection pipeline, not a parallel pipeline.
-- Legacy wrappers survive only until M4. No principal is an auth.users UUID.
begin;

alter table atum.app_claims add column principal uuid references atum.principals(id);
alter table atum.app_claims drop constraint app_claims_check1;
alter table atum.app_claims add constraint app_claims_owner_state check (
  (status='pending' and redeemed_user_id is null and principal is null
    and installation_id is null and link_id is null and pairwise_subject is null
    and redeemed_at is null and revoked_at is null and revocation_reason is null
    and expired_at is null and superseded_at is null and superseded_by_claim_id is null)
  or (status='redeemed' and num_nonnulls(redeemed_user_id,principal)=1
    and installation_id is not null and link_id is not null and pairwise_subject is not null
    and redeemed_at is not null and revoked_at is null and revocation_reason is null
    and expired_at is null and superseded_at is null and superseded_by_claim_id is null)
  or (status='revoked' and principal is null and revoked_at is not null
    and revocation_reason is not null and redeemed_at is null and expired_at is null and superseded_at is null)
  or (status='expired' and principal is null and expired_at is not null
    and redeemed_at is null and revoked_at is null and superseded_at is null)
  or (status='superseded' and principal is null and superseded_at is not null
    and superseded_by_claim_id is not null and redeemed_at is null and revoked_at is null and expired_at is null)
);
alter table atum.app_installations add constraint app_installations_principal_tuple unique(id,app_id,principal);
alter table atum.app_claims add constraint app_claims_principal_installation_fk
  foreign key(installation_id,app_id,principal) references atum.app_installations(id,app_id,principal);

alter table atum.app_link_initiations alter column user_id drop not null;
alter table atum.app_link_initiations add column principal uuid references atum.principals(id);
alter table atum.app_link_initiations add constraint app_link_initiations_one_owner
  check(num_nonnulls(user_id,principal)=1);
create unique index app_link_initiations_live_principal_app_key
  on atum.app_link_initiations(principal,app_id) where state in ('issued','bound');

alter table atum.app_launch_codes alter column user_id drop not null;
alter table atum.app_launch_codes add column principal uuid references atum.principals(id);
alter table atum.app_launch_codes add constraint app_launch_codes_one_owner check(num_nonnulls(user_id,principal)=1);
alter table atum.app_launch_codes add constraint app_launch_codes_principal_installation_fk
  foreign key(installation_id,app_id,principal) references atum.app_installations(id,app_id,principal);
create index app_launch_codes_principal_app_idx on atum.app_launch_codes(principal,app_id,issued_at)
  where principal is not null;

alter table atum.app_identity_events add column principal uuid references atum.principals(id);
alter table atum.app_identity_events add constraint app_identity_events_one_domain
  check(num_nonnulls(user_id,principal)<=1);
-- Prior 0134 receipts are attributed from their immutable installation, never
-- by equating UUIDs from different identity domains.
alter table atum.app_identity_events disable trigger app_identity_events_guard;
update atum.app_identity_events e set principal=i.principal
  from atum.app_installations i where i.id=e.installation_id and i.app_id=e.app_id
  and i.principal is not null and e.user_id is null;
update atum.app_identity_events e set principal=s.principal
  from atum.app_subjects s where s.id=e.subject_id and s.app_id=e.app_id
  and e.installation_id is null and s.principal is not null and e.user_id is null;
alter table atum.app_identity_events enable trigger app_identity_events_guard;
create function atum_private.attribute_app_identity_event()
returns trigger language plpgsql set search_path='' as $$
declare owner uuid;
begin
  if new.installation_id is not null then
    select principal into owner from atum.app_installations where id=new.installation_id and app_id=new.app_id;
  elsif new.subject_id is not null then
    select principal into owner from atum.app_subjects where id=new.subject_id and app_id=new.app_id;
  end if;
  if owner is not null then
    if new.user_id is not null or (new.principal is not null and new.principal<>owner) then
      raise exception 'app_identity_owner_mismatch' using errcode='23514';
    end if;
    new.principal:=owner;
  elsif new.principal is not null then
    raise exception 'app_identity_owner_mismatch' using errcode='23514';
  end if;
  return new;
end; $$;
create trigger app_identity_events_attribute before insert on atum.app_identity_events
  for each row execute function atum_private.attribute_app_identity_event();
revoke all on function atum_private.attribute_app_identity_event() from public,anon,authenticated,service_role;

create function atum_private.require_app_owner(target_user_id uuid,target_principal uuid)
returns uuid language plpgsql security definer set search_path='' as $$
begin
  if num_nonnulls(target_user_id,target_principal)<>1 then
    raise exception 'matrix_invalid' using errcode='22023';
  end if;
  if target_principal is null then
    return atum_private.require_active_account_membership(target_user_id);
  end if;
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=target_principal and p.kind='human' and p.state='active' for share of p,i;
  if not found then raise exception 'matrix_denied' using errcode='42501'; end if;
  return null;
end; $$;
revoke all on function atum_private.require_app_owner(uuid,uuid) from public,anon,authenticated,service_role;

-- Namespace is part of authority: preserve legacy locks, isolate principals.
create function atum_private.app_owner_lock_key(kind text,app uuid,usr uuid,principal uuid)
returns bigint language sql immutable set search_path='' as $$
  select pg_catalog.hashtextextended('atum.'||kind||
    case when principal is null then ':'||app::text||':'||usr::text
      else '.p:'||app::text||':'||principal::text end,0)
$$;
revoke all on function atum_private.app_owner_lock_key(text,uuid,uuid,uuid) from public,anon,authenticated,service_role;

-- Link creation has provider-side effects too. Deny unsupported cohorts before
-- issuing consent or consuming a claim, not merely when a launch is requested.
create function atum_private.require_matrix_app_link_eligible(target_app_id uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform 1 from atum.apps app
    join atum.app_versions version on version.id=app.active_version_id and version.app_id=app.id
    join atum.app_launch_eligible_apps eligibility on eligibility.app_id=app.id
    where app.id=target_app_id and app.status='active'
      and version.status='approved' and version.conformance_status='passed'
      and not eligibility.cohort_gated
      and (app.launch_policy='linked_only'
        or (not app.connection_required and app.launch_policy='active_member'))
    for share of app,version,eligibility;
  if not found then raise exception 'matrix_app_unavailable' using errcode='42501'; end if;
end; $$;
revoke all on function atum_private.require_matrix_app_link_eligible(uuid) from public,anon,authenticated,service_role;

-- Freeze ownership after creation/claim consumption. Binding and terminal
-- timestamps can advance, but a receipt cannot be rebound to another actor.
create function atum_private.guard_app_connection_owner()
returns trigger language plpgsql set search_path='' as $$
begin
  if tg_table_name='app_claims' then
    if old.status='redeemed' and row(new.principal,new.redeemed_user_id,new.installation_id,new.link_id)
      is distinct from row(old.principal,old.redeemed_user_id,old.installation_id,old.link_id) then
      raise exception 'app_connection_owner_immutable' using errcode='23514';
    end if;
  elsif row(new.principal,new.user_id,new.app_id) is distinct from row(old.principal,old.user_id,old.app_id) then
    raise exception 'app_connection_owner_immutable' using errcode='23514';
  end if;
  return new;
end; $$;
create trigger app_claims_owner_immutable before update on atum.app_claims
  for each row execute function atum_private.guard_app_connection_owner();
create trigger app_link_initiations_owner_immutable before update on atum.app_link_initiations
  for each row execute function atum_private.guard_app_connection_owner();
create trigger app_launch_codes_owner_immutable before update on atum.app_launch_codes
  for each row execute function atum_private.guard_app_connection_owner();
revoke all on function atum_private.guard_app_connection_owner() from public,anon,authenticated,service_role;

-- Shared authority bodies. Both entrypoint domains use these exact operations.
create function atum_private.establish_app_account_link_owned(
  target_app_id uuid,
  target_user_id uuid,
  target_principal uuid,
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
declare
  installation atum.app_installations%rowtype;
  subject atum.app_subjects%rowtype;
  existing atum.app_account_links%rowtype;
  linked atum.app_account_links%rowtype;
  replay_event atum.app_identity_events%rowtype;
  link_event_type text;
begin
  if target_app_id is null or num_nonnulls(target_user_id,target_principal) <> 1
     or target_installation_id is null or expected_subject_token is null
     or expected_app_version_id is null or candidate_external_account_ref is null
     or candidate_external_account_ref !~ '^[A-Za-z0-9_-]{43}$'
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_external_account_ref' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app_id,target_user_id,target_principal));
  if not exists (
    select 1 from atum.apps app
    where app.id = target_app_id and app.status = 'active'
    for share of app
  ) then raise exception 'link_app_is_not_active' using errcode = '55000'; end if;
  select * into installation from atum.app_installations candidate
  where candidate.id = target_installation_id and candidate.app_id = target_app_id
    and (candidate.user_id is not distinct from target_user_id and candidate.principal is not distinct from target_principal) and candidate.status = 'active'
  for update;
  select * into subject from atum.app_subjects candidate
  where candidate.id = installation.subject_id and candidate.app_id = target_app_id
    and (candidate.user_id is not distinct from target_user_id and candidate.principal is not distinct from target_principal) and candidate.status = 'active'
    and candidate.is_primary and candidate.subject_token = expected_subject_token
  for update;
  if installation.id is null or subject.id is null then
    raise exception 'link_identity_unavailable' using errcode = '55000';
  end if;
  if not exists (
    select 1 from atum.app_versions version_entry
    where version_entry.id = expected_app_version_id
      and version_entry.app_id = target_app_id
      and version_entry.status = 'approved'
      and version_entry.conformance_status = 'passed'
    for share of version_entry
  ) then raise exception 'invalid_link_app_version' using errcode = '22023'; end if;

  select * into existing from atum.app_account_links candidate
  where candidate.app_id = target_app_id
    and candidate.external_account_ref = candidate_external_account_ref
    and candidate.authority_state in ('provisional', 'active')
  for update;
  if existing.id is not null and existing.installation_id <> installation.id then
    raise exception 'external_account_already_linked' using errcode = '23505';
  end if;
  if existing.id is null then
    select * into existing from atum.app_account_links candidate
    where candidate.installation_id = installation.id
      and candidate.authority_state in ('provisional', 'active')
    for update;
    if existing.id is not null
       and existing.external_account_ref <> candidate_external_account_ref then
      raise exception 'installation_link_conflict' using errcode = '23505';
    end if;
  end if;

  select * into replay_event
  from atum.app_identity_events event
  where event.app_id = target_app_id
    and event.idempotency_key = stable_idempotency_key;
  if replay_event.id is not null then
    if existing.id is null
       or existing.authority_state <> 'active'
       or row(replay_event.app_id, replay_event.app_version_id, replay_event.user_id,
              replay_event.installation_id, replay_event.subject_id, replay_event.link_id)
          is distinct from row(target_app_id, expected_app_version_id, target_user_id,
              installation.id, subject.id, existing.id)
       or replay_event.event_type not in ('link_created', 'link_activated') then
      raise exception 'identity_event_idempotency_collision' using errcode = '23505';
    end if;
    return jsonb_build_object(
      'link_id', existing.id, 'installation_id', installation.id,
      'subject', subject.subject_token, 'authority_state', existing.authority_state
    );
  end if;

  if existing.id is null then
    insert into atum.app_account_links (
      app_id, installation_id, subject_id, established_app_version_id,
      external_account_ref, link_origin, authority_state, linked_at
    ) values (
      target_app_id, installation.id, subject.id, expected_app_version_id,
      candidate_external_account_ref, 'explicit', 'active', now()
    ) returning * into linked;
    link_event_type := 'link_created';
  elsif existing.authority_state = 'active' then
    linked := existing;
    link_event_type := 'link_activated';
  elsif existing.authority_state = 'provisional' then
    update atum.app_account_links candidate
    set established_app_version_id = expected_app_version_id,
        authority_state = 'active', linked_at = coalesce(candidate.linked_at, now()),
        unlinked_at = null
    where candidate.id = existing.id
    returning * into linked;
    link_event_type := 'link_activated';
  else
    raise exception 'app_account_link_is_terminal' using errcode = '55000';
  end if;

  perform atum.record_app_identity_event(
    target_app_id, expected_app_version_id, target_user_id, installation.id,
    subject.id, linked.id,
    link_event_type,
    stable_idempotency_key,
    jsonb_build_object('authority_state', linked.authority_state)
  );
  return jsonb_build_object(
    'link_id', linked.id, 'installation_id', installation.id,
    'subject', subject.subject_token, 'authority_state', linked.authority_state
  );
end;
$$;
revoke all on function atum_private.establish_app_account_link_owned(uuid,uuid,uuid,uuid,text,uuid,text,text) from public,anon,authenticated,service_role;

create or replace function atum.establish_app_account_link(
  target_app_id uuid,
  target_user_id uuid,
  target_installation_id uuid,
  expected_subject_token text,
  expected_app_version_id uuid,
  candidate_external_account_ref text,
  stable_idempotency_key text
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.establish_app_account_link_owned(target_app_id,target_user_id,null::uuid,target_installation_id,expected_subject_token,expected_app_version_id,candidate_external_account_ref,stable_idempotency_key);
$$;

create function atum_private.redeem_app_claim_owned(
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
revoke all on function atum_private.redeem_app_claim_owned(uuid,uuid,uuid,text,text) from public,anon,authenticated,service_role;

create or replace function atum_private.redeem_app_claim(
  target_claim_id uuid,
  target_user_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.redeem_app_claim_owned(target_claim_id,target_user_id,null::uuid,stable_idempotency_key,canonical_request_digest);
$$;

create function atum_private.consume_app_link_initiation_owned(
  target_initiation_id uuid,
  target_user_id uuid,
  target_principal uuid,
  target_app_id uuid,
  target_claim_id uuid
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare observed text;
begin
  if target_initiation_id is null or num_nonnulls(target_user_id,target_principal) <> 1
     or target_app_id is null or target_claim_id is null then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  observed := atum_private.observe_app_link_initiation_expiry(target_initiation_id);
  if observed is distinct from 'bound' then
    raise exception 'link_initiation_not_bound' using errcode = '42501';
  end if;
  update atum.app_link_initiations entry
  set state = 'consumed', consumed_at = clock_timestamp(), claim_id = target_claim_id, consent_source='user_confirmation'
  where entry.id = target_initiation_id and entry.state = 'bound'
    and (entry.user_id is not distinct from target_user_id and entry.principal is not distinct from target_principal) and entry.app_id = target_app_id;
  if not found then
    raise exception 'link_initiation_account_mismatch' using errcode = '42501';
  end if;
  return true;
end;
$$;
revoke all on function atum_private.consume_app_link_initiation_owned(uuid,uuid,uuid,uuid,uuid) from public,anon,authenticated,service_role;

create or replace function atum_private.consume_app_link_initiation(
  target_initiation_id uuid,
  target_user_id uuid,
  target_app_id uuid,
  target_claim_id uuid
)
returns boolean language sql security definer set search_path='' as $$
  select atum_private.consume_app_link_initiation_owned(target_initiation_id,target_user_id,null::uuid,target_app_id,target_claim_id);
$$;

create function atum_private.redeem_app_claim_owned(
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
revoke all on function atum_private.redeem_app_claim_owned(uuid,uuid,uuid,text,text,uuid) from public,anon,authenticated,service_role;

create or replace function atum_private.redeem_app_claim(
  target_claim_id uuid,
  target_user_id uuid,
  stable_idempotency_key text,
  canonical_request_digest text,
  target_initiation_id uuid
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.redeem_app_claim_owned(target_claim_id,target_user_id,null::uuid,stable_idempotency_key,canonical_request_digest,target_initiation_id);
$$;

create or replace function atum.matrix_redeem_app_claim(
  target_claim_id uuid,
  target_principal uuid,
  stable_idempotency_key text,
  canonical_request_digest text,
  target_initiation_id uuid
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.redeem_app_claim_owned(target_claim_id,null::uuid,target_principal,stable_idempotency_key,canonical_request_digest,target_initiation_id);
$$;
revoke all on function atum.matrix_redeem_app_claim(uuid,uuid,text,text,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_redeem_app_claim(uuid,uuid,text,text,uuid) to service_role;

create function atum_private.issue_app_link_initiation_owned(
  target_user_id uuid,
  target_principal uuid,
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
  if num_nonnulls(target_user_id,target_principal) <> 1 or target_app_id is null
     or candidate_origin not in ('desktop', 'browser')
     or candidate_ticket_hash is null or candidate_ticket_hash !~ '^[0-9a-f]{64}$'
     or ticket_ttl_seconds not between 60 and 300
     or binding_ttl_seconds not between 300 and 3600 then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  perform atum_private.require_app_owner(target_user_id,target_principal);
  select app.slug into app_slug from atum.apps app
  where app.id = target_app_id and app.status = 'active';
  if app_slug is null then
    raise exception 'link_initiation_app_unavailable' using errcode = '55000';
  end if;
  select * into verdict from atum.check_rate_limit(
    'app-link-start:' || coalesce('p:'||target_principal::text,target_user_id::text), 10, 600
  );
  if not verdict.allowed then
    raise exception 'link_initiation_rate_limited' using errcode = 'P0001';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app_id,target_user_id,target_principal));
  if target_principal is not null then
    perform atum_private.require_matrix_app_link_eligible(target_app_id);
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.link-initiation:' || coalesce('p:'||target_principal::text,target_user_id::text) || ':' || target_app_id::text, 0
  ));
  update atum.app_link_initiations entry
  set state = 'superseded', ticket_hash = null
  where (entry.user_id is not distinct from target_user_id and entry.principal is not distinct from target_principal) and entry.app_id = target_app_id
    and entry.state in ('issued', 'bound');
  insert into atum.app_link_initiations (
    id, user_id, principal, app_id, origin, ticket_hash, state, ticket_expires_at, binding_ttl_seconds
  ) values (
    new_id, target_user_id, target_principal, target_app_id, candidate_origin,
    candidate_ticket_hash, 'issued', clock_timestamp() + make_interval(secs => ticket_ttl_seconds),
    binding_ttl_seconds
  ) returning * into issued;
  update atum.app_link_initiations entry
  set superseded_by_initiation_id = issued.id
  where (entry.user_id is not distinct from target_user_id and entry.principal is not distinct from target_principal) and entry.app_id = target_app_id
    and entry.state = 'superseded' and entry.superseded_by_initiation_id is null
    and entry.id <> issued.id;
  return pg_catalog.jsonb_build_object(
    'initiation_id', issued.id,
    'ticket_expires_at', issued.ticket_expires_at,
    'binding_ttl_seconds', binding_ttl_seconds
  );
end;
$$;
revoke all on function atum_private.issue_app_link_initiation_owned(uuid,uuid,uuid,text,text,integer,integer) from public,anon,authenticated,service_role;

create or replace function atum_private.issue_app_link_initiation(
  target_user_id uuid,
  target_app_id uuid,
  candidate_origin text,
  candidate_ticket_hash text,
  ticket_ttl_seconds integer default 120,
  binding_ttl_seconds integer default 1800
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.issue_app_link_initiation_owned(target_user_id,null::uuid,target_app_id,candidate_origin,candidate_ticket_hash,ticket_ttl_seconds,binding_ttl_seconds);
$$;

create function atum_private.bind_app_link_initiation_owned(
  candidate_ticket_hash text,candidate_provider_attempt_hash text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  initiation atum.app_link_initiations%rowtype;
  app_slug text;
  verdict record;
begin
  if candidate_ticket_hash is null or candidate_ticket_hash !~ '^[0-9a-f]{64}$' then return null; end if;
  select * into initiation from atum.app_link_initiations entry
  where entry.ticket_hash = candidate_ticket_hash for update;
  if initiation.id is null then return null; end if;
  -- Legacy v1 callers cannot bypass the provider-attempt requirement for a
  -- principal ticket. Both bind entrypoints share this single state transition.
  if initiation.principal is not null or candidate_provider_attempt_hash is not null then
    if candidate_provider_attempt_hash is null
      or candidate_provider_attempt_hash !~ '^[0-9a-f]{64}$'
      or initiation.provider_attempt_hash is distinct from candidate_provider_attempt_hash then
      return null;
    end if;
  end if;
  if atum_private.observe_app_link_initiation_expiry(initiation.id) is distinct from 'issued' then return null; end if;
  select app.slug into app_slug from atum.apps app
  where app.id = initiation.app_id and app.status = 'active';
  if app_slug is null then return null; end if;
  select * into verdict from atum.check_rate_limit('app-link-bind:' || app_slug, 300, 60);
  if not verdict.allowed then
    raise exception 'link_initiation_rate_limited' using errcode = 'P0001';
  end if;
  update atum.app_link_initiations entry
  set state = 'bound', ticket_hash = null, bound_at = clock_timestamp(),
      binding_expires_at = clock_timestamp() + make_interval(secs => initiation.binding_ttl_seconds)
  where entry.id = initiation.id and entry.state = 'issued'
  returning * into initiation;
  if initiation.id is null then return null; end if;
  return pg_catalog.jsonb_build_object(
    'initiation_id', initiation.id,
    'user_id', initiation.user_id,
    'principal', initiation.principal,
    'app_id', initiation.app_id,
    'app_slug', app_slug,
    'binding_expires_at', initiation.binding_expires_at
  );
end;
$$;
revoke all on function atum_private.bind_app_link_initiation_owned(text,text) from public,anon,authenticated,service_role;

create or replace function atum_private.bind_app_link_initiation(candidate_ticket_hash text)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.bind_app_link_initiation_owned(candidate_ticket_hash,null::text);
$$;
create or replace function atum_private.bind_app_link_initiation_v2(
  candidate_ticket_hash text,candidate_provider_attempt_hash text)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  if candidate_provider_attempt_hash is null or candidate_provider_attempt_hash !~ '^[0-9a-f]{64}$' then
    return null;
  end if;
  return atum_private.bind_app_link_initiation_owned(candidate_ticket_hash,candidate_provider_attempt_hash);
end; $$;

create function atum_private.app_link_state_owned(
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
  resolved record;
  active_link_count integer;
begin
  if num_nonnulls(target_user_id,target_principal) <> 1 or target_app_id is null then
    return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'invalid_target');
  end if;
  if not exists (select 1 from atum.apps app where app.id = target_app_id and app.status = 'active') then
    return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'app_inactive');
  end if;
  if target_principal is not null then
    begin
      perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
        where p.id=target_principal and p.kind='human' and p.state='active' for share of p,i nowait;
      if not found then return jsonb_build_object('state','unavailable','reason','principal_inactive'); end if;
    exception when lock_not_available then
      return jsonb_build_object('state','unavailable','reason','principal_busy');
    end;
  elsif not exists (
    select 1 from atum.account_memberships membership
    where membership.user_id=target_user_id and membership.status='active'
  ) then
    return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'membership_inactive');
  end if;
  select installation.id as installation_id,
         installation.link_epoch,
         installation.status as installation_status,
         subject.id as subject_id,
         subject.subject_token,
         subject.status as subject_status
  into resolved
  from atum.app_installations installation
  join atum.app_subjects subject
    on subject.id = installation.subject_id and subject.app_id = installation.app_id
  where installation.app_id = target_app_id
    and (installation.user_id is not distinct from target_user_id and installation.principal is not distinct from target_principal)
    and installation.status in ('active', 'revoked')
    and (subject.user_id is not distinct from target_user_id and subject.principal is not distinct from target_principal)
    and subject.status = 'active' and subject.is_primary;
  if resolved.installation_id is null then
    if exists (
      select 1 from atum.app_installations installation
      where installation.app_id = target_app_id and (installation.user_id is not distinct from target_user_id and installation.principal is not distinct from target_principal)
    ) or exists (
      select 1 from atum.app_subjects subject
      where subject.app_id = target_app_id and (subject.user_id is not distinct from target_user_id and subject.principal is not distinct from target_principal)
    ) then
      return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'identity_inconsistent');
    end if;
    return pg_catalog.jsonb_build_object('state', 'never_linked');
  end if;

  select count(*)::integer into active_link_count
  from atum.app_account_links link
  where link.installation_id = resolved.installation_id
    and link.authority_state = 'active';
  if active_link_count = 1 and resolved.installation_status = 'active'
     and resolved.link_epoch > 0 then
    return pg_catalog.jsonb_build_object(
      'state', 'linked',
      'pairwise_subject', resolved.subject_token,
      'installation_id', resolved.installation_id,
      'link_epoch', resolved.link_epoch
    );
  end if;
  if active_link_count > 1 then
    return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'multiple_active_links');
  end if;
  if resolved.link_epoch > 0 and exists (
    select 1 from atum.app_account_links link
    where link.installation_id = resolved.installation_id
      and link.authority_state = 'unlinked'
  ) then
    return pg_catalog.jsonb_build_object(
      'state', 'unlinked', 'link_epoch', resolved.link_epoch
    );
  end if;
  if active_link_count = 1 and resolved.link_epoch = 0 then
    return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'authority_not_claimed');
  end if;
  if resolved.link_epoch = 0 then
    return pg_catalog.jsonb_build_object('state', 'never_linked');
  end if;
  return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'identity_inconsistent');
end;
$$;
revoke all on function atum_private.app_link_state_owned(uuid,uuid,uuid) from public,anon,authenticated,service_role;

create or replace function atum_private.app_link_state(
  target_user_id uuid,
  target_app_id uuid
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.app_link_state_owned(target_user_id,null::uuid,target_app_id);
$$;

create function atum_private.app_connection_state_owned(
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
  begin
    select * into app from atum.apps entry where entry.id = target_app_id for share nowait;
  exception when lock_not_available then
    return jsonb_build_object('state','unavailable','reason','app_busy');
  end;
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
revoke all on function atum_private.app_connection_state_owned(uuid,uuid,uuid) from public,anon,authenticated,service_role;

create or replace function atum.app_connection_state(
  target_user_id uuid,
  target_app_id uuid
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.app_connection_state_owned(target_user_id,null::uuid,target_app_id);
$$;

create or replace function atum.matrix_app_connection_state(
  target_principal uuid,
  target_app_id uuid
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.app_connection_state_owned(null::uuid,target_principal,target_app_id);
$$;
revoke all on function atum.matrix_app_connection_state(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_app_connection_state(uuid,uuid) to service_role;

create function atum_private.unlink_app_account_owned(
  target_app_id uuid,
  target_user_id uuid,
  target_principal uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_link atum.app_account_links%rowtype;
  target_installation atum.app_installations%rowtype;
  target_subject atum.app_subjects%rowtype;
  replay_event atum.app_identity_events%rowtype;
  unlink_event_id uuid;
  transitioned_at timestamptz;
  wire_reason text;
  lifecycle_app_version_id uuid;
begin
  if target_app_id is null or num_nonnulls(target_user_id,target_principal) <> 1
     or reason_code is null or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 200 then
    raise exception 'invalid_unlink_reason' using errcode = '22023';
  end if;
  wire_reason := case
    when reason_code in ('member_disconnected', 'app_requested', 'operator',
      'membership_suspended', 'membership_retired') then reason_code
    when lower(reason_code) in ('user request', 'declined bridge') then 'member_disconnected'
    else 'operator'
  end;
  perform pg_catalog.pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app_id,target_user_id,target_principal));
  select * into replay_event from atum.app_identity_events event
  where event.app_id = target_app_id
    and event.idempotency_key = stable_idempotency_key;
  if replay_event.id is not null then
    if replay_event.event_type <> 'link_unlinked'
       or row(replay_event.user_id,replay_event.principal) is distinct from row(target_user_id,target_principal) then
      raise exception 'identity_event_idempotency_collision' using errcode = '23505';
    end if;
    return true;
  end if;

  select * into target_installation
  from atum.app_installations installation
  where installation.app_id = target_app_id
    and (installation.user_id is not distinct from target_user_id and installation.principal is not distinct from target_principal)
    and installation.status in ('active', 'revoked')
  for update;
  if target_installation.id is null then return true; end if;
  select * into target_subject from atum.app_subjects subject
  where subject.id = target_installation.subject_id
    and subject.app_id = target_app_id
    and (subject.user_id is not distinct from target_user_id and subject.principal is not distinct from target_principal);
  select * into target_link from atum.app_account_links link
  where link.installation_id = target_installation.id
    and link.authority_state in ('provisional', 'active')
  for update;
  if target_link.id is null then return true; end if;

  -- The provider obligation belongs to the version that established the link.
  -- App disablement must never block the authority transition or membership
  -- suspension during an incident.
  lifecycle_app_version_id := target_link.established_app_version_id;

  transitioned_at := clock_timestamp();
  update atum.app_account_links link
  set authority_state = 'unlinked', unlinked_at = transitioned_at
  where link.id = target_link.id;
  unlink_event_id := atum.record_app_identity_event(
    target_app_id, coalesce(lifecycle_app_version_id, target_link.established_app_version_id), target_user_id,
    target_installation.id, target_installation.subject_id, target_link.id,
    'link_unlinked', stable_idempotency_key,
    pg_catalog.jsonb_build_object('reason', trim(reason_code))
  );

  -- Provisional bridge state was never provider-authoritative and has no
  -- approved version to notify. Active links always emit the v2 transition.
  if target_link.authority_state = 'active' then
    insert into atum.app_claim_lifecycle_outbox (
      claim_id, identity_event_id, app_id, app_version_id,
      event_type, payload, occurred_at
    ) values (
      null, unlink_event_id, target_app_id, lifecycle_app_version_id,
      'link.unlinked',
      pg_catalog.jsonb_build_object(
        'installation_id', target_installation.id,
        'pairwise_subject', target_subject.subject_token,
        'external_account_ref_hash', target_link.external_account_ref,
        'assertions_revoked_at', to_char(
          date_trunc('milliseconds', transitioned_at) at time zone 'UTC',
          'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'
        ),
        'reason', wire_reason,
        'data_disposition', 'app_retains'
      ),
      transitioned_at
    );
  end if;

  update atum.app_match_candidates candidate
  set status = 'matched', link_id = null, linked_at = null,
      matched_at = coalesce(candidate.matched_at, transitioned_at)
  from atum.account_memberships membership
  where membership.id = candidate.membership_id
    and membership.user_id=target_user_id
    and candidate.app_id = target_app_id
    and candidate.status = 'linked'
    and candidate.link_id = target_link.id;
  return true;
end;
$$;
revoke all on function atum_private.unlink_app_account_owned(uuid,uuid,uuid,text,text) from public,anon,authenticated,service_role;

create or replace function atum.unlink_app_account(
  target_app_id uuid,
  target_user_id uuid,
  reason_code text,
  stable_idempotency_key text
)
returns boolean language sql security definer set search_path='' as $$
  select atum_private.unlink_app_account_owned(target_app_id,target_user_id,null::uuid,reason_code,stable_idempotency_key);
$$;

create function atum_private.member_disconnect_app_account_owned(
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
    perform atum_private.require_app_owner(null,target_principal);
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
revoke all on function atum_private.member_disconnect_app_account_owned(uuid,uuid,uuid) from public,anon,authenticated,service_role;

create or replace function atum.member_disconnect_app_account(
  target_user_id uuid,
  target_app_id uuid
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.member_disconnect_app_account_owned(target_user_id,null::uuid,target_app_id);
$$;

create or replace function atum.matrix_member_disconnect_app_account(
  target_principal uuid,
  target_app_id uuid
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.member_disconnect_app_account_owned(null::uuid,target_principal,target_app_id);
$$;
revoke all on function atum.matrix_member_disconnect_app_account(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.matrix_member_disconnect_app_account(uuid,uuid) to service_role;

create function atum_private.issue_app_launch_code_owned(
  target_user_id uuid,
  target_principal uuid,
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
  if num_nonnulls(target_user_id,target_principal) <> 1 or target_app_id is null
     or target_route_id is null or target_route_id !~ '^[a-z][a-z0-9_-]{0,63}$'
     or target_desktop_generation is null or target_desktop_generation not between 0 and 2147483647
     or candidate_code_hash is null or candidate_code_hash !~ '^[0-9a-f]{64}$'
     or not atum_private.app_launch_origin_valid(target_issuer)
     or not atum_private.app_launch_origin_valid(target_audience) then
    raise exception 'app_launch_invalid_request' using errcode = '22023';
  end if;

  perform atum_private.require_app_owner(target_user_id,target_principal);

  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',target_app_id,target_user_id,target_principal));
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
    where member.app_id = target_app_id and (target_principal is null and member.user_id=target_user_id)
  ) then
    raise exception 'app_launch_not_in_cohort' using errcode = '42501';
  end if;
  if app.launch_policy = 'disabled' then
    raise exception 'app_launch_app_unavailable' using errcode = '55000';
  end if;
  if app.launch_policy not in ('linked_only', 'active_member') then
    raise exception 'app_launch_policy_unsupported' using errcode = '55000';
  end if;

  perform pg_advisory_xact_lock(atum_private.app_owner_lock_key('launch',target_app_id,target_user_id,target_principal));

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

  link := atum_private.app_link_state_owned(target_user_id,target_principal,target_app_id);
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
        and (installation.user_id is not distinct from target_user_id and installation.principal is not distinct from target_principal)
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
    if target_principal is not null or app.launch_policy <> 'active_member' then
      raise exception 'app_launch_not_linked' using errcode = '42501';
    end if;
    -- A revoked installation is never reactivated by a launch: reconnect is
    -- an explicit action. The resolver would reactivate it, so refuse first.
    if exists (
      select 1 from atum.app_installations installation
      where installation.app_id = target_app_id
        and (installation.user_id is not distinct from target_user_id and installation.principal is not distinct from target_principal)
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
        and (installation.user_id is not distinct from target_user_id and installation.principal is not distinct from target_principal)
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
    id, app_id, app_version_id, user_id, principal, installation_id, pairwise_subject,
    link_state, link_epoch, route_id, code_hash, desktop_generation,
    signing_key_id, payload_utf8, state, issued_at, expires_at
  ) values (
    launch_id, target_app_id, (declaration ->> 'app_version_id')::uuid, target_user_id, target_principal,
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
revoke all on function atum_private.issue_app_launch_code_owned(uuid,uuid,uuid,text,integer,text,text,text) from public,anon,authenticated,service_role;

create or replace function atum.issue_app_launch_code(
  target_user_id uuid,
  target_app_id uuid,
  target_route_id text,
  target_desktop_generation integer,
  candidate_code_hash text,
  target_issuer text,
  target_audience text
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.issue_app_launch_code_owned(target_user_id,null::uuid,target_app_id,target_route_id,target_desktop_generation,candidate_code_hash,target_issuer,target_audience);
$$;

create or replace function atum.matrix_issue_app_launch_code(
  target_principal uuid,
  target_app_id uuid,
  target_route_id text,
  target_desktop_generation integer,
  candidate_code_hash text,
  target_issuer text,
  target_audience text
)
returns jsonb language sql security definer set search_path='' as $$
  select atum_private.issue_app_launch_code_owned(null::uuid,target_principal,target_app_id,target_route_id,target_desktop_generation,candidate_code_hash,target_issuer,target_audience);
$$;
revoke all on function atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text) from public,anon,authenticated;
grant execute on function atum.matrix_issue_app_launch_code(uuid,uuid,text,integer,text,text,text) to service_role;

create or replace function atum_private.guard_connected_app_launch()
returns trigger language plpgsql security definer set search_path = '' as $$
declare connection jsonb;
begin
  connection := atum_private.app_connection_state_owned(new.user_id,new.principal,new.app_id);
  if (new.principal is not null or exists (select 1 from atum.apps app where app.id = new.app_id and app.connection_required)) and (
    connection ->> 'state' is distinct from 'linked'
    or connection ->> 'readiness' is distinct from 'ready'
    or connection ->> 'available' is distinct from 'true'
    or connection ->> 'installation_id' is distinct from new.installation_id::text
    or connection ->> 'link_epoch' is distinct from new.link_epoch::text
  ) then raise exception 'app_launch_not_linked' using errcode = '42501'; end if;
  return new;
end; $$;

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

create or replace function atum.app_launch_session_authorized(target_app_id uuid,target_launch_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare code atum.app_launch_codes%rowtype; connection jsonb; app atum.apps%rowtype;
begin
  select * into code from atum.app_launch_codes where id=target_launch_id and app_id=target_app_id;
  if not found or code.state<>'redeemed' then return false; end if;
  connection:=atum_private.app_connection_state_owned(code.user_id,code.principal,code.app_id);
  select * into app from atum.apps where id=code.app_id;
  if connection->>'available' is distinct from 'true' or app.launch_policy='disabled'
    or app.active_version_id is distinct from code.app_version_id
    or not exists(select 1 from atum.app_launch_eligible_apps eligibility where eligibility.app_id=app.id
      and (not eligibility.cohort_gated or exists(select 1 from atum.app_launch_cohort_members member
        where member.app_id=app.id and code.principal is null and member.user_id=code.user_id)))
    or not exists(select 1 from atum.app_launch_endpoints endpoint where endpoint.app_id=app.id
      and endpoint.app_version_id=code.app_version_id and endpoint.enabled and code.route_id=any(endpoint.session_route_ids))
    then return false; end if;
  if code.link_state='shadow' then
    return not app.connection_required and app.launch_policy='active_member' and connection->>'state'='never_linked';
  end if;
  return connection->>'state'='linked'
    and connection->>'installation_id'=code.installation_id::text
    and connection->>'link_epoch'=code.link_epoch::text
    and ((code.principal is null and not app.connection_required) or connection->>'readiness'='ready');
end; $$;

create function atum_private.issue_app_link_initiation_v2_owned(
  target_user_id uuid,
  target_principal uuid,
  target_app_id uuid,
  candidate_origin text,
  candidate_ticket_hash text,
  candidate_provider_attempt_hash text,
  ticket_ttl_seconds integer default 120,
  binding_ttl_seconds integer default 1800
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  issued jsonb;
  target_initiation_id uuid;
begin
  if candidate_provider_attempt_hash is null
     or candidate_provider_attempt_hash !~ '^[0-9a-f]{64}$'
     or candidate_provider_attempt_hash = candidate_ticket_hash then
    raise exception 'link_initiation_invalid_request' using errcode = '22023';
  end if;
  issued := atum_private.issue_app_link_initiation_owned(
    target_user_id, target_principal, target_app_id, candidate_origin, candidate_ticket_hash,
    ticket_ttl_seconds, binding_ttl_seconds
  );
  target_initiation_id := (issued ->> 'initiation_id')::uuid;
  update atum.app_link_initiations entry
  set provider_attempt_hash = candidate_provider_attempt_hash
  where entry.id = target_initiation_id and entry.state = 'issued';
  if not found then
    raise exception 'link_initiation_issue_failed' using errcode = '55000';
  end if;
  return issued;
end;
$$;
revoke all on function atum_private.issue_app_link_initiation_v2_owned(uuid,uuid,uuid,text,text,text,integer,integer) from public,anon,authenticated,service_role;

create or replace function atum_private.issue_app_link_initiation_v2(
  target_user_id uuid, target_app_id uuid, candidate_origin text,
  candidate_ticket_hash text, candidate_provider_attempt_hash text,
  ticket_ttl_seconds integer default 120, binding_ttl_seconds integer default 1800
) returns jsonb language sql security definer set search_path='' as $$
  select atum_private.issue_app_link_initiation_v2_owned(target_user_id,null,target_app_id,
    candidate_origin,candidate_ticket_hash,candidate_provider_attempt_hash,ticket_ttl_seconds,binding_ttl_seconds);
$$;

create or replace function atum.matrix_issue_app_link_initiation_v2(
  target_principal uuid, target_app_id uuid, candidate_origin text,
  candidate_ticket_hash text, candidate_provider_attempt_hash text,
  ticket_ttl_seconds integer default 120, binding_ttl_seconds integer default 1800
) returns jsonb language sql security definer set search_path='' as $$
  select atum_private.issue_app_link_initiation_v2_owned(null,target_principal,target_app_id,
    candidate_origin,candidate_ticket_hash,candidate_provider_attempt_hash,ticket_ttl_seconds,binding_ttl_seconds);
$$;
revoke all on function atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer) from public,anon,authenticated;
grant execute on function atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer) to service_role;

do $$
begin
  if exists (select 1 from pg_constraint where conrelid='atum.app_claims'::regclass and conname='app_claims_check1')
    or not exists (select 1 from pg_constraint where conrelid='atum.app_claims'::regclass
      and conname='app_claims_owner_state' and convalidated
      and pg_get_constraintdef(oid) like '%num_nonnulls(redeemed_user_id, principal)%') then
    raise exception 'matrix_app_claim_owner_constraint_missing';
  end if;
end; $$;

commit;
