-- Public-production link lifecycle authority. This forward delta preserves the
-- existing transactional queue while extending it from claim-only v1 delivery
-- to the frozen atum.app-lifecycle/2 claim/unlink state machine.

alter table atum.app_installations
  add column link_epoch integer not null default 0
    check (link_epoch between 0 and 2147483647);

-- Existing rows predate epochs. Only a link with the 0053 provider-claim
-- evidence chain is public link authority. Founder/operator links therefore
-- stay at epoch zero; a historical redeemed claim starts at epoch one (or two
-- when its link is already terminal) so its first successor stays monotonic.
with claim_authorized_links as (
  select link.*
  from atum.app_account_links link
  where exists (
    select 1
    from atum.app_claims claim
    join atum.app_identity_events identity_event
      on identity_event.link_id = claim.link_id
     and identity_event.app_id = claim.app_id
     and identity_event.idempotency_key = 'claim:' || claim.id::text
    where claim.link_id = link.id
      and claim.app_id = link.app_id
      and claim.status = 'redeemed'
  )
), historical_epochs as (
  select link.installation_id,
         sum(case
           when link.authority_state = 'unlinked' then 2
           when link.authority_state in ('active', 'merged', 'deleted')
             and link.linked_at is not null then 1
           else 0
         end)::integer as epoch
  from claim_authorized_links link
  group by link.installation_id
)
update atum.app_installations installation
set link_epoch = historical_epochs.epoch
from historical_epochs
where historical_epochs.installation_id = installation.id;

-- Generalize the existing queue in place. Its historical name remains an
-- internal compatibility detail; creating a second queue would split retry,
-- receipt, signer, and dead-letter authority.
alter table atum.app_claim_lifecycle_outbox
  alter column claim_id drop not null,
  add column wire_profile text not null default 'atum.app-lifecycle/1',
  add column identity_event_id uuid,
  add column installation_id uuid,
  add column link_epoch integer;

alter table atum.app_claim_lifecycle_outbox
  drop constraint app_claim_lifecycle_outbox_event_type_check,
  drop constraint app_claim_lifecycle_outbox_claim_id_event_type_key;

alter table atum.app_claim_lifecycle_outbox
  add constraint app_lifecycle_outbox_event_type_check
    check (event_type in ('claim.redeemed', 'link.unlinked')),
  add constraint app_lifecycle_outbox_wire_profile_check
    check (wire_profile in ('atum.app-lifecycle/1', 'atum.app-lifecycle/2')),
  add constraint app_lifecycle_outbox_identity_event_fk
    foreign key (identity_event_id) references atum.app_identity_events (id) on delete restrict,
  add constraint app_lifecycle_outbox_installation_fk
    foreign key (installation_id, app_id)
    references atum.app_installations (id, app_id) on delete restrict,
  add constraint app_lifecycle_outbox_link_epoch_check
    check (link_epoch between 1 and 2147483647),
  add constraint app_lifecycle_outbox_source_shape check (
    (wire_profile = 'atum.app-lifecycle/1' and event_type = 'claim.redeemed' and claim_id is not null)
    or (wire_profile = 'atum.app-lifecycle/2' and identity_event_id is not null
      and installation_id is not null and link_epoch is not null
      and ((event_type = 'claim.redeemed' and claim_id is not null)
        or (event_type = 'link.unlinked' and claim_id is null)))
  ) not valid;

alter table atum.app_claim_lifecycle_outbox
  validate constraint app_lifecycle_outbox_source_shape;

alter table atum.app_claim_lifecycle_outbox
  add constraint app_claim_lifecycle_outbox_claim_id_event_type_key
  unique (claim_id, event_type);
create unique index app_lifecycle_outbox_identity_event_key
  on atum.app_claim_lifecycle_outbox (identity_event_id);
create unique index app_lifecycle_outbox_installation_epoch_key
  on atum.app_claim_lifecycle_outbox (installation_id, link_epoch);

alter table atum.app_lifecycle_endpoints
  add column accepted_profiles text[] not null
    default array['atum.app-lifecycle/1']::text[]
    check (accepted_profiles <@ array['atum.app-lifecycle/1','atum.app-lifecycle/2']::text[]
      and cardinality(accepted_profiles) between 1 and 2
      and (cardinality(accepted_profiles) = 1
        or accepted_profiles[1] <> accepted_profiles[2]));

