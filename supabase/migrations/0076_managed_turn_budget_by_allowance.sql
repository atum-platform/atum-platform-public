-- Managed-model turns are budgeted by the account's live allowance instead of
-- the demo-era per-reservation ceilings (five provider calls, 500,000 aggregate
-- prompt tokens, 8,192 aggregate output tokens, 400,000 aggregate request
-- bytes, and a fixed five-minute lifetime). Those ceilings were sized for one
-- owner proving the ledger in 2026-08 and terminate every agentic tool turn on
-- the first real workload.
--
-- New contract:
--   * a reservation holds one conservative single-call estimate, not the
--     worst case of the whole turn;
--   * every provider call is authorized against the account's remaining
--     allowance (issued - settled - other holds - cost accrued so far in this
--     turn) plus a size-based estimate for the call itself, and fails with
--     `owner_managed_exhausted` when the account cannot fund it;
--   * a call slides the reservation expiry forward so a long tool turn stays
--     alive as long as calls keep arriving within the alias TTL;
--   * settlement bills authoritative provider usage even when it exceeds the
--     initial hold; the ledger identities (remaining = issued - settled - held)
--     are unchanged because the settle event still releases exactly the hold;
--   * per-call request-byte and per-call output-token caps remain; the only
--     remaining `owner_managed_provider_limit_exceeded` is an oversized single
--     request;
--   * operators can set an exact per-account allowance (an append-only
--     `adjust` ledger event), and accounts can read their own recent turns.
--
-- Legacy alias columns `max_provider_calls`, `max_aggregate_input_tokens` and
-- `max_aggregate_request_bytes` stay in place as immutable reservation
-- snapshots but are no longer enforced. `max_aggregate_output_tokens` is now
-- the per-call output cap. No row in any allowance table is modified here.

-- 1. Ledger shape -----------------------------------------------------------

alter table atum.owner_managed_grants
  drop constraint owner_managed_grants_issued_microcredits_check,
  add constraint owner_managed_grants_issued_microcredits_check
    check (issued_microcredits between 1 and 10000000000);

alter table atum.owner_managed_allowance_events
  drop constraint owner_managed_allowance_events_check,
  add constraint owner_managed_allowance_events_check check (
    (event_type = 'issue' and issued_delta between 1 and 10000000000
      and settled_delta = 0 and held_delta = 0 and reservation_id is null)
    or (event_type = 'adjust' and issued_delta <> 0
      and issued_delta between -10000000000 and 10000000000
      and settled_delta = 0 and held_delta = 0 and reservation_id is null)
    or (event_type = 'hold' and issued_delta = 0 and settled_delta = 0
      and held_delta > 0 and reservation_id is not null)
    or (event_type = 'settle' and issued_delta = 0 and settled_delta >= 0
      and held_delta < 0 and reservation_id is not null)
    or (event_type = 'release' and issued_delta = 0 and settled_delta = 0
      and held_delta < 0 and reservation_id is not null)
    or (event_type = 'correction' and issued_delta = 0 and settled_delta >= 0
      and held_delta < 0 and reservation_id is not null)
  );

alter table atum.owner_managed_allowance_events
  drop constraint owner_managed_allowance_events_event_type_check,
  add constraint owner_managed_allowance_events_event_type_check
    check (event_type in ('issue', 'adjust', 'hold', 'settle', 'release', 'correction'));

alter table atum.owner_managed_provider_attempts
  drop constraint owner_managed_provider_attempts_call_index_check,
  add constraint owner_managed_provider_attempts_call_index_check
    check (call_index >= 1);

comment on column atum.owner_managed_model_aliases.max_provider_calls is
  'Legacy (pre-0076) per-reservation call ceiling. Snapshotted, not enforced.';
comment on column atum.owner_managed_model_aliases.max_aggregate_input_tokens is
  'Legacy (pre-0076) per-reservation prompt-token ceiling. Snapshotted, not enforced.';
