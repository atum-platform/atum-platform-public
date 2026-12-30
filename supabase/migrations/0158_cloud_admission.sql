-- Cloud admission, trial funding and wallet consent (G8-27, CM).
--
-- This is deliberately a narrow extension of the existing Proton ledger.  A trial
-- grant has its own available/held accounts; it is never an ordinary promo balance
-- and generic ledger.hold() cannot reach it.  DA owns the invocation transition and
-- calls cloud_admission_reserve in that same transaction.  The gateway is only given
-- sub-reserve/charge functions; it never receives a wallet or trial-account grant.
--
-- Offer quantities are measured by the S1/provider run and are therefore configured
-- by a service-role deployment step, rather than frozen in this migration.  An empty
-- offers table means no trial is offered.

create table atum.cloud_trial_offers (
  version integer primary key check (version > 0),
  disclosure_version integer not null check (disclosure_version > 0),
  enabled boolean not null default false,
  model_alias text not null check (model_alias = 'default'),
  model_micro_protons bigint not null check (model_micro_protons > 0),
  compute_seconds integer not null check (compute_seconds between 1 and 86400),
  storage_bytes bigint not null default 0 check (storage_bytes >= 0),
  concurrent_tasks integer not null check (concurrent_tasks between 1 and 5),
  created_at timestamptz not null default clock_timestamp()
);

create table atum.cloud_trials (
  owner uuid not null references atum.principals(id),
  offer_version integer not null references atum.cloud_trial_offers(version),
  state text not null check (state in ('preparing', 'active', 'expired', 'declined')),
  starts_at timestamptz,
  ends_at timestamptz,
  extended_by_ms bigint not null default 0 check (extended_by_ms in (0, 86400000)),
  accepted_at timestamptz,
  declined_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  primary key (owner, offer_version),
  check ((state = 'active') = (starts_at is not null and ends_at is not null)),
  check (state <> 'preparing' or (starts_at is null and ends_at is null))
);

create table atum.cloud_trial_requests (
  owner uuid not null references atum.principals(id),
  request_id uuid not null,
  fingerprint text not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key (owner, request_id)
);

create table atum.cloud_wallet_funding (
  owner uuid primary key references atum.principals(id),
  wallet_for_cloud boolean not null default false,
  updated_at timestamptz not null default clock_timestamp()
);

create table atum.cloud_funding_requests (
  owner uuid not null references atum.principals(id),
  request_id uuid not null,
  fingerprint text not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  primary key (owner, request_id)
);

-- The paid-access producer is intentionally elsewhere.  This table is its one
-- service-only seam; a paid entitlement grants hosting access but never money.
create table atum.cloud_paid_access (
  owner uuid primary key references atum.principals(id),
  paid_through timestamptz not null,
  updated_at timestamptz not null default clock_timestamp()
);

create table ledger.cloud_trial_grants (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id),
  offer_version integer not null,
  trial_owner uuid not null,
  available_account text not null unique references ledger.pgledger_accounts(id),
  held_account text not null unique references ledger.pgledger_accounts(id),
  model_total bigint not null check (model_total > 0),
  compute_total integer not null check (compute_total > 0),
  compute_held integer not null default 0 check (compute_held >= 0),
  compute_used integer not null default 0 check (compute_used >= 0),
  issued_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  issue_operation uuid not null unique references ledger.operations(id),
  unique (owner, offer_version),
  foreign key (trial_owner, offer_version) references atum.cloud_trials(owner, offer_version),
  check (owner = trial_owner),
  check (compute_held + compute_used <= compute_total)
);

create table atum.cloud_wallet_compute_credits (
  owner uuid primary key references atum.principals(id),
  available_seconds integer not null check (available_seconds >= 0),
  held_seconds integer not null default 0 check (held_seconds >= 0),
  used_seconds integer not null default 0 check (used_seconds >= 0),
  updated_at timestamptz not null default clock_timestamp(),
  check (held_seconds + used_seconds <= available_seconds)
);

create table atum.cloud_admission_reservations (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references atum.principals(id),
  agent uuid not null references atum.principals(id),
  subject jsonb not null,
  idempotency_key text not null unique check (length(idempotency_key) between 1 and 200),
  fingerprint text not null,
  funding text not null check (funding in ('trial', 'wallet')),
  trial_grant uuid references ledger.cloud_trial_grants(id),
  wallet_hold uuid references ledger.holds(id),
  ceiling_micro_protons bigint not null check (ceiling_micro_protons > 0),
  compute_seconds integer not null check (compute_seconds between 1 and 86400),
  -- The task deadline is derived at its durable dispatch reservation.  It is not
  -- extended by provider traffic: after it, unknown allocated calls are charged at
  -- their finite ceilings and all reserved compute is consumed conservatively.
  expires_at timestamptz not null,
  state text not null default 'open' check (state in ('open', 'settled')),
  settled_model_micro_protons bigint check (settled_model_micro_protons >= 0),
  settled_compute_seconds integer check (settled_compute_seconds >= 0),
  created_at timestamptz not null default clock_timestamp(),
  settled_at timestamptz,
  settlement_key text check (settlement_key is null or length(settlement_key) between 1 and 200),
  settlement_fingerprint text,
  settlement_result jsonb,
  check ((funding = 'trial') = (trial_grant is not null)),
  check ((funding = 'wallet') = (wallet_hold is not null)),
  check ((state = 'settled') = (settled_at is not null and settled_model_micro_protons is not null and settled_compute_seconds is not null
    and settlement_key is not null and settlement_fingerprint is not null and settlement_result is not null))
);

