-- Rollback of 0234_cloud_paid_access_funding.sql.  Run once, in one transaction:
--   psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -1 -f supabase/rollbacks/0234_cloud_paid_access_funding.down.sql
--
-- It restores 0215's atum.cloud_admission_reserve and 0158's atum_private.cloud_admission_close
-- verbatim and drops the column atum.cloud_admission_reservations.compute_funding.  With them
-- comes the old behaviour: paid access opens the gate and funds nothing, and a turn is admitted
-- only when its whole compute_seconds is free in the trial grant or the compute credits.  No other
-- row changes: reservations that were settled under 0234 (paid-funded) stay as they are.
-- It refuses while any reservation is open that 0234 funded with paid access: the old close would
-- try to release credit seconds it never held.  Wait for those turns to settle (at most their
-- compute_seconds, 1,800 s today), or stop the controllers first, then run it again.
-- It takes the reservations table's ACCESS EXCLUSIVE lock before it looks, so an admission that is
-- in flight either commits first (and the check sees its row and refuses) or waits until the
-- rollback has committed and then fails on the dropped column (fail closed): no paid-access
-- reservation can open between the check and the column's drop.  The lock times out after 5 s, in
-- which case nothing has changed.
-- It refuses unless both functions are exactly 0234's, by md5 of their source, so a later change
-- to either is never silently overwritten.
begin;
set local lock_timeout = '5s';
lock table atum.cloud_admission_reservations in access exclusive mode;
do $$
begin
  -- A missing function reads as null, which is distinct from either md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)')))
      is distinct from '9b6097b50769295ae16eedb7dc102f32'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)')))
      is distinct from 'aba2dcf81f6293f77ce8c238cec62f8a' then
    raise exception '0234 rollback refused: cloud_admission_reserve or cloud_admission_close is not 0234''s body';
  end if;
  if exists(select 1 from atum.cloud_admission_reservations where state = 'open' and compute_funding = 'paid') then
    raise exception '0234 rollback refused: a paid-access reservation is still open';
  end if;
end $$;

-- 0158's close, verbatim.
create or replace function atum_private.cloud_admission_close(p_res atum.cloud_admission_reservations,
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

-- 0215's reserve, verbatim.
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
  -- The owner's funds (the trial grant, the wallet and its compute credits) are account-wide.
  -- Holding this lock through the checks and inserts below makes two agents' admissions
  -- serialize against them rather than each observing the other's funds as free.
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
  -- 0215: the offer's concurrent tasks bound one agent's open reservations, not the owner's.
  -- Money is bounded by the full holds below and host capacity by the controller.
  select count(*) into v_open_count from atum.cloud_admission_reservations
    where owner = p_owner and agent = p_agent and state = 'open' and expires_at > clock_timestamp();
  if v_open_count >= v_offer.concurrent_tasks then
    -- 0215: this agent's own running work is in the way, not money: busy, never stored, so
    -- the same key is evaluated again.  A refused admission starts no preparing trial.
    return atum_private.cloud_admission_refused(p_key, v_fp, true);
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
    -- 0215: would the trial fund this once the owner's other open trial reservations close?
    -- What they hold uncharged returns to the grant's available account, and their compute to
    -- the grant.  If so, wait for the trial: it stays strictly first, and the wallet is not tried.
    if exists(select 1 from atum.cloud_admission_reservations
        where owner = p_owner and state = 'open' and funding = 'trial' and trial_grant = v_grant.id)
      and (select balance from ledger.pgledger_accounts where id = v_grant.available_account)
        + atum_private.cloud_admission_releasable(p_owner, 'trial', v_grant.id) >= p_ceiling
      and v_grant.compute_total - v_grant.compute_used >= p_compute_seconds then
      return atum_private.cloud_admission_refused(p_key, v_fp, true);
    end if;
  end if;
  select wallet_for_cloud into v_funding from atum.cloud_wallet_funding where owner = p_owner for share;
  if coalesce(v_funding, false) is not true then
    return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
  end if;
  select * into v_credit from atum.cloud_wallet_compute_credits where owner = p_owner for update;
  if not found or v_credit.available_seconds - v_credit.held_seconds - v_credit.used_seconds < p_compute_seconds then
    return atum_private.cloud_admission_refused(p_key, v_fp,
      atum_private.cloud_admission_wallet_waits(p_owner, p_ceiling, p_compute_seconds));
  end if;
  begin
    v_hold := ledger.hold(p_owner, p_ceiling, 'usage', 'cloud-admission:' || p_key);
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons', 'ledger_unknown_principal') then
      return atum_private.cloud_admission_refused(p_key, v_fp,
        atum_private.cloud_admission_wallet_waits(p_owner, p_ceiling, p_compute_seconds));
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

alter table atum.cloud_admission_reservations drop constraint cloud_admission_reservations_compute_funding_check,
  drop column compute_funding;
commit;