comment on column atum.owner_managed_model_aliases.max_aggregate_request_bytes is
  'Since 0076: per-call serialized request byte cap.';
comment on column atum.owner_managed_model_aliases.max_aggregate_output_tokens is
  'Since 0076: per-call output token cap.';

-- 2. Hold estimate -----------------------------------------------------------

-- One conservative single-call estimate: 32,000 cache-miss prompt tokens plus
-- the full per-call output cap at the alias rates. Rates are in hundredths of
-- a picodollar per token, so /10000 yields microcredits (micro-USD), rounded up.
create function atum.owner_managed_turn_hold_microcredits(
  rate_cache_miss_100_picodollars bigint,
  rate_output_100_picodollars bigint,
  max_output_tokens_per_call integer
)
returns bigint
language sql
immutable
set search_path = ''
as $$
  select ((32000::bigint * rate_cache_miss_100_picodollars
    + max_output_tokens_per_call::bigint * rate_output_100_picodollars) + 9999) / 10000;
$$;

revoke all on function atum.owner_managed_turn_hold_microcredits(bigint, bigint, integer)
  from public, anon, authenticated, service_role;

-- 3. Reservation -------------------------------------------------------------

create or replace function atum.reserve_owner_managed_alias_v0066(target_access_alias text)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  caller uuid := (select auth.uid());
  control atum.owner_managed_model_control%rowtype;
  alias_row atum.owner_managed_model_aliases%rowtype;
  grant_row atum.owner_managed_grants%rowtype;
  grant_id uuid;
  reservation_id uuid := gen_random_uuid();
  claim_id uuid := gen_random_uuid();
  issued bigint;
  settled bigint;
  held bigint;
  quote bigint;
  expiry timestamptz;
  stale record;