-- A funding denial is as idempotent as a successful reservation.  A later top-up,
-- opt-in, or offer change must not turn a retried DA dispatch into a new admission.
create table atum.cloud_admission_denials (
  idempotency_key text primary key check (length(idempotency_key) between 1 and 200),
  fingerprint text not null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp()
);

create table atum.cloud_admission_model_calls (
  reservation uuid not null references atum.cloud_admission_reservations(id),
  request_key text not null check (length(request_key) between 1 and 200),
  alias text not null check (length(alias) between 1 and 200),
  ceiling_micro_protons bigint not null check (ceiling_micro_protons > 0),
  charged_micro_protons bigint check (charged_micro_protons between 0 and ceiling_micro_protons),
  created_at timestamptz not null default clock_timestamp(),
  primary key (reservation, request_key)
);

create index cloud_admission_reservations_owner on atum.cloud_admission_reservations(owner, created_at desc);
create index cloud_admission_reservations_expiry on atum.cloud_admission_reservations(expires_at) where state = 'open';

alter table atum.cloud_trial_offers enable row level security;
alter table atum.cloud_trials enable row level security;
alter table atum.cloud_trial_requests enable row level security;
alter table atum.cloud_wallet_funding enable row level security;
alter table atum.cloud_funding_requests enable row level security;
alter table atum.cloud_paid_access enable row level security;
alter table atum.cloud_wallet_compute_credits enable row level security;
alter table atum.cloud_admission_reservations enable row level security;
alter table atum.cloud_admission_denials enable row level security;
alter table atum.cloud_admission_model_calls enable row level security;
alter table ledger.cloud_trial_grants enable row level security;

-- Keep immutable ledger provenance for the tagged grant and its trial settlement.
alter table ledger.operations drop constraint if exists operations_kind_check;
alter table ledger.operations add constraint operations_kind_check check (kind in
  ('topup', 'grant_promo', 'hold', 'settle_usage', 'settle_purchase', 'release', 'reverse',
   'cloud_trial_grant', 'cloud_admission_settle'));

create function atum_private.cloud_fail(p_code text) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  raise exception '%', p_code using errcode = 'P0001';
end $$;

