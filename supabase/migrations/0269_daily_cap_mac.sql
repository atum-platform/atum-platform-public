-- 0269: per-agent daily-cap enforcement on the shipping Matrix Mac path.
--
-- Owner-approved Atum program item 23 (D25/S18), coordinator-adopted Design C; wire contract
-- `atum.cloud-execution/1.11`.  Revision 2 of this migration (2026-10-21) replaces the first,
-- unreleased revision, which enforced the cap on the legacy Supabase-wallet owner-managed
-- reservation path.  The Matrix desktop never reaches that path: it sends the person's MAS domain
-- bearer to the LiteLLM gateway, the gateway resolves the bearer to a Matrix human principal O,
-- and the gateway holds/settles Protons on O's `ledger.holds`.  This migration puts the cap on
-- that real path and leaves the legacy path alone.
--
-- Identity boundary (unchanged): the gateway-resolved Matrix principal O is the only owner
-- authority.  `X-Atum-Agent` is a client claim about an agent; `atum.matrix_model_hold` verifies
-- `atum.matrix_agents.owner = p_owner and principal = p_agent` (the same ownership test 0234 uses
-- for a cloud admission).  No Supabase user is converted to a Matrix principal and no new identity
-- link is created.  The legacy nullable `atum.owner_managed_reservations.agent_principal` column
-- from 0268 remains inert; nothing in this migration reads or writes it.
--
-- What this migration adds:
--   * `atum_private.matrix_model_usage_attributions`: one immutable attribution row per ledger
--     hold, `(hold, owner, agent, request_key, created_at)`, modeled on 0167's
--     `company_funding_reservations` ("the ledger hold owns the financial lifecycle; this row owns
--     its immutable audience").  The ledger hold, its amount, its settle/release lifecycle and its
--     idempotency are untouched.
--   * `atum.matrix_model_hold(owner, agent, amount, request_key)`: one transaction that takes the
--     same per-agent/day advisory lock 0268 uses, re-reads the cap, calls the unchanged
--     `ledger.hold`, and writes the attribution beside it.  A cap refusal stores nothing and holds
--     nothing; a lost-response replay returns the stored hold and is never re-refused or
--     re-attributed; a replay under a different agent or amount is a conflict, never a silent
--     re-attribution.  A ledger hold that already exists under the same key without an attribution
--     is a conflict too: a pre-existing unattributed hold is never adopted.
--   * `atum_private.matrix_model_daily_spend(uuid,date)`: 0268's helper, md5-pinned, with only its
--     Mac component replaced.  The dead legacy attempt join is gone; the Mac component now sums the
--     real attributed ledger holds: an open hold counts its amount, a settled hold counts its
--     charged amount, a released hold counts zero.  Cloud spend is unchanged.  The combined total is
--     ceiled once into `usedProtons`, so the snapshot, the cloud authority and this Mac authority
--     still agree.
--
-- Semantics (cloud-execution/1.11 A13/A14): committed = held + settled.  A call admitted while
-- committed was below the cap finishes and is charged whole; the next call is refused.  The new
-- call's own amount is not in the sum, so the crossing call is admitted and finishes.  `daily_protons`
-- = 0 short-circuits before every sum and can never refuse.  Every admission re-reads the cap and
-- the exact Asia/Ho_Chi_Minh day, so a cap edit or the day boundary re-opens admission and a refusal
-- is never stored.  The refusal is a raised `daily_cap_exhausted` whose DETAIL is 0268's
-- `{state,reason,cap,spend}` body; the gateway turns it into the frozen external
-- `atum_daily_cap_exhausted` refusal.  The legacy `owner_managed_*` Mac component is deliberately
-- not counted: nothing writes its attribution column any more, and counting a dead path would let a
-- Supabase actor's legacy-wallet spend move a Matrix owner's cap (the second S/O mismatch the first
-- revision carried).
--
-- Lock order: ownership read -> daily_cap -> ledger.op replay lock -> ledger account locks.  The
-- replay branch takes no daily lock and only the ledger's own replay lock.  Settlement, charge and
-- release never take the daily lock, so no path inverts it and committed spend can only fall when
-- they run.  A lost acknowledgment replays through the same attributed function (the gateway does
-- this), so a held charge that was committed can always be released, even after the cap changed.
--
-- Depends on 0268 (the helper, the cap and refusal helpers, and the inert attribution column),
-- 0143 (ledger.holds), 0132 (matrix_agents) and 0167 (the attribution pattern).  Sits below the
-- 0290 reserve, so the I1A lock migration_max stays 0290.
-- Rollback: supabase/rollbacks/0269_daily_cap_mac.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
declare actual text;
begin
  if to_regprocedure('atum_private.matrix_model_daily_spend(uuid,date)') is null
    or to_regprocedure('atum_private.matrix_model_daily_cap(uuid,uuid)') is null
    or to_regprocedure('atum_private.matrix_model_daily_cap_refusal(uuid,uuid,date)') is null
    or to_regclass('ledger.holds') is null
    or not exists(select 1 from information_schema.columns where table_schema = 'atum'
      and table_name = 'owner_managed_reservations' and column_name = 'agent_principal') then
    raise exception '0269 refused: apply 0268 (daily-cap accounting) first';
  end if;
  if to_regclass('atum_private.matrix_model_usage_attributions') is not null
    or to_regprocedure('atum.matrix_model_hold(uuid,uuid,bigint,text)') is not null then
    raise exception '0269 apply refused: already applied or partial 0269 state';
  end if;
  select md5(prosrc) into actual from pg_proc
    where oid = 'atum_private.matrix_model_daily_spend(uuid,date)'::regprocedure;
  if actual is distinct from 'ff566c7fe1787c19d8b2e83f647da3e0' then
    raise exception '0269 apply refused: spend helper is not 0268''s body (%)', coalesce(actual, 'missing');
  end if;
end
$guard$;

-- The ledger hold owns the money; this row owns the immutable (owner, agent, request) audience.
-- Only the security-definer hold function reads or writes it.  A hold may have at most one
-- attribution, and one owner's request key may name at most one hold (the ledger additionally
-- enforces a global (kind,key) uniqueness, which this table does not weaken).
create table atum_private.matrix_model_usage_attributions (
  hold uuid primary key references ledger.holds(id),
  owner uuid not null references atum.principals(id),
  agent uuid not null references atum.principals(id),
  request_key text not null check (length(request_key) between 1 and 200),
  created_at timestamptz not null default clock_timestamp(),
  unique (owner, request_key)
);
create index matrix_model_usage_attributions_agent_time
  on atum_private.matrix_model_usage_attributions(agent, created_at);