begin
  if caller is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;

  if not atum.public_managed_subject_eligible(caller) then
    raise exception 'owner_managed_denied' using errcode = '42501';
  end if;

  select * into alias_row
  from atum.owner_managed_model_aliases
  where access_alias = target_access_alias and enabled
  for update;
  if alias_row.access_alias is null then
    raise exception 'owner_managed_alias_unavailable' using errcode = '22023';
  end if;

  select * into control from atum.owner_managed_model_control where singleton for update;
  if not control.dispatch_enabled then
    raise exception 'owner_managed_kill_switch' using errcode = '55000';
  end if;

  grant_id := atum.ensure_public_managed_grant();
  if grant_id is null then
    raise exception 'owner_managed_denied' using errcode = '42501';
  end if;
  select * into grant_row from atum.owner_managed_grants where id = grant_id for update;

  insert into atum.owner_managed_allowance_events(
    event_key, grant_id, reservation_id, event_type, held_delta, reason
  )
  select 'release:' || reservation.id, reservation.grant_id, reservation.id,
    'release', -reservation.quoted_microcredits, 'undispatched_reservation_expired'
  from atum.owner_managed_reservations reservation
  where reservation.grant_id = grant_row.id
    and reservation.status = 'reserved'
    and reservation.expires_at <= now()
  on conflict (event_key) do nothing;

  update atum.owner_managed_dispatch_claims claim
  set revoked_at = now()
  from atum.owner_managed_reservations reservation
  where claim.reservation_id = reservation.id
    and reservation.grant_id = grant_row.id
    and reservation.status = 'reserved'
    and reservation.expires_at <= now()
    and claim.consumed_at is null;

  update atum.owner_managed_reservations reservation
  set status = 'expired'
  where reservation.grant_id = grant_row.id
    and reservation.status = 'reserved'
    and reservation.expires_at <= now();

  for stale in
    select reservation.id
    from atum.owner_managed_reservations reservation
    where reservation.grant_id = grant_row.id
      and reservation.status = 'dispatched'
      and reservation.expires_at <= now()
    for update
  loop
    if exists(
      select 1 from atum.owner_managed_provider_attempts attempt
      where attempt.reservation_id = stale.id and attempt.status = 'completed'
    ) and not exists(
      select 1 from atum.owner_managed_provider_attempts attempt
      where attempt.reservation_id = stale.id and attempt.status = 'authorized'
    ) then
      perform atum.settle_owner_managed_provider_run(stale.id);
    elsif exists(
      select 1 from atum.owner_managed_provider_attempts attempt
      where attempt.reservation_id = stale.id
    ) and not exists(
      select 1 from atum.owner_managed_provider_attempts attempt
      where attempt.reservation_id = stale.id and attempt.status <> 'voided'
    ) then
      insert into atum.owner_managed_allowance_events(
        event_key, grant_id, reservation_id, event_type, held_delta, reason
      )
      select 'release-unbilled:' || reservation.id, reservation.grant_id,
        reservation.id, 'release', -reservation.quoted_microcredits,
        'dispatched_reservation_had_only_unbilled_attempts'
      from atum.owner_managed_reservations reservation
      where reservation.id = stale.id
      on conflict (event_key) do nothing;
      update atum.owner_managed_reservations
      set status = 'expired', actual_microcredits = 0,
        reconciliation_reason = 'dispatched_reservation_had_only_unbilled_attempts'
      where id = stale.id;
    else
      update atum.owner_managed_reservations
      set status = 'reconciliation_pending',
        reconciliation_reason = 'dispatched_reservation_expired'
      where id = stale.id;
    end if;
  end loop;

  if exists(
    select 1 from atum.owner_managed_reservations reservation
    where reservation.grant_id = grant_row.id and reservation.status = 'reconciliation_pending'
  ) then
    return jsonb_build_object('state', 'reconciliation_pending');
  end if;
  if exists(
    select 1 from atum.owner_managed_reservations reservation
    where reservation.grant_id = grant_row.id and reservation.status in ('reserved', 'dispatched')
  ) then
    raise exception 'owner_managed_reservation_active' using errcode = '55000';
  end if;

  quote := atum.owner_managed_turn_hold_microcredits(
    alias_row.rate_cache_miss_100_picodollars,
    alias_row.rate_output_100_picodollars,
    alias_row.max_aggregate_output_tokens
  );
  if quote > 1000000 then
    raise exception 'owner_managed_quote_too_large' using errcode = '22023';
  end if;

  select coalesce(sum(issued_delta), 0), coalesce(sum(settled_delta), 0), coalesce(sum(held_delta), 0)
    into issued, settled, held
  from atum.owner_managed_allowance_events allowance_event
  where allowance_event.grant_id = grant_row.id;
  if issued - settled - held < quote then
    raise exception 'owner_managed_exhausted' using errcode = '22023';
  end if;

  expiry := now() + make_interval(secs => alias_row.reservation_ttl_seconds);
  insert into atum.owner_managed_reservations(
    id, grant_id, subject_id, status, quoted_microcredits,
    access_alias, alias_version, provider, provider_model, provider_price_book_version,
    rate_cache_hit_100_picodollars, rate_cache_miss_100_picodollars,
    rate_output_100_picodollars, max_aggregate_input_tokens,
    max_aggregate_output_tokens, max_provider_calls, max_aggregate_request_bytes, expires_at
  ) values (
    reservation_id, grant_row.id, caller, 'reserved', quote,
    alias_row.access_alias, alias_row.alias_version, alias_row.provider,
    alias_row.provider_model, alias_row.provider_price_book_version,
    alias_row.rate_cache_hit_100_picodollars, alias_row.rate_cache_miss_100_picodollars,
    alias_row.rate_output_100_picodollars, alias_row.max_aggregate_input_tokens,
    alias_row.max_aggregate_output_tokens, alias_row.max_provider_calls,
    alias_row.max_aggregate_request_bytes, expiry
  );
  insert into atum.owner_managed_allowance_events(
    event_key, grant_id, reservation_id, event_type, held_delta, reason
  ) values (
    'hold:' || reservation_id, grant_row.id, reservation_id,
    'hold', quote, 'pre_dispatch_reservation'
  );
  insert into atum.owner_managed_dispatch_claims(
    id, reservation_id, subject_id, purpose, audience,
    access_alias, alias_version, provider_model, provider_price_book_version,
    max_aggregate_input_tokens, max_aggregate_output_tokens, max_provider_calls,
    max_aggregate_request_bytes, expires_at
  ) values (
    claim_id, reservation_id, caller, 'owner_managed_model_dispatch',
    'atum_managed_model_edge', alias_row.access_alias, alias_row.alias_version,
    alias_row.provider_model, alias_row.provider_price_book_version,
    alias_row.max_aggregate_input_tokens, alias_row.max_aggregate_output_tokens,
    alias_row.max_provider_calls, alias_row.max_aggregate_request_bytes, expiry
  );

  return jsonb_build_object(
    'reservation_id', reservation_id,
    'claim_id', claim_id,
    'expires_at', expiry,
    'access_alias', alias_row.access_alias,
    'display_name', alias_row.display_name,
    'display_version', alias_row.display_version,
    'alias_version', alias_row.alias_version,
    'provider', alias_row.provider,
    'provider_model', alias_row.provider_model,
    'provider_price_book_version', alias_row.provider_price_book_version,
    'quoted_microcredits', quote,
    'max_output_tokens_per_call', alias_row.max_aggregate_output_tokens,
    'max_request_bytes_per_call', alias_row.max_aggregate_request_bytes
  );
