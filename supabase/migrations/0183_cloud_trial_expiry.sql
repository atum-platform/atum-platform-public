-- 0183: a cloud trial that reaches its end is recorded as expired and keeps its clock.
--
-- 0158's check on atum.cloud_trials, (state = 'active') = (starts_at and ends_at set), gave a
-- clock to active trials only.  Yet atum.cloud_entitlement, atum.cloud_status and
-- atum.cloud_admission_reserve end a trial by setting state = 'expired' and keeping
-- starts_at/ends_at, which is what atum.cloud-first-use/1 requires: its trial_expired shape has
-- startsAt, endsAt and extendedByMs, with endsAt = startsAt + 7 days + extendedByMs.  So once a
-- trial passed its seventh day every entitlement check failed with SQLSTATE 23514 (a 400)
-- instead of answering trial_expired, and every cloud path that reads entitlement failed with
-- it.  The check now gives a clock to exactly the trials that started: active and expired.
-- No row changes.  The failing write never committed, so no trial is stored as expired, and
-- every stored row already satisfies the new check (preparing and declined rows have no clock,
-- active rows have both ends).
--
-- Recording the end makes two interleavings reachable that the failure used to hide.  The two
-- functions below keep 0158's bodies byte for byte except for one added statement each:
-- * cloud_admission_reserve holds the owner's current trial row before it reads entitlement,
--   so an expiry or decline committed by another session cannot land between that read and
--   the funding choice and send an ended trial's admission to the wallet path.
-- * cloud_status reads access again after it records an end itself, so one status never pairs
--   access "trial" with trial.status "expired".
--
-- The guard refuses anything but 0158's state: the check as this server prints it, and both
-- function bodies by md5 of their source.  A later lane that changes either function must
-- rebase this migration onto its body instead of being silently replaced by it.
-- Rollback: supabase/rollbacks/0183_cloud_trial_expiry.down.sql.
begin;
-- Waiting on a long transaction must not queue every entitlement check behind this change.
set local lock_timeout = '5s';
do $$
declare v_expected text; v_found text;
begin
  create temporary table cloud_trials_0158_check (state text, starts_at timestamptz, ends_at timestamptz,
    check ((state = 'active') = (starts_at is not null and ends_at is not null))) on commit drop;
  select pg_get_constraintdef(oid) into v_expected from pg_constraint
    where conrelid = 'pg_temp.cloud_trials_0158_check'::regclass and contype = 'c';
  drop table pg_temp.cloud_trials_0158_check;
  select pg_get_constraintdef(oid) into v_found from pg_constraint
    where conrelid = 'atum.cloud_trials'::regclass and conname = 'cloud_trials_check';
  if v_found is distinct from v_expected then
    raise exception '0183 refused: cloud_trials_check is not 0158''s' using detail = coalesce(v_found, 'missing');
  end if;
  -- A missing function reads as null, which is distinct from either md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_status(uuid)')))
      is distinct from '9a454cc3672a0685b2318a56333881f9'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)')))
      is distinct from 'a592d9bba0218190f7e3e0719dbcc037' then
    raise exception '0183 refused: cloud_status or cloud_admission_reserve is not 0158''s body';
  end if;
end $$;

alter table atum.cloud_trials drop constraint cloud_trials_check,
  add constraint cloud_trials_check check ((state in ('active', 'expired')) = (starts_at is not null and ends_at is not null));

create or replace function atum.cloud_status(p_owner uuid) returns jsonb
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
    -- 0183: the trial ended after access was read above.  Read access again, so one
    -- status never pairs access "trial" with an expired offer.
    v_access := atum.cloud_entitlement(p_owner);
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

create or replace function atum.cloud_admission_reserve(p_owner uuid, p_agent uuid, p_subject jsonb, p_key text,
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
  -- 0183: hold the owner's current trial before reading entitlement.  A concurrent expiry
  -- or decline then waits for this admission instead of landing between that read and the
  -- funding choice below, where an ended trial would fall through to the wallet.
  perform 1 from atum.cloud_trials where owner = p_owner and state in ('preparing', 'active')
    order by offer_version desc limit 1 for update;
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
commit;
