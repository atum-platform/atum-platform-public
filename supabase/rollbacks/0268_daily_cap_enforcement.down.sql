-- 0268 rollback: remove daily-cap enforcement and restore exactly the bodies it replaced.
--
-- Restores 0234's atum.cloud_admission_reserve, 0158's atum.cloud_admission_model_reserve and
-- 0249's atum_private.matrix_model_destination_snapshot byte for byte from the same text their
-- migrations carry; drops the three 0268 helpers and the attribution column.  Every replacement
-- is md5-guarded, so a later change is never silently overwritten.  A repeated rollback is a
-- no-op once the predecessors are in place.
--
-- Refusals, all before any write:
--   * `unsafe_0268_rollback` for a partial 0268 state or a body that is not exactly the one this
--     migration wrote (tamper);
--   * `0268 rollback refused: attributed Mac spend exists` while any reservation carries an
--     agent_principal.  Dropping the column would discard attribution the cap counted; finish the
--     rollback only after the attribution rows are gone or Slice 2 is reverted first.
--
-- Forward migration: supabase/migrations/0268_daily_cap_enforcement.sql.
begin;
-- Same bound as the up: a rollback racing a long admission fails fast instead of waiting on DDL.
set local lock_timeout = '10s';

do $rollback$
declare
  v_spend boolean := to_regprocedure('atum_private.matrix_model_daily_spend(uuid,date)') is not null;
  v_cap boolean := to_regprocedure('atum_private.matrix_model_daily_cap(uuid,uuid)') is not null;
  v_refusal boolean := to_regprocedure('atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date)') is not null;
  v_column boolean := exists(select 1 from information_schema.columns where table_schema = 'atum'
    and table_name = 'owner_managed_reservations' and column_name = 'agent_principal');
  v_installed integer;
  actual text;
begin
  v_installed := v_spend::integer + v_cap::integer + v_refusal::integer + v_column::integer;
  if v_installed = 0 then
    select md5(prosrc) into actual from pg_proc
      where oid = 'atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)'::regprocedure;
    if actual is distinct from '9b6097b50769295ae16eedb7dc102f32' then
      raise exception 'unsafe_0268_rollback: rolled-back reserve body changed (%)', coalesce(actual, 'missing');
    end if;
    select md5(prosrc) into actual from pg_proc
      where oid = 'atum.cloud_admission_model_reserve(uuid,text,text,bigint)'::regprocedure;
    if actual is distinct from '678ec2bee1e16971c402cc01728660a9' then
      raise exception 'unsafe_0268_rollback: rolled-back model reserve body changed (%)', coalesce(actual, 'missing');
    end if;
    select md5(prosrc) into actual from pg_proc
      where oid = 'atum_private.matrix_model_destination_snapshot(uuid,uuid)'::regprocedure;
    if actual is distinct from 'e206c644f565c0fdad820b796e6aaeba' then
      raise exception 'unsafe_0268_rollback: rolled-back snapshot body changed (%)', coalesce(actual, 'missing');
    end if;
    return;
  end if;
  if v_installed <> 4 then
    raise exception 'unsafe_0268_rollback: partial 0268 state';
  end if;

  select md5(prosrc) into actual from pg_proc
    where oid = 'atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)'::regprocedure;
  if actual is distinct from '698abe1934a5e708094e687cdbcf019d' then
    raise exception 'unsafe_0268_rollback: current reserve body changed (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum.cloud_admission_model_reserve(uuid,text,text,bigint)'::regprocedure;
  if actual is distinct from '0d71afc75acbf063cf2879cdb58636c2' then
    raise exception 'unsafe_0268_rollback: current model reserve body changed (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_destination_snapshot(uuid,uuid)'::regprocedure;
  if actual is distinct from 'cf13d374cdf136feea4dc72a820b9343' then
    raise exception 'unsafe_0268_rollback: current snapshot body changed (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_daily_spend(uuid,date)'::regprocedure;
  if actual is distinct from 'ff566c7fe1787c19d8b2e83f647da3e0' then
    raise exception 'unsafe_0268_rollback: spend helper changed (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_daily_cap(uuid,uuid)'::regprocedure;
  if actual is distinct from '3e3d917f7f5906ac4b3e7d07b056a618' then
    raise exception 'unsafe_0268_rollback: cap helper changed (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date)'::regprocedure;
  if actual is distinct from '9eaeb24bf2aaf02b37e493e9ede13986' then
    raise exception 'unsafe_0268_rollback: refusal helper changed (%)', coalesce(actual, 'missing');
  end if;
  if exists(select 1 from atum.owner_managed_reservations where agent_principal is not null) then
    raise exception '0268 rollback refused: attributed Mac spend exists';
  end if;