end;
$$;

-- 4. Per-call authorization against live allowance ---------------------------

create or replace function atum.authorize_owner_managed_provider_call(
  target_reservation_id uuid,
  target_subject_id uuid,
  target_request_bytes integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  control atum.owner_managed_model_control%rowtype;
  reservation_row atum.owner_managed_reservations%rowtype;
  target_grant_id uuid;
  call_count integer;
  accrued bigint;
  issued bigint;
  settled bigint;
  held bigint;
  available bigint;
  estimate bigint;
  ttl_seconds integer;
  new_expiry timestamptz;
  attempt_id uuid := gen_random_uuid();
begin
  select * into control from atum.owner_managed_model_control where singleton for update;
  if not control.dispatch_enabled then
    raise exception 'owner_managed_kill_switch' using errcode = '55000';
  end if;
  if target_subject_id is null then
    raise exception 'owner_managed_denied' using errcode = '42501';
  end if;
  -- Lock the grant before the reservation, in the same order as reservation
  -- creation, so an allowance adjustment cannot interleave between the ledger
  -- sum below and the attempt insert.
  select grant_id into target_grant_id
  from atum.owner_managed_reservations
  where id = target_reservation_id;
  if target_grant_id is null then
    raise exception 'owner_managed_reservation_invalid' using errcode = '22023';
  end if;
  perform 1 from atum.owner_managed_grants where id = target_grant_id for update;
  select * into reservation_row
  from atum.owner_managed_reservations
  where id = target_reservation_id
  for update;
  if reservation_row.id is null
    or reservation_row.subject_id <> target_subject_id
    or reservation_row.status <> 'dispatched'
    or reservation_row.expires_at <= now() then
    raise exception 'owner_managed_reservation_invalid' using errcode = '22023';
  end if;
  if not exists (
    select 1 from atum.owner_managed_grants grant_row
    where grant_row.id = reservation_row.grant_id and grant_row.status = 'active'
  ) or not atum.public_managed_subject_eligible(target_subject_id) then
    raise exception 'owner_managed_denied' using errcode = '42501';
  end if;

  -- Per-call size cap. This is the only remaining "limit exceeded" outcome.
  if target_request_bytes is null
    or target_request_bytes not between 1 and reservation_row.max_aggregate_request_bytes then
    raise exception 'owner_managed_provider_limit_exceeded' using errcode = '22023';
  end if;

  -- Cost already committed by this turn: completed calls at their actual usage
  -- and pinned rates, plus the estimate of every call still in flight
  -- (authorized, provider not yet answered), so pipelined requests cannot each
  -- pass the check on their own. The estimate for one call is one cache-miss
  -- token per two request bytes plus the full per-call output cap. Tokenizers
  -- can exceed that for dense multibyte text, so a turn may overdraft by at most
  -- one call's underestimate; the allowance is a wholesale-cost budget, not a
  -- hard ledger, and settlement still bills the authoritative usage.
  select count(*)::integer,
    coalesce(sum(case
      when status = 'completed' then
        (coalesce(prompt_cache_hit_tokens, 0) * reservation_row.rate_cache_hit_100_picodollars
          + coalesce(prompt_cache_miss_tokens, 0) * reservation_row.rate_cache_miss_100_picodollars
          + coalesce(completion_tokens, 0) * reservation_row.rate_output_100_picodollars
          + 9999) / 10000
      when status = 'authorized' then
        ((ceil(request_bytes / 2.0)::bigint * reservation_row.rate_cache_miss_100_picodollars
          + reservation_row.max_aggregate_output_tokens::bigint * reservation_row.rate_output_100_picodollars)
          + 9999) / 10000
      else 0
    end), 0)
    into call_count, accrued
  from atum.owner_managed_provider_attempts
  where reservation_id = reservation_row.id;

  estimate := ((ceil(target_request_bytes / 2.0)::bigint * reservation_row.rate_cache_miss_100_picodollars
    + reservation_row.max_aggregate_output_tokens::bigint * reservation_row.rate_output_100_picodollars)
    + 9999) / 10000;

  select coalesce(sum(issued_delta), 0), coalesce(sum(settled_delta), 0), coalesce(sum(held_delta), 0)
    into issued, settled, held
  from atum.owner_managed_allowance_events
  where grant_id = reservation_row.grant_id;

  -- This reservation's own hold is spendable by this turn; other holds are not.
  available := issued - settled - held + reservation_row.quoted_microcredits - accrued;
  if available < estimate then
    raise exception 'owner_managed_exhausted' using errcode = '22023';
  end if;

  select reservation_ttl_seconds into ttl_seconds
  from atum.owner_managed_model_aliases
  where access_alias = reservation_row.access_alias;
  new_expiry := greatest(reservation_row.expires_at, now() + make_interval(secs => coalesce(ttl_seconds, 300)));
  update atum.owner_managed_reservations
  set expires_at = new_expiry
  where id = reservation_row.id;

  insert into atum.owner_managed_provider_attempts(
    id, reservation_id, call_index, request_bytes, status
  ) values (
    attempt_id, reservation_row.id, call_count + 1, target_request_bytes, 'authorized'
  );
  return jsonb_build_object(
    'attempt_id', attempt_id,
    'call_index', call_count + 1,
    'access_alias', reservation_row.access_alias,
    'provider', reservation_row.provider,
    'provider_model', reservation_row.provider_model,
    'max_output_tokens', reservation_row.max_aggregate_output_tokens,
    'expires_at', new_expiry,
    'accrued_microcredits', accrued,
    'estimate_microcredits', estimate,
    'available_microcredits', available
  );
end;
$$;

-- 5. Settlement bills authoritative usage without a per-turn ceiling ----------

create or replace function atum.settle_owner_managed_provider_run(target_reservation_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  reservation_row atum.owner_managed_reservations%rowtype;
  completed integer;
  authorized integer;
  output_count bigint;
  hit_count bigint;
  miss_count bigint;
  actual bigint;
begin
  select * into reservation_row from atum.owner_managed_reservations where id = target_reservation_id for update;
  if reservation_row.status = 'settled' then
    return jsonb_build_object('state', 'settled', 'actual_microcredits', reservation_row.actual_microcredits);
  end if;
  if reservation_row.status <> 'dispatched' then
    raise exception 'owner_managed_reservation_invalid' using errcode = '22023';
  end if;
  select count(*) filter (where status = 'completed')::integer,
    count(*) filter (where status = 'authorized')::integer,
    coalesce(sum(completion_tokens) filter (where status = 'completed'), 0),
    coalesce(sum(prompt_cache_hit_tokens) filter (where status = 'completed'), 0),
    coalesce(sum(prompt_cache_miss_tokens) filter (where status = 'completed'), 0)
    into completed, authorized, output_count, hit_count, miss_count
  from atum.owner_managed_provider_attempts where reservation_id = reservation_row.id;
  if completed < 1 or authorized > 0 then
    update atum.owner_managed_reservations set status = 'reconciliation_pending',
      reconciliation_reason = 'provider_attempt_evidence_incomplete' where id = reservation_row.id;
    return jsonb_build_object('state', 'reconciliation_pending', 'reason', 'provider_attempt_evidence_incomplete');
  end if;
  actual := ((hit_count * reservation_row.rate_cache_hit_100_picodollars
    + miss_count * reservation_row.rate_cache_miss_100_picodollars
    + output_count * reservation_row.rate_output_100_picodollars) + 9999) / 10000;
  update atum.owner_managed_reservations
  set status = 'settled', actual_microcredits = actual, settled_at = now()
  where id = reservation_row.id;
  insert into atum.owner_managed_allowance_events(
    event_key, grant_id, reservation_id, event_type, settled_delta, held_delta, reason
  ) values (
    'settle:' || reservation_row.id, reservation_row.grant_id, reservation_row.id, 'settle', actual,
    -reservation_row.quoted_microcredits, 'authoritative_provider_attempts'
  );
  return jsonb_build_object('state', 'settled', 'actual_microcredits', actual);
end;
$$;

-- 6. Access state with the new hold and recent-turn facts --------------------

create or replace function atum.owner_managed_access_state_for_alias(target_access_alias text)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  control atum.owner_managed_model_control%rowtype;
  alias_row atum.owner_managed_model_aliases%rowtype;
  grant_row atum.owner_managed_grants%rowtype;
  active_grant_id uuid; issued bigint; settled bigint; held bigint;
  high_water bigint; remaining bigint; quote bigint; state text;
  last_turn record; last_24h bigint;
begin
  if (select auth.uid()) is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  select * into alias_row from atum.owner_managed_model_aliases
    where access_alias = target_access_alias and enabled;
  if alias_row.access_alias is null then
    raise exception 'owner_managed_alias_unavailable' using errcode = '22023';
  end if;
  active_grant_id := atum.ensure_public_managed_grant();
  select * into control from atum.owner_managed_model_control where singleton;
  if active_grant_id is null then
    state := coalesce(control.issuance_stop_reason, 'denied');
    return jsonb_build_object('state', state, 'access_alias', alias_row.access_alias);
  end if;
  select * into grant_row from atum.owner_managed_grants where id = active_grant_id;
  select coalesce(sum(events.issued_delta),0), coalesce(sum(events.settled_delta),0),
    coalesce(sum(events.held_delta),0)
    into issued, settled, held
    from atum.owner_managed_allowance_events events where events.grant_id = grant_row.id;
  select coalesce(max(history.running_used),0) into high_water from (
    select sum(events.settled_delta + events.held_delta) over(order by events.id) running_used
    from atum.owner_managed_allowance_events events where events.grant_id = grant_row.id
  ) history;
  remaining := issued - settled - held;
  quote := atum.owner_managed_turn_hold_microcredits(
    alias_row.rate_cache_miss_100_picodollars,
    alias_row.rate_output_100_picodollars,
    alias_row.max_aggregate_output_tokens
  );
  select reservations.actual_microcredits, reservations.settled_at,
    (select count(*) from atum.owner_managed_provider_attempts attempts
      where attempts.reservation_id = reservations.id and attempts.status = 'completed') as provider_calls
    into last_turn
    from atum.owner_managed_reservations reservations
    where reservations.grant_id = grant_row.id
      and reservations.status in ('settled', 'corrected')
      and reservations.actual_microcredits is not null
    order by reservations.settled_at desc nulls last, reservations.created_at desc
    limit 1;
  select coalesce(sum(reservations.actual_microcredits), 0) into last_24h
    from atum.owner_managed_reservations reservations
    where reservations.grant_id = grant_row.id
      and reservations.status in ('settled', 'corrected')
      and reservations.settled_at >= now() - interval '24 hours';
  if not control.dispatch_enabled then state := coalesce(control.issuance_stop_reason,'kill_switch');
  elsif exists(select 1 from atum.owner_managed_reservations reservations
    where reservations.grant_id = grant_row.id
      and reservations.status = 'reconciliation_pending') then state := 'reconciliation_pending';
  elsif remaining < quote then state := 'exhausted';
  elsif high_water*100 >= issued*90 then state := 'urgent';
  elsif high_water*100 >= issued*70 then state := 'warning';
  else state := 'ready'; end if;
  return jsonb_build_object(
    'state',state,'access_alias',alias_row.access_alias,'display_name',alias_row.display_name,
    'display_version',alias_row.display_version,'alias_version',alias_row.alias_version,
    'issued_microcredits',issued,'settled_microcredits',settled,'held_microcredits',held,
    'remaining_microcredits',remaining,'high_water_microcredits',high_water,
    'next_quote_microcredits',quote,'warning_percent',70,'urgent_percent',90,
    'last_turn_microcredits', coalesce(last_turn.actual_microcredits, 0),
    'last_turn_provider_calls', coalesce(last_turn.provider_calls, 0),
    'last_turn_at', last_turn.settled_at,
    'last_24h_microcredits', last_24h);
end;
$$;

-- 7. Operator: exact per-account allowance -----------------------------------

create function atum.set_owner_managed_grant_allowance(
  target_subject_id uuid,
  target_email text,
  target_issued_microcredits bigint,
  reason text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  subject uuid := target_subject_id;
  grant_row atum.owner_managed_grants%rowtype;
  issued bigint;
  settled bigint;
  held bigint;
  delta bigint;
begin
  if reason is null or char_length(reason) not between 3 and 500 then
    raise exception 'owner_managed_reason_invalid' using errcode = '22023';
  end if;
  if target_issued_microcredits is null
    or target_issued_microcredits not between 1 and 10000000000 then
    raise exception 'owner_managed_allowance_invalid' using errcode = '22023';
  end if;
  if (subject is null) = (nullif(trim(coalesce(target_email, '')), '') is null) then
    raise exception 'owner_managed_allowance_target_invalid' using errcode = '22023';
  end if;
  if subject is null then
    select users.id into subject
    from auth.users users
    where lower(users.email) = lower(trim(target_email))
    order by users.created_at
    limit 1;
    if subject is null then
      raise exception 'owner_managed_subject_unknown' using errcode = '22023';
    end if;
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('atum.public-managed-grant:' || subject::text, 0));

  select * into grant_row from atum.owner_managed_grants where subject_id = subject for update;
  if grant_row.id is not null and grant_row.status <> 'active' then
    raise exception 'owner_managed_grant_inactive' using errcode = '55000';
  end if;
  if grant_row.id is null then
    insert into atum.owner_managed_grants(subject_id, issued_microcredits)
    values (subject, target_issued_microcredits) returning * into grant_row;
    insert into atum.owner_managed_allowance_events(
      event_key, grant_id, event_type, issued_delta, reason
    ) values (
      'issue:' || grant_row.id, grant_row.id, 'issue', target_issued_microcredits, reason
    );
  else
    select coalesce(sum(issued_delta), 0) into issued
    from atum.owner_managed_allowance_events where grant_id = grant_row.id;
    delta := target_issued_microcredits - issued;
    if delta <> 0 then
      insert into atum.owner_managed_allowance_events(
        event_key, grant_id, event_type, issued_delta, reason
      ) values (
        'adjust:' || grant_row.id || ':' || gen_random_uuid(), grant_row.id, 'adjust', delta, reason
      );
    end if;
    update atum.owner_managed_grants
    set issued_microcredits = target_issued_microcredits
    where id = grant_row.id;
  end if;

  select coalesce(sum(issued_delta), 0), coalesce(sum(settled_delta), 0), coalesce(sum(held_delta), 0)
    into issued, settled, held
  from atum.owner_managed_allowance_events where grant_id = grant_row.id;

  return jsonb_build_object(
    'subject_id', subject,
    'grant_id', grant_row.id,
    'status', grant_row.status,
    'issued_microcredits', issued,
    'settled_microcredits', settled,
    'held_microcredits', held,
    'remaining_microcredits', issued - settled - held,
    'below_used', issued < settled + held
  );
end;
$$;

revoke all on function atum.set_owner_managed_grant_allowance(uuid, text, bigint, text)
  from public, anon, authenticated, service_role;
grant execute on function atum.set_owner_managed_grant_allowance(uuid, text, bigint, text)
  to service_role;

-- 8. Account-visible usage history -------------------------------------------

create function atum.owner_managed_usage_history(target_limit integer default 20)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  caller uuid := (select auth.uid());
  bounded integer := least(greatest(coalesce(target_limit, 20), 1), 50);
begin
  if caller is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'reservation_id', turn.id,
      'access_alias', turn.access_alias,
      'display_name', turn.display_name,
      'status', turn.status,
      'actual_microcredits', turn.actual_microcredits,
      'quoted_microcredits', turn.quoted_microcredits,
      'provider_calls', turn.provider_calls,
      'prompt_tokens', turn.prompt_tokens,
      'cache_hit_tokens', turn.cache_hit_tokens,
      'completion_tokens', turn.completion_tokens,
      'started_at', turn.created_at,
      'settled_at', turn.settled_at
    ) order by turn.created_at desc)
    from (
      select reservations.id, reservations.access_alias, aliases.display_name, reservations.status,
        reservations.actual_microcredits, reservations.quoted_microcredits,
        reservations.created_at, reservations.settled_at,
        (select count(*) from atum.owner_managed_provider_attempts attempts
          where attempts.reservation_id = reservations.id and attempts.status = 'completed') as provider_calls,
        (select coalesce(sum(attempts.prompt_tokens), 0) from atum.owner_managed_provider_attempts attempts
          where attempts.reservation_id = reservations.id and attempts.status = 'completed') as prompt_tokens,
        (select coalesce(sum(attempts.prompt_cache_hit_tokens), 0) from atum.owner_managed_provider_attempts attempts
          where attempts.reservation_id = reservations.id and attempts.status = 'completed') as cache_hit_tokens,
        (select coalesce(sum(attempts.completion_tokens), 0) from atum.owner_managed_provider_attempts attempts
          where attempts.reservation_id = reservations.id and attempts.status = 'completed') as completion_tokens
      from atum.owner_managed_reservations reservations
      left join atum.owner_managed_model_aliases aliases on aliases.access_alias = reservations.access_alias
      where reservations.subject_id = caller
      order by reservations.created_at desc
      limit bounded
    ) turn
  ), '[]'::jsonb);
end;
$$;

revoke all on function atum.owner_managed_usage_history(integer)
  from public, anon, authenticated, service_role;
grant execute on function atum.owner_managed_usage_history(integer) to authenticated;