create function atum_private.cloud_owner(p_owner uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active' for share;
  if not found then perform atum_private.cloud_fail('cloud_denied'); end if;
end $$;

create function atum_private.cloud_trial_json(p_trial atum.cloud_trials) returns jsonb
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare v_offer atum.cloud_trial_offers; v_terms jsonb; v_result jsonb;
begin
  select * into v_offer from atum.cloud_trial_offers where version = p_trial.offer_version;
  v_terms := jsonb_build_object('durationMs', 604800000, 'cardRequired', false, 'autoRenew', false,
    'disclosureVersion', v_offer.disclosure_version, 'modelAliases', jsonb_build_array('default'),
    'includedMicroProtons', v_offer.model_micro_protons, 'includedComputeSeconds', v_offer.compute_seconds,
    'includedStorageBytes', v_offer.storage_bytes, 'concurrentTasks', v_offer.concurrent_tasks);
  v_result := jsonb_build_object('offerVersion', p_trial.offer_version, 'status', p_trial.state,
    'startableNow', v_offer.enabled, 'terms', v_terms);
  if p_trial.accepted_at is not null then v_result := v_result || jsonb_build_object('acceptedAt', floor(extract(epoch from p_trial.accepted_at) * 1000)); end if;
  if p_trial.state in ('active', 'expired') then
    v_result := v_result || jsonb_build_object('startsAt', floor(extract(epoch from p_trial.starts_at) * 1000),
      'endsAt', floor(extract(epoch from p_trial.ends_at) * 1000), 'extendedByMs', p_trial.extended_by_ms);
  end if;
  return v_result;
end $$;

create function atum.cloud_trial_decide(p_owner uuid, p_request_id uuid, p_operation text,
  p_offer_version integer, p_disclosure_version integer default null) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_fp text := ledger._fingerprint(jsonb_build_array(p_operation, p_offer_version, p_disclosure_version));
  v_request atum.cloud_trial_requests;
  v_offer atum.cloud_trial_offers;
  v_trial atum.cloud_trials;
  v_result jsonb;
begin
  if p_request_id is null or p_operation not in ('accept', 'decline') or p_offer_version is null
    or (p_operation = 'accept' and p_disclosure_version is null) or (p_operation = 'decline' and p_disclosure_version is not null) then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  perform atum_private.cloud_owner(p_owner);
  perform pg_advisory_xact_lock(hashtextextended('cloud_trial_request:' || p_owner::text || ':' || p_request_id::text, 0));
  select * into v_request from atum.cloud_trial_requests where owner = p_owner and request_id = p_request_id;
  if found then
    if v_request.fingerprint <> v_fp then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return v_request.result;
  end if;
  select * into v_offer from atum.cloud_trial_offers where version = p_offer_version and enabled for share;
  if not found then perform atum_private.cloud_fail('cloud_not_offered'); end if;
  if p_operation = 'accept' and v_offer.disclosure_version <> p_disclosure_version then
    perform atum_private.cloud_fail('cloud_consent_required');
  end if;
  -- The default assistant is the existing bootstrap prerequisite; trial acceptance does
  -- not provision it, and therefore cannot mint a duplicate identity or allowance.
  if p_operation = 'accept' and not exists (
    select 1 from atum.assistants where owner_principal = p_owner and is_default and status = 'active'
  ) then perform atum_private.cloud_fail('cloud_bootstrap_required'); end if;
  select * into v_trial from atum.cloud_trials where owner = p_owner and offer_version = p_offer_version for update;
  if p_operation = 'accept' then
    if found and v_trial.state = 'expired' then perform atum_private.cloud_fail('cloud_trial_used'); end if;
    if not found then
      insert into atum.cloud_trials(owner, offer_version, state, accepted_at) values(p_owner, p_offer_version, 'preparing', clock_timestamp())
      returning * into v_trial;
    elsif v_trial.state = 'declined' then
      update atum.cloud_trials set state = 'preparing', accepted_at = clock_timestamp(), declined_at = null, updated_at = clock_timestamp()
        where owner = p_owner and offer_version = p_offer_version returning * into v_trial;
    end if;
  else
    if not found then
      insert into atum.cloud_trials(owner, offer_version, state, declined_at) values(p_owner, p_offer_version, 'declined', clock_timestamp())
      returning * into v_trial;
    elsif v_trial.state in ('preparing', 'declined') then
      update atum.cloud_trials set state = 'declined', declined_at = clock_timestamp(), updated_at = clock_timestamp()
        where owner = p_owner and offer_version = p_offer_version returning * into v_trial;
    else
      perform atum_private.cloud_fail('cloud_trial_used');
    end if;
  end if;
  v_result := jsonb_build_object('trial', atum_private.cloud_trial_json(v_trial));
  insert into atum.cloud_trial_requests(owner, request_id, fingerprint, result) values(p_owner, p_request_id, v_fp, v_result);
  return v_result;
end $$;

create function atum.cloud_wallet_funding_set(p_owner uuid, p_request_id uuid, p_wallet_for_cloud boolean) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_fp text := ledger._fingerprint(jsonb_build_array(p_wallet_for_cloud));
  v_request atum.cloud_funding_requests;
  v_result jsonb;
begin
  if p_request_id is null or p_wallet_for_cloud is null then perform atum_private.cloud_fail('cloud_invalid'); end if;
  perform atum_private.cloud_owner(p_owner);
  perform pg_advisory_xact_lock(hashtextextended('cloud_funding_request:' || p_owner::text || ':' || p_request_id::text, 0));
  select * into v_request from atum.cloud_funding_requests where owner = p_owner and request_id = p_request_id;
  if found then
    if v_request.fingerprint <> v_fp then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return v_request.result;
  end if;
  insert into atum.cloud_wallet_funding(owner, wallet_for_cloud, updated_at) values(p_owner, p_wallet_for_cloud, clock_timestamp())
    on conflict(owner) do update set wallet_for_cloud = excluded.wallet_for_cloud, updated_at = excluded.updated_at;
  v_result := jsonb_build_object('wallet', jsonb_build_object('walletForCloud', p_wallet_for_cloud));
  insert into atum.cloud_funding_requests(owner, request_id, fingerprint, result) values(p_owner, p_request_id, v_fp, v_result);
  return v_result;
end $$;

create function atum.cloud_entitlement(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_trial atum.cloud_trials; v_paid timestamptz;
begin
  perform atum_private.cloud_owner(p_owner);
  select * into v_trial from atum.cloud_trials where owner = p_owner and state in ('preparing', 'active')
    order by offer_version desc limit 1;
  if found then
    if v_trial.state = 'active' and v_trial.ends_at <= clock_timestamp() then
      update atum.cloud_trials set state = 'expired', updated_at = clock_timestamp()
        where owner = p_owner and offer_version = v_trial.offer_version and state = 'active';
    else
      return jsonb_build_object('effective', 'trial');
    end if;
  end if;
  select paid_through into v_paid from atum.cloud_paid_access where owner = p_owner and paid_through > clock_timestamp();
  if found then return jsonb_build_object('effective', 'paid', 'paidThrough', floor(extract(epoch from v_paid) * 1000)); end if;
  if exists(select 1 from atum.cloud_trials where owner = p_owner and state = 'expired') then
    return jsonb_build_object('effective', 'none', 'reason', 'trial_expired');
  end if;
  if exists(select 1 from atum.cloud_trials where owner = p_owner) then
    return jsonb_build_object('effective', 'none', 'reason', 'trial_not_accepted');
  end if;
  if exists(select 1 from atum.cloud_paid_access where owner = p_owner) then
    return jsonb_build_object('effective', 'none', 'reason', 'paid_lapsed');
  end if;
  return jsonb_build_object('effective', 'none', 'reason', 'no_offer');
end $$;

create function atum_private.cloud_admission_denied(p_key text, p_fingerprint text, p_reason text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_result jsonb := jsonb_build_object('state', 'denied', 'reason', p_reason);
begin
  insert into atum.cloud_admission_denials(idempotency_key, fingerprint, result) values(p_key, p_fingerprint, v_result);
  return v_result;
end $$;

-- Funding/status is a read of durable CM state.  DA appends its independently
-- authoritative agent readiness and scheduling projection; an unavailable DA read is
-- surfaced as unavailable by the composition, never rewritten here as an empty roster.
create function atum.cloud_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_trial atum.cloud_trials; v_offer atum.cloud_trial_offers; v_grant ledger.cloud_trial_grants;
  v_wallet jsonb; v_access jsonb; v_trial_json jsonb := null; v_funding jsonb; v_remaining bigint; v_compute_remaining integer;
begin
  perform atum_private.cloud_owner(p_owner);
  v_access := atum.cloud_entitlement(p_owner);
  select * into v_trial from atum.cloud_trials where owner = p_owner order by offer_version desc limit 1 for update;
  if found and v_trial.state = 'active' and v_trial.ends_at <= clock_timestamp() then
    update atum.cloud_trials set state = 'expired', updated_at = clock_timestamp()
      where owner = p_owner and offer_version = v_trial.offer_version returning * into v_trial;
  end if;
  if found then
    v_trial_json := atum_private.cloud_trial_json(v_trial);
    select * into v_offer from atum.cloud_trial_offers where version = v_trial.offer_version;
  else
    select * into v_offer from atum.cloud_trial_offers where enabled order by version desc limit 1;
    if found then
      v_trial_json := jsonb_build_object('offerVersion', v_offer.version, 'status', 'eligible', 'startableNow', true,
        'terms', jsonb_build_object('durationMs', 604800000, 'cardRequired', false, 'autoRenew', false,
          'disclosureVersion', v_offer.disclosure_version, 'modelAliases', jsonb_build_array('default'),
          'includedMicroProtons', v_offer.model_micro_protons, 'includedComputeSeconds', v_offer.compute_seconds,
          'includedStorageBytes', v_offer.storage_bytes, 'concurrentTasks', v_offer.concurrent_tasks));
    end if;
  end if;
  v_wallet := ledger._balances(p_owner);
  v_wallet := jsonb_build_object('availableMicroProtons', v_wallet->'available', 'usableForCloud',
    coalesce((select wallet_for_cloud from atum.cloud_wallet_funding where owner = p_owner), false));
  select * into v_grant from ledger.cloud_trial_grants where owner = p_owner order by issued_at desc limit 1;
  if found then
    select balance into v_remaining from ledger.pgledger_accounts where id = v_grant.available_account;
    v_compute_remaining := v_grant.compute_total - v_grant.compute_held - v_grant.compute_used;
    v_funding := jsonb_build_object(
      'trialModel', jsonb_build_object('state', case when v_remaining = 0 then 'exhausted' when v_remaining < v_grant.model_total then 'limited' else 'available' end,
        'grantedMicroProtons', v_grant.model_total, 'remainingMicroProtons', v_remaining,
        'expiresAt', floor(extract(epoch from v_grant.expires_at) * 1000)),
      'compute', jsonb_build_object('state', case when v_compute_remaining = 0 then 'exhausted' when v_compute_remaining < v_grant.compute_total then 'limited' else 'available' end,
        'includedSeconds', v_grant.compute_total, 'remainingSeconds', v_compute_remaining),
      'storage', jsonb_build_object('state', case when v_offer.storage_bytes = 0 then 'exhausted' else 'available' end,
        'includedBytes', coalesce(v_offer.storage_bytes, 0), 'usedBytes', 0), 'wallet', v_wallet);
  else
    v_funding := jsonb_build_object('trialModel', null, 'compute', null, 'storage', null, 'wallet', v_wallet);
  end if;
  return jsonb_build_object('asOf', floor(extract(epoch from clock_timestamp()) * 1000), 'access', v_access,
    'trial', v_trial_json, 'funding', v_funding);
end $$;

create function atum_private.cloud_trial_grant(p_owner uuid, p_trial atum.cloud_trials,
  p_offer atum.cloud_trial_offers) returns ledger.cloud_trial_grants
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_grant ledger.cloud_trial_grants; v_op uuid := gen_random_uuid(); v_available text; v_held text; v_result jsonb;
begin
  select * into v_grant from ledger.cloud_trial_grants where owner = p_owner and offer_version = p_trial.offer_version for update;
  if found then return v_grant; end if;
  select id into v_available from ledger.pgledger_create_account(
    'cloud-trial:' || p_owner::text || ':' || p_trial.offer_version::text || ':available', 'PROTON_MICRO', false, true);
  select id into v_held from ledger.pgledger_create_account(
    'cloud-trial:' || p_owner::text || ':' || p_trial.offer_version::text || ':held', 'PROTON_MICRO', false, true);
  perform ledger._lock(array[ledger._system('promo'), v_available, v_held]);
  perform ledger._move(v_op, 'cloud_trial_grant', p_owner::text || ':' || p_trial.offer_version::text,
    array[ledger._tr(ledger._system('promo'), v_available, p_offer.model_micro_protons)]);
  v_result := jsonb_build_object('operation', v_op, 'kind', 'cloud_trial_grant', 'principal', p_owner,
    'provenance', 'cloud_trial', 'offerVersion', p_trial.offer_version, 'amount', p_offer.model_micro_protons);
  perform ledger._record(v_op, 'cloud_trial_grant', 'cloud-trial:' || p_owner::text || ':' || p_trial.offer_version::text,
    ledger._fingerprint(jsonb_build_array(p_owner, p_trial.offer_version, p_offer.model_micro_protons, p_offer.compute_seconds)),
    p_owner, p_trial.offer_version::text, v_result);
  insert into ledger.cloud_trial_grants(owner, offer_version, trial_owner, available_account, held_account, model_total,
    compute_total, expires_at, issue_operation)
    values(p_owner, p_trial.offer_version, p_owner, v_available, v_held, p_offer.model_micro_protons,
      p_offer.compute_seconds, p_trial.ends_at, v_op) returning * into v_grant;
  return v_grant;
end $$;

create function atum.cloud_admission_reserve(p_owner uuid, p_agent uuid, p_subject jsonb, p_key text,
  p_ceiling bigint, p_compute_seconds integer) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_fp text := ledger._fingerprint(jsonb_build_array(p_owner, p_agent, p_subject, p_ceiling, p_compute_seconds));
  v_existing atum.cloud_admission_reservations;
  v_denied atum.cloud_admission_denials;
  v_entitlement jsonb;
  v_trial atum.cloud_trials;
  v_offer atum.cloud_trial_offers;
  v_grant ledger.cloud_trial_grants;
  v_funding boolean;
  v_credit atum.cloud_wallet_compute_credits;
  v_hold jsonb;
  v_first boolean := false;
  v_id uuid;
  v_open_count integer;
  v_deadline timestamptz;
begin
  if p_subject is null or jsonb_typeof(p_subject) <> 'object' or p_key is null or length(p_key) not between 1 and 200
    or p_ceiling is null or p_ceiling <= 0 or p_compute_seconds is null or p_compute_seconds not between 1 and 86400 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission:' || p_key, 0));
  select * into v_existing from atum.cloud_admission_reservations where idempotency_key = p_key;
  if found then
    if v_existing.fingerprint <> v_fp then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return jsonb_build_object('state', 'reserved', 'reservationId', v_existing.id, 'funding', v_existing.funding,
      'ceilingMicroProtons', v_existing.ceiling_micro_protons, 'computeSeconds', v_existing.compute_seconds, 'firstAdmission', false);
  end if;
  select * into v_denied from atum.cloud_admission_denials where idempotency_key = p_key;
  if found then
    if v_denied.fingerprint <> v_fp then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return v_denied.result;
  end if;
  perform atum_private.cloud_owner(p_owner);
  -- Admission is an account-wide resource, not an agent-local one.  Holding this
  -- lock through both the count and insert makes two agents compete for the one
  -- configured offer ceiling rather than each observing an empty set.
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission_owner:' || p_owner::text, 0));
  perform atum_private.cloud_admission_expire_owner(p_owner, 100);
  perform 1 from atum.matrix_agents where owner = p_owner and principal = p_agent;
  if not found then perform atum_private.cloud_fail('cloud_denied'); end if;
  v_entitlement := atum.cloud_entitlement(p_owner);
  if v_entitlement->>'effective' = 'none' then
    return atum_private.cloud_admission_denied(p_key, v_fp, coalesce(v_entitlement->>'reason', 'entitlement_required'));
  end if;
  -- An active trial is strictly preferred.  A partial grant is never silently mixed
  -- with wallet money; it either funds this reservation whole or the wallet does.
  select * into v_trial from atum.cloud_trials where owner = p_owner and state in ('preparing', 'active')
    order by offer_version desc limit 1 for update;
  if found then
    select * into v_offer from atum.cloud_trial_offers where version = v_trial.offer_version for share;
  else
    -- Paid access still needs an operator-supplied account ceiling.  Reuse the
    -- enabled offer's measured concurrency rather than inventing a paid limit.
    select * into v_offer from atum.cloud_trial_offers where enabled order by version desc limit 1 for share;
  end if;
  if not found then
    return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
  end if;
  select count(*) into v_open_count from atum.cloud_admission_reservations
    where owner = p_owner and state = 'open' and expires_at > clock_timestamp();
  if v_open_count >= v_offer.concurrent_tasks then
    -- The frozen reserve response has no concurrency-specific denial.  Do not
    -- invent one, and do not start a preparing trial for a refused admission.
    return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
  end if;
  v_deadline := clock_timestamp() + make_interval(secs => p_compute_seconds);
  -- A preparing trial may start only when this dispatch can be admitted.  An
  -- oversized request first tries the explicitly opted-in wallet below; if that
  -- fails, the refusal leaves the trial preparing with no clock or grant.
  if v_trial.owner is not null and (v_trial.state <> 'preparing'
      or (v_offer.model_micro_protons >= p_ceiling and v_offer.compute_seconds >= p_compute_seconds)) then
    if v_trial.state = 'preparing' then
      update atum.cloud_trials set state = 'active', starts_at = clock_timestamp(),
        ends_at = clock_timestamp() + interval '7 days', updated_at = clock_timestamp()
        where owner = p_owner and offer_version = v_trial.offer_version returning * into v_trial;
      v_first := true;
    elsif v_trial.ends_at <= clock_timestamp() then
      update atum.cloud_trials set state = 'expired', updated_at = clock_timestamp()
        where owner = p_owner and offer_version = v_trial.offer_version;
      return atum_private.cloud_admission_denied(p_key, v_fp, 'trial_expired');
    end if;
    v_grant := atum_private.cloud_trial_grant(p_owner, v_trial, v_offer);
    select * into v_grant from ledger.cloud_trial_grants where id = v_grant.id for update;
    perform ledger._lock(array[v_grant.available_account, v_grant.held_account]);
    if (select balance from ledger.pgledger_accounts where id = v_grant.available_account) >= p_ceiling
      and v_grant.compute_total - v_grant.compute_held - v_grant.compute_used >= p_compute_seconds then
      perform ledger._move(gen_random_uuid(), 'cloud_admission_hold', p_key,
        array[ledger._tr(v_grant.available_account, v_grant.held_account, p_ceiling)]);
      update ledger.cloud_trial_grants set compute_held = compute_held + p_compute_seconds where id = v_grant.id;
      insert into atum.cloud_admission_reservations(owner, agent, subject, idempotency_key, fingerprint, funding, trial_grant,
        ceiling_micro_protons, compute_seconds, expires_at) values(p_owner, p_agent, p_subject, p_key, v_fp, 'trial', v_grant.id, p_ceiling, p_compute_seconds, v_deadline)
        returning id into v_id;
      return jsonb_build_object('state', 'reserved', 'reservationId', v_id, 'funding', 'trial',
        'ceilingMicroProtons', p_ceiling, 'computeSeconds', p_compute_seconds, 'firstAdmission', v_first);
    end if;
  end if;
  select wallet_for_cloud into v_funding from atum.cloud_wallet_funding where owner = p_owner for share;
  if coalesce(v_funding, false) is not true then
    return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
  end if;
  select * into v_credit from atum.cloud_wallet_compute_credits where owner = p_owner for update;
  if not found or v_credit.available_seconds - v_credit.held_seconds - v_credit.used_seconds < p_compute_seconds then
    return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
  end if;
  begin
    v_hold := ledger.hold(p_owner, p_ceiling, 'usage', 'cloud-admission:' || p_key);
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons', 'ledger_unknown_principal') then
      return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
    end if;
    raise;
  end;
  update atum.cloud_wallet_compute_credits set held_seconds = held_seconds + p_compute_seconds, updated_at = clock_timestamp()
    where owner = p_owner;
  if v_trial.owner is not null and v_trial.state = 'preparing' then
    update atum.cloud_trials set state = 'active', starts_at = clock_timestamp(),
      ends_at = clock_timestamp() + interval '7 days', updated_at = clock_timestamp()
      where owner = p_owner and offer_version = v_trial.offer_version returning * into v_trial;
    v_first := true;
    perform atum_private.cloud_trial_grant(p_owner, v_trial, v_offer);
  end if;
  insert into atum.cloud_admission_reservations(owner, agent, subject, idempotency_key, fingerprint, funding, wallet_hold,
    ceiling_micro_protons, compute_seconds, expires_at) values(p_owner, p_agent, p_subject, p_key, v_fp, 'wallet', (v_hold->>'hold')::uuid, p_ceiling, p_compute_seconds, v_deadline)
    returning id into v_id;
  return jsonb_build_object('state', 'reserved', 'reservationId', v_id, 'funding', 'wallet',
    'ceilingMicroProtons', p_ceiling, 'computeSeconds', p_compute_seconds, 'firstAdmission', v_first);
end $$;

create function atum.cloud_admission_model_reserve(p_reservation uuid, p_request_key text, p_alias text, p_ceiling bigint)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_res atum.cloud_admission_reservations; v_call atum.cloud_admission_model_calls; v_used bigint; v_remaining bigint;
begin
  if p_reservation is null or p_request_key is null or length(p_request_key) not between 1 and 200
    or p_alias is null or length(p_alias) not between 1 and 200 or p_ceiling is null or p_ceiling <= 0 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  select * into v_res from atum.cloud_admission_reservations where id = p_reservation for update;
  if not found or v_res.state <> 'open' then return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed'); end if;
  if v_res.expires_at <= clock_timestamp() then
    perform atum_private.cloud_admission_expire_one(p_reservation);
    return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed');
  end if;
  select * into v_call from atum.cloud_admission_model_calls where reservation = p_reservation and request_key = p_request_key;
  if found then
    if v_call.alias <> p_alias or v_call.ceiling_micro_protons <> p_ceiling then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return jsonb_build_object('state', 'reserved', 'reservationId', p_reservation, 'requestKey', p_request_key,
      'alias', p_alias, 'ceilingMicroProtons', p_ceiling, 'remainingMicroProtons',
      v_res.ceiling_micro_protons - coalesce((select sum(coalesce(charged_micro_protons, ceiling_micro_protons)) from atum.cloud_admission_model_calls where reservation = p_reservation), 0));
  end if;
  select coalesce(sum(coalesce(charged_micro_protons, ceiling_micro_protons)), 0) into v_used
    from atum.cloud_admission_model_calls where reservation = p_reservation;
  v_remaining := v_res.ceiling_micro_protons - v_used;
  if p_ceiling > v_remaining then return jsonb_build_object('state', 'denied', 'reason', 'budget_exhausted'); end if;
  insert into atum.cloud_admission_model_calls(reservation, request_key, alias, ceiling_micro_protons)
    values(p_reservation, p_request_key, p_alias, p_ceiling);
  return jsonb_build_object('state', 'reserved', 'reservationId', p_reservation, 'requestKey', p_request_key,
    'alias', p_alias, 'ceilingMicroProtons', p_ceiling, 'remainingMicroProtons', v_remaining - p_ceiling);
end $$;

create function atum.cloud_admission_charge(p_reservation uuid, p_request_key text, p_amount bigint)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_res atum.cloud_admission_reservations; v_call atum.cloud_admission_model_calls; v_remaining bigint;
begin
  if p_reservation is null or p_request_key is null or length(p_request_key) not between 1 and 200 or p_amount is null or p_amount < 0 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  select * into v_res from atum.cloud_admission_reservations where id = p_reservation for update;
  if not found or v_res.state <> 'open' then return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed'); end if;
  if v_res.expires_at <= clock_timestamp() then
    perform atum_private.cloud_admission_expire_one(p_reservation);
    return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed');
  end if;
  select * into v_call from atum.cloud_admission_model_calls where reservation = p_reservation and request_key = p_request_key for update;
  if not found then perform atum_private.cloud_fail('cloud_invalid'); end if;
  if v_call.charged_micro_protons is not null then
    if v_call.charged_micro_protons <> p_amount then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
  else
    if p_amount > v_call.ceiling_micro_protons then perform atum_private.cloud_fail('cloud_invalid'); end if;
    update atum.cloud_admission_model_calls set charged_micro_protons = p_amount
      where reservation = p_reservation and request_key = p_request_key;
  end if;
  select v_res.ceiling_micro_protons - coalesce(sum(coalesce(charged_micro_protons, ceiling_micro_protons)), 0) into v_remaining
    from atum.cloud_admission_model_calls where reservation = p_reservation;
  return jsonb_build_object('state', 'charged', 'reservationId', p_reservation, 'requestKey', p_request_key,
    'chargedMicroProtons', p_amount, 'remainingMicroProtons', v_remaining);
end $$;

-- Both normal completion and crash recovery use this one row-locked close path.
-- `p_charge` is authoritative for normal completion and conservatively derived for
-- expiry; the held model and compute amounts are always released or consumed once.
create function atum_private.cloud_admission_close(p_res atum.cloud_admission_reservations,
  p_key text, p_fingerprint text, p_charge bigint, p_compute_seconds integer) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_grant ledger.cloud_trial_grants; v_credit atum.cloud_wallet_compute_credits;
  v_released bigint; v_op uuid := gen_random_uuid(); v_result jsonb;
begin
  if p_res.state <> 'open' or p_charge < 0 or p_charge > p_res.ceiling_micro_protons
    or p_compute_seconds < 0 or p_compute_seconds > p_res.compute_seconds then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  v_released := p_res.ceiling_micro_protons - p_charge;
  if p_res.funding = 'trial' then
    select * into v_grant from ledger.cloud_trial_grants where id = p_res.trial_grant for update;
    perform ledger._lock(array[v_grant.available_account, v_grant.held_account, ledger._system('usage')]);
    perform ledger._move(v_op, 'cloud_admission_settle', p_res.id::text, array[
      ledger._tr(v_grant.held_account, ledger._system('usage'), p_charge),
      ledger._tr(v_grant.held_account, v_grant.available_account, v_released)]);
    update ledger.cloud_trial_grants set compute_held = compute_held - p_res.compute_seconds,
      compute_used = compute_used + p_compute_seconds where id = v_grant.id;
  else
    perform ledger.settle_usage(p_res.wallet_hold, p_charge, 'cloud-settle:' || p_res.id::text || ':' || p_key);
    select * into v_credit from atum.cloud_wallet_compute_credits where owner = p_res.owner for update;
    update atum.cloud_wallet_compute_credits set held_seconds = held_seconds - p_res.compute_seconds,
      used_seconds = used_seconds + p_compute_seconds, updated_at = clock_timestamp() where owner = p_res.owner;
  end if;
  v_result := jsonb_build_object('state', 'settled', 'reservationId', p_res.id, 'funding', p_res.funding,
    'chargedMicroProtons', p_charge, 'releasedMicroProtons', v_released, 'computeSeconds', p_compute_seconds);
  perform ledger._record(v_op, 'cloud_admission_settle', 'cloud-settle:' || p_res.id::text || ':' || p_key, p_fingerprint,
    p_res.owner, p_res.id::text, v_result || jsonb_build_object('fingerprint', p_fingerprint));
  update atum.cloud_admission_reservations set state = 'settled', settled_model_micro_protons = p_charge,
    settled_compute_seconds = p_compute_seconds, settled_at = clock_timestamp(), settlement_key = p_key,
    settlement_fingerprint = p_fingerprint, settlement_result = v_result where id = p_res.id;
  return v_result;
end $$;

-- A deadline is a financial fence too.  Do not release an allocated model call just
-- because the gateway crashed before its receipt: settle its ceiling and the task's
-- full reserved compute.  Calls that were never allocated release normally.
create function atum_private.cloud_admission_expire_one(p_reservation uuid) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_res atum.cloud_admission_reservations; v_charge bigint; v_key text; v_fp text;
begin
  select * into v_res from atum.cloud_admission_reservations where id = p_reservation for update;
  if not found or v_res.state <> 'open' or v_res.expires_at > clock_timestamp() then return false; end if;
  update atum.cloud_admission_model_calls set charged_micro_protons = ceiling_micro_protons
    where reservation = v_res.id and charged_micro_protons is null;
  select coalesce(sum(charged_micro_protons), 0) into v_charge from atum.cloud_admission_model_calls where reservation = v_res.id;
  v_key := 'expiry:' || v_res.id::text;
  v_fp := ledger._fingerprint(jsonb_build_array('expiry', v_res.id, v_res.expires_at));
  perform atum_private.cloud_admission_close(v_res, v_key, v_fp, v_charge, v_res.compute_seconds);
  return true;
end $$;

create function atum_private.cloud_admission_expire_owner(p_owner uuid, p_limit integer default 100) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_id uuid; v_count integer := 0;
begin
  for v_id in select id from atum.cloud_admission_reservations
    where owner = p_owner and state = 'open' and expires_at <= clock_timestamp()
    order by expires_at limit least(greatest(coalesce(p_limit, 100), 1), 1000) for update skip locked
  loop
    if atum_private.cloud_admission_expire_one(v_id) then v_count := v_count + 1; end if;
  end loop;
  return v_count;
end $$;

create function atum.cloud_admission_expire(p_limit integer default 100) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_id uuid; v_count integer := 0;
begin
  if p_limit is null or p_limit not between 1 and 1000 then perform atum_private.cloud_fail('cloud_invalid'); end if;
  for v_id in select id from atum.cloud_admission_reservations
    where state = 'open' and expires_at <= clock_timestamp()
    order by expires_at limit p_limit for update skip locked
  loop
    if atum_private.cloud_admission_expire_one(v_id) then v_count := v_count + 1; end if;
  end loop;
  return v_count;
end $$;

create function atum.cloud_admission_settle(p_reservation uuid, p_key text, p_receipts jsonb, p_compute_seconds integer)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_res atum.cloud_admission_reservations;
  v_fp text := ledger._fingerprint(jsonb_build_array(p_receipts, p_compute_seconds));
  v_expected jsonb; v_charge bigint; v_expired_result jsonb;
begin
  if p_reservation is null or p_key is null or length(p_key) not between 1 and 200 or p_receipts is null
    or jsonb_typeof(p_receipts) <> 'array' or p_compute_seconds is null or p_compute_seconds < 0 then perform atum_private.cloud_fail('cloud_invalid'); end if;
  perform pg_advisory_xact_lock(hashtextextended('cloud_settle:' || p_reservation::text || ':' || p_key, 0));
  select * into v_res from atum.cloud_admission_reservations where id = p_reservation for update;
  if not found then perform atum_private.cloud_fail('cloud_invalid'); end if;
  if v_res.state = 'settled' then
    if v_res.settlement_key <> p_key or v_res.settlement_fingerprint <> v_fp then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
    return v_res.settlement_result;
  end if;
  if v_res.expires_at <= clock_timestamp() then
    perform atum_private.cloud_admission_expire_one(p_reservation);
    -- This caller crossed the deadline while it held the row.  Commit the
    -- conservative close rather than raising and rolling it back; later calls
    -- see the durable expiry key and reject a different completion key.
    select settlement_result into v_expired_result from atum.cloud_admission_reservations where id = p_reservation;
    return v_expired_result;
  end if;
  if p_compute_seconds > v_res.compute_seconds then perform atum_private.cloud_fail('cloud_invalid'); end if;
  select coalesce(jsonb_agg(jsonb_build_object('requestKey', request_key, 'chargedMicroProtons', charged_micro_protons) order by request_key), '[]'::jsonb)
    into v_expected from atum.cloud_admission_model_calls where reservation = p_reservation;
  if exists(select 1 from atum.cloud_admission_model_calls where reservation = p_reservation and charged_micro_protons is null)
    or p_receipts <> v_expected then perform atum_private.cloud_fail('cloud_request_conflict'); end if;
  select coalesce(sum(charged_micro_protons), 0) into v_charge from atum.cloud_admission_model_calls where reservation = p_reservation;
  return atum_private.cloud_admission_close(v_res, p_key, v_fp, v_charge, p_compute_seconds);
end $$;

-- The extension needs DA's immutable fault/publication authority (0159).  It is an
-- explicit service-only fail-closed seam until that authority is present; accepting a
-- support string here would incorrectly extend a trial.
create function atum.cloud_trial_extend(p_owner uuid, p_offer_version integer, p_actor text, p_reason text,
  p_fault_evidence_id uuid, p_key text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform atum_private.cloud_owner(p_owner);
  return jsonb_build_object('state', 'denied', 'reason', 'fault_evidence_required');
end $$;

revoke all on table atum.cloud_trial_offers, atum.cloud_trials, atum.cloud_trial_requests, atum.cloud_wallet_funding,
  atum.cloud_funding_requests, atum.cloud_paid_access, atum.cloud_wallet_compute_credits, atum.cloud_admission_reservations,
  atum.cloud_admission_denials, atum.cloud_admission_model_calls, ledger.cloud_trial_grants from public, anon, authenticated;
revoke all on function atum_private.cloud_fail(text), atum_private.cloud_owner(uuid), atum_private.cloud_trial_json(atum.cloud_trials),
  atum_private.cloud_trial_grant(uuid, atum.cloud_trials, atum.cloud_trial_offers), atum_private.cloud_admission_denied(text, text, text),
  atum_private.cloud_admission_close(atum.cloud_admission_reservations, text, text, bigint, integer),
  atum_private.cloud_admission_expire_one(uuid), atum_private.cloud_admission_expire_owner(uuid, integer)
  from public, anon, authenticated, service_role, ledger_service;
revoke all on function atum.cloud_trial_decide(uuid, uuid, text, integer, integer), atum.cloud_wallet_funding_set(uuid, uuid, boolean),
  atum.cloud_entitlement(uuid), atum.cloud_status(uuid), atum.cloud_admission_reserve(uuid, uuid, jsonb, text, bigint, integer),
  atum.cloud_admission_model_reserve(uuid, text, text, bigint), atum.cloud_admission_charge(uuid, text, bigint),
  atum.cloud_admission_settle(uuid, text, jsonb, integer), atum.cloud_admission_expire(integer),
  atum.cloud_trial_extend(uuid, integer, text, text, uuid, text)
  from public, anon, authenticated;
grant execute on function atum.cloud_trial_decide(uuid, uuid, text, integer, integer), atum.cloud_wallet_funding_set(uuid, uuid, boolean),
  atum.cloud_entitlement(uuid), atum.cloud_status(uuid), atum.cloud_admission_reserve(uuid, uuid, jsonb, text, bigint, integer),
  atum.cloud_admission_settle(uuid, text, jsonb, integer), atum.cloud_admission_expire(integer),
  atum.cloud_trial_extend(uuid, integer, text, text, uuid, text) to service_role;
grant execute on function atum.cloud_admission_model_reserve(uuid, text, text, bigint), atum.cloud_admission_charge(uuid, text, bigint) to ledger_service;

-- The database cron is the canonical recovery source.  It calls the same
-- service-only function used by operator recovery; there is no HTTP wrapper or
-- second ledger path.  An unavailable pg_cron extension leaves the function
-- available for the canonical service-role runner instead of failing migration.
do $$
declare v_job bigint;
begin
  if exists(select 1 from pg_extension where extname = 'pg_cron') then
    select jobid into v_job from cron.job where jobname = 'atum-cloud-admission-expiry' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
    perform cron.schedule('atum-cloud-admission-expiry', '* * * * *', 'select atum.cloud_admission_expire(100)');
  end if;
end $$;