create function atum_private.mint_app_link_epoch(target_installation_id uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  minted integer;
begin
  update atum.app_installations installation
  set link_epoch = installation.link_epoch + 1
  where installation.id = target_installation_id
    and installation.link_epoch < 2147483647
  returning installation.link_epoch into minted;
  if minted is null then
    raise exception 'app_link_epoch_unavailable' using errcode = '55000';
  end if;
  return minted;
end;
$$;

-- The queue insert is the atomic boundary shared by claim redemption and
-- unlink. It stamps the transition only after the identity event exists and
-- rolls the epoch back automatically if the enclosing transaction fails.
create function atum_private.stamp_app_lifecycle_transition()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  claim atum.app_claims%rowtype;
  identity_event atum.app_identity_events%rowtype;
  installation atum.app_installations%rowtype;
  subject_token text;
  minted integer;
begin
  if new.event_type = 'claim.redeemed' then
    select * into claim from atum.app_claims candidate
    where candidate.id = new.claim_id and candidate.app_id = new.app_id;
    if claim.id is null or claim.status <> 'redeemed'
       or claim.app_version_id <> new.app_version_id
       or claim.installation_id is null or claim.link_id is null then
      raise exception 'invalid_app_lifecycle_claim_transition' using errcode = '22023';
    end if;
    select * into identity_event from atum.app_identity_events candidate
    where candidate.app_id = new.app_id
      and candidate.link_id = claim.link_id
      and candidate.idempotency_key = 'claim:' || claim.id::text;
    new.identity_event_id := identity_event.id;
    new.installation_id := claim.installation_id;
  elsif new.event_type = 'link.unlinked' then
    if new.claim_id is not null or new.identity_event_id is null then
      raise exception 'invalid_app_lifecycle_unlink_transition' using errcode = '22023';
    end if;
    select * into identity_event from atum.app_identity_events candidate
    where candidate.id = new.identity_event_id
      and candidate.app_id = new.app_id
      and candidate.app_version_id = new.app_version_id
      and candidate.event_type = 'link_unlinked';
    new.installation_id := identity_event.installation_id;
  else
    raise exception 'invalid_app_lifecycle_operation' using errcode = '22023';
  end if;

  if identity_event.id is null or new.installation_id is null then
    raise exception 'invalid_app_lifecycle_identity_event' using errcode = '22023';
  end if;
  -- A replay must not consume an epoch before INSERT conflict arbitration.
  if exists (
    select 1 from atum.app_claim_lifecycle_outbox existing
    where existing.identity_event_id = identity_event.id
  ) then
    return null;
  end if;
  select * into installation from atum.app_installations candidate
  where candidate.id = new.installation_id
    and candidate.app_id = new.app_id
    and candidate.subject_id = identity_event.subject_id
  for update;
  select subject.subject_token into subject_token
  from atum.app_subjects subject
  where subject.id = identity_event.subject_id and subject.app_id = new.app_id;
  if installation.id is null or subject_token is null
     or new.payload ->> 'installation_id' is distinct from installation.id::text
     or new.payload ->> 'pairwise_subject' is distinct from subject_token
     or coalesce(new.payload ->> 'external_account_ref_hash', '') !~ '^[A-Za-z0-9_-]{43}$' then
    raise exception 'invalid_app_lifecycle_identity_binding' using errcode = '22023';
  end if;

  minted := atum_private.mint_app_link_epoch(installation.id);
  new.wire_profile := 'atum.app-lifecycle/2';
  new.link_epoch := minted;
  new.payload := new.payload || pg_catalog.jsonb_build_object('link_epoch', minted);
  return new;
end;
$$;

create trigger app_lifecycle_outbox_stamp_transition
  before insert on atum.app_claim_lifecycle_outbox
  for each row execute function atum_private.stamp_app_lifecycle_transition();

-- Forward-replace unlink so link state, successor epoch, identity audit,
-- provider notification, and candidate recovery commit together.
create or replace function atum.unlink_app_account(
  target_app_id uuid,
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
  target_link atum.app_account_links%rowtype;
  target_installation atum.app_installations%rowtype;
  target_subject atum.app_subjects%rowtype;
  replay_event atum.app_identity_events%rowtype;
  unlink_event_id uuid;
  transitioned_at timestamptz;
  wire_reason text;
  lifecycle_app_version_id uuid;
begin
  if target_app_id is null or target_user_id is null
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
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.identity:' || target_app_id::text || ':' || target_user_id::text, 0
  ));
  select * into replay_event from atum.app_identity_events event
  where event.app_id = target_app_id
    and event.idempotency_key = stable_idempotency_key;
  if replay_event.id is not null then
    if replay_event.event_type <> 'link_unlinked'
       or replay_event.user_id <> target_user_id then
      raise exception 'identity_event_idempotency_collision' using errcode = '23505';
    end if;
    return true;
  end if;

  select * into target_installation
  from atum.app_installations installation
  where installation.app_id = target_app_id
    and installation.user_id = target_user_id
    and installation.status in ('active', 'revoked')
  for update;
  if target_installation.id is null then return true; end if;
  select * into target_subject from atum.app_subjects subject
  where subject.id = target_installation.subject_id
    and subject.app_id = target_app_id
    and subject.user_id = target_user_id;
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
    and membership.user_id = target_user_id
    and candidate.app_id = target_app_id
    and candidate.status = 'linked'
    and candidate.link_id = target_link.id;
  return true;