alter table atum_private.matrix_model_usage_attributions enable row level security;
revoke all on atum_private.matrix_model_usage_attributions
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- The atomic Mac admission.  p_owner is the gateway-resolved Matrix human principal, never a
-- client field; p_agent is the validated `X-Atum-Agent` claim; p_amount is the worst-case hold in
-- micro-Protons; p_key is the gateway's per-call idempotency key.  Order is deliberately:
-- replay, unattributed-key guard, ownership, cap, ledger hold, attribution insert.
create function atum.matrix_model_hold(p_owner uuid, p_agent uuid, p_amount bigint, p_key text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_day date;
  v_hold uuid;
  v_amount bigint;
  v_agent uuid;
  v_refusal jsonb;
  v_result jsonb;
begin
  if p_owner is null or p_agent is null or p_amount is null or p_amount <= 0
    or p_key is null or length(p_key) not between 1 and 200 then
    raise exception 'matrix_invalid' using errcode = 'P0001';
  end if;
  -- A lost-response replay returns the hold this owner+key already owns.  Bind the replay to the
  -- same agent and amount: a different agent or a different amount is a conflict, not a new hold,
  -- and a replay after the agent reached its cap is still the original hold, so a lost
  -- acknowledgment can always be released.  This branch deliberately precedes the ownership and
  -- cap reads: the attribution is the proof that this exact call created the hold.
  select a.agent, h.amount into v_agent, v_amount
  from atum_private.matrix_model_usage_attributions a
  join ledger.holds h on h.id = a.hold
  where a.owner = p_owner and a.request_key = p_key;
  if v_agent is not null then
    if v_agent <> p_agent or v_amount <> p_amount then
      raise exception 'matrix_hold_conflict' using errcode = 'P0001';
    end if;
    return ledger.hold(p_owner, p_amount, 'usage', p_key);
  end if;
  -- A hold already recorded under this key without an attribution is never adopted: it may be a
  -- pre-0269 hold, a plain ledger hold, or another owner's key.  Nothing is held or written here.
  if exists (select 1 from ledger.operations where kind = 'hold' and idempotency_key = p_key) then
    raise exception 'matrix_hold_conflict' using errcode = 'P0001';
  end if;
  -- The authenticated owner may name only one of its own agents (0234's ownership test).
  perform 1 from atum.matrix_agents where owner = p_owner and principal = p_agent;
  if not found then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;
  -- Same per-agent/day lock, key and day as the cloud authority (0268).
  v_day := (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  perform pg_advisory_xact_lock(hashtextextended('matrix_model_daily_cap:' || p_agent::text
    || ':' || to_char(v_day, 'YYYY-MM-DD'), 0));
  v_refusal := atum_private.matrix_model_daily_cap_refusal(p_owner, p_agent, v_day);
  if v_refusal is not null then
    raise exception 'daily_cap_exhausted' using errcode = 'P0001', detail = v_refusal::text;
  end if;
  -- Unchanged ledger lifecycle: spend order, balances, idempotency and the hold row are all
  -- `ledger.hold`'s.  An insufficient balance rolls this transaction back, attribution included.
  v_result := ledger.hold(p_owner, p_amount, 'usage', p_key);
  v_hold := (v_result->>'hold')::uuid;
  -- Defensive: a concurrent same-key call can replay a just-committed ledger hold before its
  -- attribution is visible to the earlier lookup.  Never attribute a hold that has an attribution
  -- under another agent; the whole transaction aborts, leaving the first call's row intact.
  if exists (select 1 from atum_private.matrix_model_usage_attributions where hold = v_hold) then
    raise exception 'matrix_hold_conflict' using errcode = 'P0001';
  end if;
  insert into atum_private.matrix_model_usage_attributions(hold, owner, agent, request_key)
    values (v_hold, p_owner, p_agent, p_key);
  return v_result;
end $$;
revoke all on function atum.matrix_model_hold(uuid,uuid,bigint,text)
  from public, anon, authenticated, service_role, atum_drive_ingress;
grant execute on function atum.matrix_model_hold(uuid,uuid,bigint,text) to ledger_service;

-- 0268's helper, md5-pinned.  Only the Mac component changes: the legacy owner-managed attempt
-- join is replaced by the attributed gateway ledger holds.  Cloud components, the signature, the
-- day key, the JSON keys and the once-only ceiling are unchanged.
create or replace function atum_private.matrix_model_daily_spend(p_agent uuid, p_day date)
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

  -- The Mac component is the real gateway ledger.  A hold opened while the call was admitted is
  -- counted at its worst case; a settled hold at the amount actually charged; a released hold at
  -- zero.  The day is the hold's creation day (the admission instant, matching the cloud call's
  -- created_at), so an attempt admitted at 23:59:59.999 HCM finishes in the old day.
  select coalesce(sum(case when h.state = 'settled' then h.charged else 0 end), 0),
         coalesce(sum(case when h.state = 'open' then h.amount else 0 end), 0)
    into v_mac_settled, v_mac_held
  from ledger.holds h
  join atum_private.matrix_model_usage_attributions a on a.hold = h.id
  where a.agent = p_agent and h.created_at >= v_start and h.created_at < v_end;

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

commit;
