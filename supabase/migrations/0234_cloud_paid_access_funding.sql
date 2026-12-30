-- 0234: active paid access funds a cloud turn's compute.
--
-- Plan of record: atum-app docs/plans/2026-10-17-reliability-first-program.md R11 ("Cloud funding
-- cliff"); owner decisions 16 (paid access funds cloud compute before the trial ends on
-- 2026-11-15 05:43Z) and 18 (the money guards stay: 1,800 s per turn, the per-turn Proton ceiling
-- and the group/queue caps are unchanged).  The owner has said yes to the wallet opt-in
-- (2026-10-17); the opt-in row itself is set by the operator after this migration is applied.
--
-- The cliff.  atum.cloud_admission_reserve (0215) funds a turn from one of two sources.  The
-- trial grant holds the turn's whole model ceiling and its whole compute_seconds (1,800); the
-- wallet holds the ceiling as a ledger hold and the compute seconds from
-- atum.cloud_wallet_compute_credits.  Paid access (atum.cloud_paid_access) was read by
-- atum.cloud_entitlement only: it opens the gate and funds nothing.  So the day the trial ends, or
-- the day fewer than 1,800 s of the grant remain, every cloud turn of an owner who has paid access
-- but no compute credits (today's one paying owner, paid through 2027-01-06) is denied
-- budget_exhausted, though a turn that uses a minute of compute was fundable.
--
-- What changes, in atum.cloud_admission_reserve (0215's body otherwise as it was):
--   1. Paid access funds compute.  A turn is funded by paid access when the owner has active paid
--      access (paid_through in the future), has allowed the wallet for cloud work, has no
--      compute-credits row, and the wallet holds the turn's model ceiling.  The model money is
--      still the owner's: the ceiling is held from the wallet by the one existing ledger.hold, and
--      settles or expires through the same close.  Paid hosting never enables wallet use and is
--      never free model use (cloud-execution/1 §6.2, cloud-first-use/1 §6): without the persisted
--      opt-in the answer stays budget_exhausted.  Externally the reservation is funding 'wallet'
--      (the model money's source, the only values the controller accepts), so no contract value
--      changes.  The reservation is always for the whole compute_seconds the caller asks (1,800 s
--      today), exactly as before: nothing here shortens or raises a reservation.
--   2. An owner who has a compute-credits row is metered by it.  A credits row is an explicit
--      compute budget (an operator or purchase created it); paid access does not override it.
--      This keeps 0158/0215/0217's credits behaviour byte for byte, tests included.  Paid access
--      funds compute for an owner without such a row.
--   3. Precedence.  An active trial that can fund the whole turn is first, as before.  The 0215
--      wait stays next: while the trial would fund the whole turn once the owner's other open trial
--      reservations close, the admission waits (busy) and no wallet Proton is used.  Then the
--      wallet side funds the whole turn: the credits row if the owner has one, else paid access.
--      There is never a partial reservation: a source that cannot fund the whole turn funds none of
--      it.
--   4. busy.  A paid-access refusal is busy (a wait, never stored) when the only thing in the way
--      is the owner's other open wallet reservations (the wallet would hold the ceiling once they
--      close).  The trial and credits waits are 0215's.  Everything else is the stored
--      budget_exhausted.
--   5. A trial that ends between the entitlement read and the funding choice no longer denies
--      trial_expired to an owner whose paid access is active; the admission goes on to the wallet
--      side.  Without active paid access it is denied trial_expired as before.
--
-- In atum_private.cloud_admission_close (0158's body otherwise as it was): only a reservation
-- funded by compute credits releases and uses credit seconds.  Paid access has no seconds pool:
-- the measured seconds are recorded on the reservation (settled_compute_seconds) and nowhere else.
--
-- Schema: atum.cloud_admission_reservations.compute_funding ('trial' | 'credits' | 'paid') records
-- where a reservation's compute came from; the existing rows are backfilled from funding
-- ('trial' -> 'trial', 'wallet' -> 'credits', which is what they were).  The column is kept
-- (rather than deriving the source from the owner's credits row at close time) because a credits
-- row can be created while a paid-access turn runs: the close must settle what the reservation
-- actually held, not what the owner has now.
--
-- Not changed: the per-agent task bound, the owner lock, idempotent replay and stored denials,
-- model sub-reservation, charge, settlement (0217) and expiry, atum.cloud_entitlement (R2 makes it
-- free of side effects), atum.cloud_status and every dispatch/occurrence function, which pass the
-- admission's `computeSeconds` through.  The reservation's deadline is dispatch + compute_seconds,
-- after the invocation's own 30-minute deadline that the controller honours, as before.
--
-- Deferred (not in this migration): reserving a shorter slice when a pool holds less than the
-- whole turn.  It needs the controller's turn clock to end before the reservation's; see the
-- session log.
--
-- The guard refuses anything but 0215's reserve body and 0158's close body, by md5 of their
-- source.  A later lane that changes either must rebase this migration onto its body.
-- Rollback: supabase/rollbacks/0234_cloud_paid_access_funding.down.sql.
begin;
set local lock_timeout = '5s';
do $$
begin
  -- A missing function reads as null, which is distinct from either md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)')))
      is distinct from '68059cc60474b24daf36090e52dc1cfb'
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.cloud_admission_close(atum.cloud_admission_reservations,text,text,bigint,integer)')))
      is distinct from '719baa3b782b64db960d06410c352280' then
    raise exception '0234 refused: cloud_admission_reserve is not 0215''s body or cloud_admission_close is not 0158''s';
  end if;
  if exists(select 1 from information_schema.columns where table_schema = 'atum'
      and table_name = 'cloud_admission_reservations' and column_name = 'compute_funding') then
    raise exception '0234 refused: its column already exists';
  end if;
end $$;

-- Where a reservation's compute came from.  Existing rows were funded by the trial grant or, for
-- the wallet, by compute credits: the only two sources before this migration.
alter table atum.cloud_admission_reservations add column compute_funding text;
update atum.cloud_admission_reservations set compute_funding = case funding when 'trial' then 'trial' else 'credits' end;
alter table atum.cloud_admission_reservations alter column compute_funding set not null,
  add constraint cloud_admission_reservations_compute_funding_check
    check (compute_funding in ('trial', 'credits', 'paid') and ((funding = 'trial') = (compute_funding = 'trial')));

-- 0158's close, with one change (see the header): paid access has no seconds pool to settle.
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
    if p_res.compute_funding = 'credits' then
      select * into v_credit from atum.cloud_wallet_compute_credits where owner = p_res.owner for update;
      update atum.cloud_wallet_compute_credits set held_seconds = held_seconds - p_res.compute_seconds,
        used_seconds = used_seconds + p_compute_seconds, updated_at = clock_timestamp() where owner = p_res.owner;
    end if;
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
  -- 0234
  v_paid boolean;
  v_compute text;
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
  -- 0234: active paid access, read once under the owner lock.  It funds compute only; the model
  -- ceiling still comes from the trial grant or the allowed wallet.
  v_paid := exists(select 1 from atum.cloud_paid_access where owner = p_owner and paid_through > clock_timestamp());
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
      -- 0234: the trial ended between the entitlement read and now.  Active paid access goes on to
      -- the wallet side below; without it the admission is denied as the trial's end, as before.
      if not v_paid then
        return atum_private.cloud_admission_denied(p_key, v_fp, 'trial_expired');
      end if;
      v_trial := null;
    end if;
    if v_trial.owner is not null then
      v_grant := atum_private.cloud_trial_grant(p_owner, v_trial, v_offer);
      select * into v_grant from ledger.cloud_trial_grants where id = v_grant.id for update;
      perform ledger._lock(array[v_grant.available_account, v_grant.held_account]);
      if (select balance from ledger.pgledger_accounts where id = v_grant.available_account) >= p_ceiling
        and v_grant.compute_total - v_grant.compute_held - v_grant.compute_used >= p_compute_seconds then
        perform ledger._move(gen_random_uuid(), 'cloud_admission_hold', p_key,
          array[ledger._tr(v_grant.available_account, v_grant.held_account, p_ceiling)]);
        update ledger.cloud_trial_grants set compute_held = compute_held + p_compute_seconds where id = v_grant.id;
        insert into atum.cloud_admission_reservations(owner, agent, subject, idempotency_key, fingerprint, funding, trial_grant,
          ceiling_micro_protons, compute_seconds, expires_at, compute_funding)
          values(p_owner, p_agent, p_subject, p_key, v_fp, 'trial', v_grant.id, p_ceiling, p_compute_seconds, v_deadline, 'trial')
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
  end if;
  select wallet_for_cloud into v_funding from atum.cloud_wallet_funding where owner = p_owner for share;
  if coalesce(v_funding, false) is not true then
    return atum_private.cloud_admission_denied(p_key, v_fp, 'budget_exhausted');
  end if;
  -- 0234: the wallet side funds the whole turn or none of it.  An owner with a compute-credits row
  -- is metered by it (0215, unchanged); otherwise active paid access covers the compute.
  select * into v_credit from atum.cloud_wallet_compute_credits where owner = p_owner for update;
  if found then
    if v_credit.available_seconds - v_credit.held_seconds - v_credit.used_seconds < p_compute_seconds then
      return atum_private.cloud_admission_refused(p_key, v_fp,
        atum_private.cloud_admission_wallet_waits(p_owner, p_ceiling, p_compute_seconds));
    end if;
    v_compute := 'credits';
  elsif v_paid then
    v_compute := 'paid';
  else
    -- No credits and no paid access: nothing covers the compute, and no running work of the
    -- owner's could free any (0215's wallet_waits is false without a credits row).
    return atum_private.cloud_admission_refused(p_key, v_fp, false);
  end if;
  begin
    v_hold := ledger.hold(p_owner, p_ceiling, 'usage', 'cloud-admission:' || p_key);
  exception when raise_exception then
    if sqlerrm in ('ledger_insufficient_protons', 'ledger_unknown_principal') then
      -- Busy when the owner's other open wallet reservations are the only thing in the way: the
      -- wallet would hold the ceiling once they close (credits also need their seconds back).
      return atum_private.cloud_admission_refused(p_key, v_fp,
        case when v_compute = 'credits'
          then atum_private.cloud_admission_wallet_waits(p_owner, p_ceiling, p_compute_seconds)
          else exists(select 1 from atum.cloud_admission_reservations where owner = p_owner and state = 'open' and funding = 'wallet')
            and (ledger._balances(p_owner)->>'available')::bigint
              + atum_private.cloud_admission_releasable(p_owner, 'wallet', null) >= p_ceiling
        end);
    end if;
    raise;
  end;
  if v_compute = 'credits' then
    update atum.cloud_wallet_compute_credits set held_seconds = held_seconds + p_compute_seconds, updated_at = clock_timestamp()
      where owner = p_owner;
  end if;
  if v_trial.owner is not null and v_trial.state = 'preparing' then
    update atum.cloud_trials set state = 'active', starts_at = clock_timestamp(),
      ends_at = clock_timestamp() + interval '7 days', updated_at = clock_timestamp()
      where owner = p_owner and offer_version = v_trial.offer_version returning * into v_trial;
    v_first := true;
    perform atum_private.cloud_trial_grant(p_owner, v_trial, v_offer);
  end if;
  insert into atum.cloud_admission_reservations(owner, agent, subject, idempotency_key, fingerprint, funding, wallet_hold,
    ceiling_micro_protons, compute_seconds, expires_at, compute_funding)
    values(p_owner, p_agent, p_subject, p_key, v_fp, 'wallet', (v_hold->>'hold')::uuid, p_ceiling, p_compute_seconds, v_deadline, v_compute)
    returning id into v_id;
  return jsonb_build_object('state', 'reserved', 'reservationId', v_id, 'funding', 'wallet',
    'ceilingMicroProtons', p_ceiling, 'computeSeconds', p_compute_seconds, 'firstAdmission', v_first);
end $$;

commit;