end;
$$;

-- Membership lifecycle operations carry structured provider-facing reasons.
-- They keep the original free-text reason only on the membership audit row.
create or replace function atum_private.suspend_account_membership(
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
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.account-membership:' || target_user_id::text, 0
  ));
  select * into membership from atum.account_memberships candidate
  where candidate.user_id = target_user_id for update;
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
      identity_app.app_id, target_user_id, 'membership_suspended',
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
  identity_app record;
begin
  if target_user_id is null or reason_code is null
     or char_length(trim(reason_code)) not between 1 and 500
     or stable_idempotency_key is null
     or char_length(stable_idempotency_key) not between 1 and 100 then
    raise exception 'invalid_account_membership_retirement' using errcode = '22023';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'atum.account-membership:' || target_user_id::text, 0
  ));
  select * into membership from atum.account_memberships candidate
  where candidate.user_id = target_user_id for update;
  if membership.id is null then return false; end if;
  if membership.status = 'deleted' then return true; end if;

  for identity_app in
    select distinct installation.app_id
    from atum.app_installations installation
    where installation.user_id = target_user_id
      and installation.status in ('active', 'revoked')
    order by installation.app_id
  loop
    perform atum.unlink_app_account(
      identity_app.app_id, target_user_id, 'membership_retired',
      stable_idempotency_key || ':unlink:' || identity_app.app_id::text
    );
  end loop;
  perform atum.delete_all_app_identities(
    target_user_id, reason_code, stable_idempotency_key || ':identities'
  );
  update atum.app_match_candidates candidate
  set status = 'retired', retired_at = clock_timestamp()
  where candidate.membership_id = membership.id and candidate.status <> 'retired';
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