end
$rollback$;

-- 0249's snapshot, verbatim.
create or replace function atum_private.matrix_model_destination_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare mp atum_private.matrix_model_policy; st atum_private.matrix_model_destination_state;
  rec atum_private.matrix_model_catalog; choices jsonb; cap bigint; today date; day_start timestamptz;
  used_micro numeric; used bigint; spend_state text;
begin
  perform atum_private.matrix_model_owned_agent(p_owner,p_agent);
  select * into mp from atum_private.matrix_model_policy where singleton for share;
  if not found then raise exception 'unavailable'; end if;
  select * into rec from atum_private.matrix_model_catalog where alias=mp.default_alias and active for share;
  if not found then raise exception 'unavailable'; end if;
  select * into st from atum_private.matrix_model_destination_state where owner=p_owner and agent=p_agent;

  select coalesce(jsonb_agg(item order by ord,dest),'[]'::jsonb) into choices from (
    select 0 ord,'cloud' dest,jsonb_build_object('destination','cloud','source','atum',
      'model',c.model,'effort',c.effort) item
    from atum_private.matrix_model_choices c
    join atum_private.matrix_model_catalog k on k.alias=c.model and k.active
    where c.owner=p_owner and c.agent=p_agent
    union all
    select 1,d.destination,jsonb_build_object('destination',d.destination,'source',d.source,
      'model',d.model,'effort',d.effort)
    from atum_private.matrix_model_destination_choices d
    join atum_private.device_services s on s.owner_principal=d.owner and s.state='active'
      and 'mac:'||s.device_service_id::text=d.destination
    left join atum_private.matrix_model_catalog k on d.source='atum' and k.alias=d.model and k.active
    where d.owner=p_owner and d.agent=p_agent
      and (d.source<>'atum' or (k.alias is not null and k.efforts @> jsonb_build_array(d.effort)))
  ) rows;

  cap:=coalesce(st.daily_protons,200000);
  today:=(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  day_start:=today::timestamp at time zone 'Asia/Ho_Chi_Minh';
  -- A reservation lives at most 24 h, so one created before the previous day cannot hold a call today.
  select coalesce(sum(m.charged_micro_protons),0) into used_micro
  from atum.cloud_admission_reservations r
  join atum.cloud_admission_model_calls m on m.reservation=r.id
  where r.owner=p_owner and r.agent=p_agent and r.created_at>=day_start-interval '1 day'
    and m.created_at>=day_start and m.created_at<day_start+interval '1 day';
  used:=ceil(used_micro/1000000)::bigint;
  spend_state:=case when cap=0 then 'normal' when used>=cap then 'exhausted'
    when used*100>=cap*80 then 'warning' else 'normal' end;

  return jsonb_build_object(
    'profile','atum.model-choice/1.3','agentPrincipal',p_agent,
    'revision',coalesce(st.revision,0),'policyDigest',mp.policy_digest,
    'recommended',jsonb_build_object('source','atum','model',rec.alias,'effort',rec.default_effort),
    'choices',choices,
    'dailyCap',jsonb_build_object('dailyProtons',cap,'timeZone','Asia/Ho_Chi_Minh',
      'warningPercent',80,'counts','atum_billed_only'),
    'spend',jsonb_build_object('day',to_char(today,'YYYY-MM-DD'),'usedProtons',used,'state',spend_state,
      'notice',case spend_state when 'normal' then 'none' when 'warning' then 'eighty_percent' else 'exhausted' end));
end $$;

-- 0158's model reserve, verbatim.
create or replace function atum.cloud_admission_model_reserve(p_reservation uuid, p_request_key text, p_alias text, p_ceiling bigint)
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

-- 0234's turn reserve, verbatim.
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

drop function if exists atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date);
drop function if exists atum_private.matrix_model_daily_spend(uuid,date);
drop function if exists atum_private.matrix_model_daily_cap(uuid,uuid);
alter table atum.owner_managed_reservations drop column if exists agent_principal;

commit;
