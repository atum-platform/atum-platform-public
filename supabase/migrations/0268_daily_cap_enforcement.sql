-- 0268: per-agent daily-cap enforcement, platform slice 1 (accounting and the cloud stop).
--
-- Owner-approved Atum program item 23 (D25/S18), coordinator-adopted Design C; wire contract
-- `atum.cloud-execution/1.11` and `atum.agent-home/1.7`.  This migration is §5.1 step 3 and only
-- the platform part of Slice 1:
--
--   * one `atum_private.matrix_model_daily_spend(agent, day)` helper over BOTH ledgers -- cloud
--     admission model calls and attributed Mac owner-managed provider attempts -- with held and
--     settled components, ceiled once on the Asia/Ho_Chi_Minh day;
--   * a nullable `agent_principal` on `atum.owner_managed_reservations` for attribution.  Nothing
--     writes it yet: the Mac reservation/route change and the Mac checks are Slice 2;
--   * the per-agent-per-day advisory lock (`matrix_model_daily_cap:<agent>:<day>`) taken by every
--     admission point before its sum and hold insert.  An agent principal is globally unique
--     (0132's `matrix_agents.principal`), so the key is equivalent to the design's
--     `owner:agent:day` and no owner read is needed;
--   * the cloud per-call authority in `atum.cloud_admission_model_reserve` (0158's live body) and
--     the early turn check in `atum.cloud_admission_reserve` (0234's live body);
--   * the 0249 snapshot spend, re-pointed at the helper so the state and a refusal cannot disagree.
--
-- Not in this migration: the Mac turn/call checks (Slice 2), the 80% notice (Slice 3) and the
-- routine skip (Slice 4).  A Mac turn without attribution is still uncounted, by decision.
--
-- Semantics (cloud-execution/1.11 A13/A14, model-choice/1.3):
--   * committed = held + settled.  Held is an admitted, uncharged cloud call's remaining ceiling or
--     an authorized Mac attempt's estimated cost; settled is a charged cloud call or a completed
--     Mac attempt's actual cost.  A Mac turn's `quoted_microcredits` is funding, not spend.
--   * A refusal body is `{state:'denied', reason:'daily_cap_exhausted', cap:{...}, spend:{...}}`;
--     `spend.usedProtons` is ceil(committed micro-Protons / 1,000,000) and is at least the cap.
--     It is never stored (unlike budget_exhausted): every admission re-reads the cap and the day.
--   * daily_protons = 0 short-circuits before any sum and can never refuse.
--   * The crossing call is admitted while committed was below the cap and finishes; the next call
--     or turn is refused.  Cloud and Mac calls share the lock, so at most one crossing call per
--     agent-day is admitted.
--
-- Lock order: daily_cap -> reservation row (cloud call); daily_cap -> turn key -> owner -> trial/
-- wallet (cloud turn).  Settlement, charge and expiry never take the daily lock, so there is no
-- inversion, and committed spend can only fall when they run (a charge is at most its ceiling).
--
-- Depends on 0249, 0234, 0158, 0128 and 0109.  Sits below the 0290 reserve, so the I1A lock
-- migration_max stays 0290.  Rollback: supabase/rollbacks/0268_daily_cap_enforcement.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
declare actual text;
begin
  if to_regclass('atum_private.matrix_model_destination_state') is null
    or to_regprocedure('atum.matrix_model_destination_read(uuid,uuid)') is null then
    raise exception '0268 refused: apply 0249 (model-choice/1.3 destination record) first';
  end if;
  if to_regclass('atum.owner_managed_reservations') is null
    or to_regclass('atum.owner_managed_provider_attempts') is null
    or to_regclass('atum_private.proton_usage_holds') is null
    or to_regprocedure('atum_private.proton_charge(bigint,integer,integer)') is null then
    raise exception '0268 refused: apply 0057/0109/0128 (Mac owner-managed Proton accounting) first';
  end if;
  if to_regprocedure('atum_private.matrix_model_daily_spend(uuid,date)') is not null
    or to_regprocedure('atum_private.matrix_model_daily_cap(uuid,uuid)') is not null
    or to_regprocedure('atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date)') is not null
    or exists(select 1 from information_schema.columns where table_schema = 'atum'
      and table_name = 'owner_managed_reservations' and column_name = 'agent_principal') then
    raise exception '0268 apply refused: already applied or partial 0268 state';
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)'::regprocedure;
  if actual is distinct from '9b6097b50769295ae16eedb7dc102f32' then
    raise exception '0268 apply refused: cloud_admission_reserve is not 0234''s body (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum.cloud_admission_model_reserve(uuid,text,text,bigint)'::regprocedure;
  if actual is distinct from '678ec2bee1e16971c402cc01728660a9' then
    raise exception '0268 apply refused: cloud_admission_model_reserve is not 0158''s body (%)', coalesce(actual, 'missing');
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_destination_snapshot(uuid,uuid)'::regprocedure;
  if actual is distinct from 'e206c644f565c0fdad820b796e6aaeba' then
    raise exception '0268 apply refused: matrix_model_destination_snapshot is not 0249''s body (%)', coalesce(actual, 'missing');
  end if;
end
$guard$;

-- Attribution for Mac Atum-billed spend.  Nullable for rows created before the Slice 2 desktop
-- sends it; a null row is deliberately uncounted.  The Mac-side CHECK (the agent belongs to the
-- reservation's subject) is Slice 2, where the reservation body starts carrying the principal;
-- until then only the platform's security-definer reservation path can write this column.
alter table atum.owner_managed_reservations add column agent_principal uuid references atum.principals(id);
create index owner_managed_reservations_agent_principal_idx
  on atum.owner_managed_reservations(agent_principal, created_at) where agent_principal is not null;

-- The four daily components, in micro-Protons, and the ceiled committed figure.  Cloud amounts are
-- already micro-Protons; a Mac microcredit is converted with the reservation's pinned fx/markup
-- (the same formula the Mac wallet uses) and then to micro-Protons.  Ceiling is applied ONCE over
-- the combined committed total, so a fractional cloud charge and a fractional Mac charge cannot
-- each round up into a phantom Proton.
create function atum_private.matrix_model_daily_spend(p_agent uuid, p_day date)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_start timestamptz; v_end timestamptz;
  v_cloud_settled numeric; v_cloud_held numeric; v_mac_settled numeric; v_mac_held numeric;
  v_committed numeric;
begin
  if p_agent is null or p_day is null then raise exception 'matrix_invalid'; end if;
  v_start := p_day::timestamp at time zone 'Asia/Ho_Chi_Minh';
  v_end := (p_day + 1)::timestamp at time zone 'Asia/Ho_Chi_Minh';

  select coalesce(sum(coalesce(c.charged_micro_protons, 0)), 0),
         coalesce(sum(coalesce(c.charged_micro_protons, c.ceiling_micro_protons) - coalesce(c.charged_micro_protons, 0)), 0)
    into v_cloud_settled, v_cloud_held
  from atum.cloud_admission_model_calls c
  join atum.cloud_admission_reservations r on r.id = c.reservation
  where r.agent = p_agent and c.created_at >= v_start and c.created_at < v_end;

  -- Authorization time is the day key, matching the cloud call's created_at: an attempt authorized
  -- at 23:59:59.999 finishes in the old day; one at 00:00:00.000 belongs to the new day.
  select coalesce(sum(case when a.status = 'completed' then
             atum_private.proton_charge(
               case when r.provider = 'openrouter'
                 then ceil(coalesce(a.provider_cost_usd, 0) * 1000000)::bigint
                 else ((coalesce(a.prompt_cache_hit_tokens, 0) * r.rate_cache_hit_100_picodollars
                   + coalesce(a.prompt_cache_miss_tokens, 0) * r.rate_cache_miss_100_picodollars
                   + coalesce(a.completion_tokens, 0) * r.rate_output_100_picodollars) + 9999) / 10000 end,
               h.usd_vnd_rate, h.markup_bps) * 1000000
           else 0 end), 0),
         coalesce(sum(case when a.status = 'authorized' then
             atum_private.proton_charge(
               (((a.request_bytes::bigint + 4096) * r.rate_cache_miss_100_picodollars
                 + r.max_aggregate_output_tokens::bigint * r.rate_output_100_picodollars) + 9999) / 10000,
               h.usd_vnd_rate, h.markup_bps) * 1000000
           else 0 end), 0)
    into v_mac_settled, v_mac_held
  from atum.owner_managed_provider_attempts a
  join atum.owner_managed_reservations r on r.id = a.reservation_id
  join atum_private.proton_usage_holds h on h.reservation_id = r.id
  where r.agent_principal = p_agent and a.created_at >= v_start and a.created_at < v_end;

  v_committed := v_cloud_settled + v_cloud_held + v_mac_settled + v_mac_held;
  return jsonb_build_object(
    'day', to_char(p_day, 'YYYY-MM-DD'),
    'cloudSettledMicroProtons', v_cloud_settled,
    'cloudHeldMicroProtons', v_cloud_held,
    'macSettledMicroProtons', v_mac_settled,
    'macHeldMicroProtons', v_mac_held,
    'settledMicroProtons', v_cloud_settled + v_mac_settled,
    'heldMicroProtons', v_cloud_held + v_mac_held,
    'committedMicroProtons', v_committed,
    'usedProtons', ceil(v_committed / 1000000)::bigint);
end
$$;

create function atum_private.matrix_model_daily_cap(p_owner uuid, p_agent uuid)
returns bigint language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select coalesce((select daily_protons from atum_private.matrix_model_destination_state
    where owner = p_owner and agent = p_agent), 200000)::bigint
$$;

-- The 1.11 refusal facts, or null when this agent-day may still admit.  Cap 0 short-circuits before
-- any ledger read.  The caller must hold the per-agent/day lock; a refusal itself is never stored.
create function atum_private.matrix_model_daily_cap_refusal(p_owner uuid, p_agent uuid, p_day date)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare v_cap bigint; v_used bigint;
begin
  v_cap := atum_private.matrix_model_daily_cap(p_owner, p_agent);
  if v_cap = 0 then return null; end if;
  v_used := (atum_private.matrix_model_daily_spend(p_agent, p_day)->>'usedProtons')::bigint;
  if v_used < v_cap then return null; end if;
  return jsonb_build_object('state', 'denied', 'reason', 'daily_cap_exhausted',
    'cap', jsonb_build_object('dailyProtons', v_cap, 'timeZone', 'Asia/Ho_Chi_Minh',
      'warningPercent', 80, 'counts', 'atum_billed_only'),
    'spend', jsonb_build_object('day', to_char(p_day, 'YYYY-MM-DD'), 'usedProtons', v_used));
end
$$;

revoke all on function atum_private.matrix_model_daily_spend(uuid,date),
  atum_private.matrix_model_daily_cap(uuid,uuid),
  atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- 0249's snapshot, with only its spend block replaced by the shared helper.
create or replace function atum_private.matrix_model_destination_snapshot(p_owner uuid,p_agent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$

declare mp atum_private.matrix_model_policy; st atum_private.matrix_model_destination_state;
  rec atum_private.matrix_model_catalog; choices jsonb; cap bigint; today date;
  used bigint; spend_state text;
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
  -- 0268: one daily-spend helper for the snapshot and every admission.  It sums both ledgers --
  -- cloud model calls and attributed Mac provider attempts -- as held plus settled, ceiled once on
  -- the Ho Chi Minh day.  The value is committed spend, not a settled-only display figure; the
  -- snapshot's state therefore agrees with the refusal that the next admission would produce.
  used:=(atum_private.matrix_model_daily_spend(p_agent,today)->>'usedProtons')::bigint;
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
end 
$$;

-- 0158's per-call reserve.  The md5 guard above pins the predecessor; this is that body with the
-- daily-cap lock and the per-call authority added.
create or replace function atum.cloud_admission_model_reserve(p_reservation uuid, p_request_key text, p_alias text, p_ceiling bigint)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$

declare v_res atum.cloud_admission_reservations; v_call atum.cloud_admission_model_calls; v_used bigint; v_remaining bigint;
  v_agent uuid; v_day date; v_cap_refusal jsonb;
begin
  if p_reservation is null or p_request_key is null or length(p_request_key) not between 1 and 200
    or p_alias is null or length(p_alias) not between 1 and 200 or p_ceiling is null or p_ceiling <= 0 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  -- Daily-cap lock order: the per-agent/day advisory lock, then the reservation row.  Settlement and
  -- expiry never take the daily lock, so this order cannot invert theirs.  The agent is immutable on
  -- the reservation and is read before the lock so the key is known.
  select agent into v_agent from atum.cloud_admission_reservations where id = p_reservation;
  if v_agent is null then return jsonb_build_object('state', 'denied', 'reason', 'reservation_closed'); end if;
  v_day := (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  perform pg_advisory_xact_lock(hashtextextended('matrix_model_daily_cap:' || v_agent::text || ':' || to_char(v_day, 'YYYY-MM-DD'), 0));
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
  -- The per-call authority: an exact replay above is not a new call and is never refused, while a new
  -- call is admitted only when the agent-day's committed spend (held plus settled, both ledgers) is
  -- still below the cap.  The crossing call is admitted and finishes; the next one is refused here.
  v_cap_refusal := atum_private.matrix_model_daily_cap_refusal(v_res.owner, v_res.agent, v_day);
  if v_cap_refusal is not null then return v_cap_refusal; end if;
  select coalesce(sum(coalesce(charged_micro_protons, ceiling_micro_protons)), 0) into v_used
    from atum.cloud_admission_model_calls where reservation = p_reservation;
  v_remaining := v_res.ceiling_micro_protons - v_used;
  if p_ceiling > v_remaining then return jsonb_build_object('state', 'denied', 'reason', 'budget_exhausted'); end if;
  insert into atum.cloud_admission_model_calls(reservation, request_key, alias, ceiling_micro_protons)
    values(p_reservation, p_request_key, p_alias, p_ceiling);
  return jsonb_build_object('state', 'reserved', 'reservationId', p_reservation, 'requestKey', p_request_key,
    'alias', p_alias, 'ceilingMicroProtons', p_ceiling, 'remainingMicroProtons', v_remaining - p_ceiling);
end 
$$;

-- 0234's turn reserve.  The md5 guard above pins the predecessor; this is that body with the
-- per-agent/day lock and the non-stored early refusal added.  It does not count this turn's own
-- 20,000-Proton ceiling, so a turn admitted at 199,000 still runs and its crossing call finishes.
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
  -- 0268
  v_day date;
  v_cap_refusal jsonb;
begin
  if p_subject is null or jsonb_typeof(p_subject) <> 'object' or p_key is null or length(p_key) not between 1 and 200
    or p_ceiling is null or p_ceiling <= 0 or p_compute_seconds is null or p_compute_seconds not between 1 and 86400 then
    perform atum_private.cloud_fail('cloud_invalid');
  end if;
  -- Daily-cap lock order: the per-agent/day advisory lock, then the turn key, then the owner lock,
  -- then the trial/wallet.  Settlement and expiry never take the daily lock, so no path inverts it.
  v_day := (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  perform pg_advisory_xact_lock(hashtextextended('matrix_model_daily_cap:' || p_agent::text || ':' || to_char(v_day, 'YYYY-MM-DD'), 0));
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
  -- 0268 early turn check.  The refusal is never stored, so a cap raise admits this same turn key
  -- later and a lowered cap refuses it.  It does not count the new turn's ceiling: a turn admitted at
  -- 199,000 is allowed to run its first call; the crossing call finishes and the next call refuses.
  v_cap_refusal := atum_private.matrix_model_daily_cap_refusal(p_owner, p_agent, v_day);
  if v_cap_refusal is not null then return v_cap_refusal; end if;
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
end 
$$;

commit;