-- A service-only state projection distinguishes ordinary absence from a
-- deliberate unlink and from corrupt/inconsistent identity state.
create function atum_private.app_link_state(
  target_user_id uuid,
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
  if target_user_id is null or target_app_id is null then
    return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'invalid_target');
  end if;
  if not exists (select 1 from atum.apps app where app.id = target_app_id and app.status = 'active') then
    return pg_catalog.jsonb_build_object('state', 'unavailable', 'reason', 'app_inactive');
  end if;
  if not exists (
    select 1 from atum.account_memberships membership
    where membership.user_id = target_user_id and membership.status = 'active'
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
    and installation.user_id = target_user_id
    and installation.status in ('active', 'revoked')
    and subject.user_id = target_user_id
    and subject.status = 'active' and subject.is_primary;
  if resolved.installation_id is null then
    if exists (
      select 1 from atum.app_installations installation
      where installation.app_id = target_app_id and installation.user_id = target_user_id
    ) or exists (
      select 1 from atum.app_subjects subject
      where subject.app_id = target_app_id and subject.user_id = target_user_id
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

create function atum.app_link_state(target_user_id uuid, target_app_id uuid)
returns jsonb
language sql
security invoker
set search_path = ''
as $$ select atum_private.app_link_state(target_user_id, target_app_id); $$;

-- Preserve the old resolver entrypoint for callers that only understand a
-- settled link. New callers use app_link_state and branch on all four states.
create or replace function atum_private.linked_app_subject(
  target_user_id uuid,
  target_app_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  state jsonb;
begin
  state := atum_private.app_link_state(target_user_id, target_app_id);
  if state ->> 'state' <> 'linked' then return null; end if;
  return pg_catalog.jsonb_build_object(
    'subject_id', state ->> 'pairwise_subject',
    'installation_id', state ->> 'installation_id'
  );
end;
$$;

-- Prepare exact v2 bytes for either operation. Delivered historical v1 rows
-- are never selected and retain their original signed payload unchanged.
create or replace function atum.prepare_next_app_lifecycle_envelope(target_key_id text)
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
  event_profile text;
  event_data jsonb;
begin
  if not exists (
    select 1 from atum.app_lifecycle_signing_keys key_entry
    where key_entry.key_id = target_key_id and key_entry.state = 'signing'
  ) then
    raise exception 'unknown_app_lifecycle_signing_key' using errcode = '22023';
  end if;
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
   and outbox.wire_profile = any(endpoint.accepted_profiles)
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

  if selected.payload ->> 'installation_id' is null
     or coalesce(selected.payload ->> 'pairwise_subject', '') !~ '^ps_[A-Za-z0-9_-]{43}$'
     or coalesce(selected.payload ->> 'external_account_ref_hash', '') !~ '^[A-Za-z0-9_-]{43}$'
     or (selected.wire_profile = 'atum.app-lifecycle/2'
       and (selected.payload ->> 'link_epoch')::integer <> selected.link_epoch) then
    raise exception 'invalid_app_lifecycle_outbox_payload' using errcode = '22023';
  end if;
  if selected.event_type = 'claim.redeemed' then
    if selected.payload ->> 'claim_id' is null then
      raise exception 'invalid_app_lifecycle_outbox_payload' using errcode = '22023';
    end if;
    event_profile := 'atum.claims/1';
    if selected.wire_profile = 'atum.app-lifecycle/1' then
      event_data := pg_catalog.jsonb_build_object(
        'claim_id', selected.payload ->> 'claim_id',
        'external_account_ref_hash', selected.payload ->> 'external_account_ref_hash',
        'installation_id', selected.payload ->> 'installation_id',
        'pairwise_subject', selected.payload ->> 'pairwise_subject'
      );
    else
      event_data := pg_catalog.jsonb_build_object(
        'claim_id', selected.payload ->> 'claim_id',
        'external_account_ref_hash', selected.payload ->> 'external_account_ref_hash',
        'installation_id', selected.payload ->> 'installation_id',
        'link_epoch', selected.link_epoch,
        'pairwise_subject', selected.payload ->> 'pairwise_subject'
      );
    end if;
  elsif selected.event_type = 'link.unlinked' then
    if coalesce(selected.payload ->> 'reason', '') not in (
         'member_disconnected', 'app_requested', 'operator',
         'membership_suspended', 'membership_retired'
       )
       or selected.payload ->> 'data_disposition' is distinct from 'app_retains'
       or selected.payload ->> 'assertions_revoked_at' is null then
      raise exception 'invalid_app_lifecycle_outbox_payload' using errcode = '22023';
    end if;
    event_profile := 'atum.link/1';
    event_data := pg_catalog.jsonb_build_object(
      'assertions_revoked_at', selected.payload ->> 'assertions_revoked_at',
      'data_disposition', 'app_retains',
      'external_account_ref_hash', selected.payload ->> 'external_account_ref_hash',
      'installation_id', selected.payload ->> 'installation_id',
      'link_epoch', selected.link_epoch,
      'pairwise_subject', selected.payload ->> 'pairwise_subject',
      'reason', selected.payload ->> 'reason'
    );
  else
    raise exception 'invalid_app_lifecycle_operation' using errcode = '22023';
  end if;

  prepared_at := date_trunc('milliseconds', clock_timestamp());
  prepared_expires_at := prepared_at + interval '5 minutes';
  canonical := pg_catalog.jsonb_build_object(
    'profile', selected.wire_profile,
    'issuer', selected.issuer,
    'audience', selected.audience,
    'purpose', 'app_lifecycle',
    'operation', selected.event_type,
    'app_id', selected.app_id,
    'app_version_id', selected.app_version_id,
    'protocol_version', 0,
    'key_id', target_key_id,
    'issued_at', to_char(prepared_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'expires_at', to_char(prepared_expires_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'event', pg_catalog.jsonb_build_object(
      'profile', event_profile,
      'event_id', selected.event_id,
      'type', selected.event_type,
      'occurred_at', to_char(date_trunc('milliseconds', selected.occurred_at) at time zone 'UTC',
        'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
      'app_id', selected.app_id,
      'app_version_id', selected.app_version_id,
      'data', event_data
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
    'profile', selected.wire_profile,
    'payload_utf8', canonical
  );
end;
$$;

-- Discovery never authorizes a durable provider link. A provider-issued claim
-- is the sole public-production authority for creating that link.
create or replace function atum_private.complete_app_match_link(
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
begin
  raise exception 'app_match_link_requires_claim' using errcode = '42501';
end;
$$;

-- Profile enablement is an explicit operator action. New endpoints remain v1
-- by default, and this RPC is the only supported way to opt a reviewed
-- receiver into v2 without granting table mutation authority.
create function atum.configure_app_lifecycle_profiles(
  target_app_version_id uuid,
  target_profiles text[]
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if target_app_version_id is null or target_profiles is null
     or cardinality(target_profiles) not between 1 and 2
     or not target_profiles <@ array['atum.app-lifecycle/1','atum.app-lifecycle/2']::text[]
     or (cardinality(target_profiles) = 2 and target_profiles[1] = target_profiles[2]) then
    raise exception 'invalid_app_lifecycle_profiles' using errcode = '22023';
  end if;
  update atum.app_lifecycle_endpoints endpoint
  set accepted_profiles = target_profiles
  where endpoint.app_version_id = target_app_version_id;
  if not found then
    raise exception 'app_lifecycle_endpoint_not_found' using errcode = '22023';
  end if;
  return true;
end;
$$;

create function atum.app_lifecycle_unroutable_backlog()
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select pg_catalog.jsonb_build_object(
    'count', count(*)::integer,
    'oldest_occurred_at', min(outbox.occurred_at)
  )
  from atum.app_claim_lifecycle_outbox outbox
  where outbox.delivered_at is null and outbox.dead_lettered_at is null
    and (
      not exists (
        select 1 from atum.app_lifecycle_endpoints endpoint
        where endpoint.app_version_id = outbox.app_version_id
          and endpoint.enabled
          and outbox.wire_profile = any(endpoint.accepted_profiles)
      )
      or not exists (
        select 1
        from atum.apps app
        join atum.app_versions version_entry
          on version_entry.id = outbox.app_version_id
         and version_entry.app_id = outbox.app_id
        where app.id = outbox.app_id
          and app.status = 'active'
          and version_entry.status = 'approved'
          and version_entry.conformance_status = 'passed'
      )
    );
$$;

-- A malformed server-authored payload must not poison the signer queue.
create function atum.quarantine_app_lifecycle_envelope(
  target_outbox_id uuid,
  target_key_id text,
  error_code text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  selected atum.app_claim_lifecycle_outbox%rowtype;
begin
  if error_code <> 'payload_schema_invalid' then
    raise exception 'invalid_lifecycle_quarantine_reason' using errcode = '22023';
  end if;
  select * into selected from atum.app_claim_lifecycle_outbox outbox
  where outbox.id = target_outbox_id for update;
  if selected.id is null or selected.delivered_at is not null then
    raise exception 'app_lifecycle_envelope_not_quarantinable' using errcode = '22023';
  end if;
  if selected.dead_lettered_at is not null then return true; end if;
  if selected.signing_key_id is distinct from target_key_id then
    raise exception 'app_lifecycle_payload_mismatch' using errcode = '22023';
  end if;
  insert into atum.app_lifecycle_dead_letters (
    outbox_id, event_id, app_id, attempts, error_code
  ) values (
    selected.id, selected.event_id, selected.app_id,
    greatest(selected.attempts, 1), error_code
  ) on conflict (outbox_id) do nothing;
  update atum.app_claim_lifecycle_outbox outbox
  set dead_lettered_at = clock_timestamp(), last_error_code = error_code,
      signing_key_id = null, payload_utf8 = null, issued_at = null,
      expires_at = null, signature = null, lease_token = null, lease_expires_at = null
  where outbox.id = selected.id;
  return true;
end;
$$;

create function atum.requeue_app_lifecycle_envelope(target_outbox_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  selected atum.app_claim_lifecycle_outbox%rowtype;
begin
  select * into selected from atum.app_claim_lifecycle_outbox outbox
  where outbox.id = target_outbox_id for update;
  if selected.id is null or selected.delivered_at is not null
     or selected.dead_lettered_at is null
     or selected.last_error_code <> 'payload_schema_invalid' then
    raise exception 'app_lifecycle_envelope_not_requeueable' using errcode = '22023';
  end if;
  delete from atum.app_lifecycle_dead_letters dead_letter
  where dead_letter.outbox_id = selected.id;
  update atum.app_claim_lifecycle_outbox outbox
  set dead_lettered_at = null, last_error_code = null,
      attempts = 0, next_attempt_at = clock_timestamp()
  where outbox.id = selected.id;
  return true;
end;
$$;

-- Keep the proven leasing implementation and project the row-frozen profile
-- into its wire instead of the historical v1 literal.
alter function atum.claim_app_lifecycle_delivery(integer)
  rename to claim_app_lifecycle_delivery_v1;
revoke all on function atum.claim_app_lifecycle_delivery_v1(integer)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;

create function atum.claim_app_lifecycle_delivery(lease_seconds integer default 60)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  leased jsonb;
  stored_profile text;
begin
  leased := atum.claim_app_lifecycle_delivery_v1(lease_seconds);
  if leased is null then return null; end if;
  select outbox.wire_profile into stored_profile
  from atum.app_claim_lifecycle_outbox outbox
  where outbox.id = (leased ->> 'outbox_id')::uuid;
  if stored_profile is null then
    raise exception 'app_lifecycle_delivery_profile_missing' using errcode = '55000';
  end if;
  return pg_catalog.jsonb_set(
    leased, '{wire,profile}', pg_catalog.to_jsonb(stored_profile), false
  );
end;
$$;

revoke all on function atum_private.mint_app_link_epoch(uuid)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum_private.stamp_app_lifecycle_transition()
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum_private.app_link_state(uuid,uuid)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum.app_link_state(uuid,uuid)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
grant execute on function atum_private.app_link_state(uuid,uuid) to service_role;
grant execute on function atum.app_link_state(uuid,uuid) to service_role;
revoke all on function atum_private.complete_app_match_link(uuid,uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.complete_app_match_link(uuid,uuid,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum_private.establish_active_app_account_link(uuid,uuid,uuid,text,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.establish_active_app_account_link(uuid,uuid,uuid,text,uuid,text,text)
  from public, anon, authenticated, service_role;
revoke all on function atum.configure_app_lifecycle_profiles(uuid,text[])
  from public, anon, authenticated, service_role;
grant execute on function atum.configure_app_lifecycle_profiles(uuid,text[]) to service_role;
revoke all on function atum.app_lifecycle_unroutable_backlog()
  from public, anon, authenticated, service_role;
grant execute on function atum.app_lifecycle_unroutable_backlog() to service_role;
revoke all on function atum.quarantine_app_lifecycle_envelope(uuid,text,text)
  from public, anon, authenticated, service_role;
grant execute on function atum.quarantine_app_lifecycle_envelope(uuid,text,text)
  to atum_lifecycle_signing_authority;
revoke all on function atum.requeue_app_lifecycle_envelope(uuid)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
grant execute on function atum.requeue_app_lifecycle_envelope(uuid) to service_role;
revoke all on function atum.claim_app_lifecycle_delivery_v1(integer)
  from public, anon, authenticated, service_role, atum_lifecycle_signing_authority;
revoke all on function atum.claim_app_lifecycle_delivery(integer)
  from public, anon, authenticated, atum_lifecycle_signing_authority;
grant execute on function atum.claim_app_lifecycle_delivery(integer) to service_role;

-- A forward migration must never mint lifecycle work by itself.
do $$
begin
  if exists (
    select 1 from atum.app_claim_lifecycle_outbox outbox
    where outbox.event_type = 'link.unlinked'
  ) then
    raise exception 'app_link_lifecycle_migration_fabricated_unlink';
  end if;
end;
$$;
