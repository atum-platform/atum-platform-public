-- OpenRouter extends the existing managed edge and Proton meter. Catalog
-- activation is separate: no existing alias, grant, wallet or route is changed.
alter table atum.owner_managed_model_aliases
  drop constraint owner_managed_model_aliases_provider_check,
  add constraint owner_managed_model_aliases_provider_check
    check (provider in ('deepseek','moonshot','openrouter')),
  add column provider_route text;
alter table atum.owner_managed_reservations add column provider_route text;
alter table atum.owner_managed_model_aliases add constraint managed_alias_gateway_route
  check (provider <> 'openrouter' or (provider_route is not null and provider_route ~ '^[a-z0-9][a-z0-9_/-]{1,100}$'));
alter table atum.owner_managed_reservations add constraint managed_reservation_gateway_route
  check (provider <> 'openrouter' or (provider_route is not null and provider_route ~ '^[a-z0-9][a-z0-9_/-]{1,100}$'));
alter table atum.owner_managed_provider_attempts add column provider_cost_usd numeric
  check (provider_cost_usd between 0 and 10000);
-- A gateway generation is evidence for only one dispatch, across all accounts.
create unique index managed_openrouter_generation_once
  on atum.owner_managed_provider_attempts(provider_request_id)
  where provider_cost_usd is not null;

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

  perform 1 from atum.owner_managed_model_control where singleton for update;
  -- A price/config update cannot interleave the funds check and pinned hold.
  perform 1 from atum_private.proton_commercial_settings where singleton for share;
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
  if not (select spending_enabled from atum_private.proton_commercial_settings where singleton)
    and issued - settled - held < quote then
    raise exception 'owner_managed_exhausted' using errcode = '22023';
  end if;

  expiry := now() + make_interval(secs => alias_row.reservation_ttl_seconds);
  insert into atum.owner_managed_reservations(
    id, grant_id, subject_id, status, quoted_microcredits,
    access_alias, alias_version, provider, provider_route, provider_model, provider_price_book_version,
    rate_cache_hit_100_picodollars, rate_cache_miss_100_picodollars,
    rate_output_100_picodollars, max_aggregate_input_tokens,
    max_aggregate_output_tokens, max_provider_calls, max_aggregate_request_bytes, expires_at
  ) values (
    reservation_id, grant_row.id, caller, 'reserved', quote,
    alias_row.access_alias, alias_row.alias_version, alias_row.provider, alias_row.provider_route,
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

  if (select spending_enabled from atum_private.proton_commercial_settings where singleton) then
    perform 1 from atum_private.proton_wallets where user_id=caller for update;
    if not found then raise exception 'owner_managed_exhausted' using errcode='22023'; end if;
    if (select w.balance_protons-atum_private.proton_held(caller) <
        atum_private.proton_charge(quote,s.usd_vnd_rate,s.ai_markup_bps)
      from atum_private.proton_wallets w cross join atum_private.proton_commercial_settings s
      where w.user_id=caller and s.singleton) then
      raise exception 'owner_managed_exhausted' using errcode='22023';
    end if;
    insert into atum_private.proton_usage_holds(reservation_id,user_id,usd_vnd_rate,markup_bps,pricing_version,held_protons)
      select reservation_id,caller,usd_vnd_rate,ai_markup_bps,pricing_version,
        atum_private.proton_charge(quote,usd_vnd_rate,ai_markup_bps)
      from atum_private.proton_commercial_settings where singleton;
  end if;
  return jsonb_build_object(
    'reservation_id' , reservation_id,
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

create or replace function atum.authorize_owner_managed_provider_call_v0104(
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
  proton_hold atum_private.proton_usage_holds%rowtype;
  proton_available numeric;
  proton_quote numeric;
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

  select * into proton_hold from atum_private.proton_usage_holds where reservation_id=target_reservation_id;

  -- Per-call size cap. This is the only remaining "limit exceeded" outcome.
  if target_request_bytes is null
    or target_request_bytes not between 1 and reservation_row.max_aggregate_request_bytes then
    raise exception 'owner_managed_provider_limit_exceeded' using errcode = '22023';
  end if;

  -- Completed calls use actual provider evidence. Wallet-backed in-flight
  -- estimates budget one token per serialized byte plus 4096 framing tokens
  -- and the full output cap. Legacy estimates retain their old semantics.
  select count(*)::integer,
    coalesce(sum(case
      when status = 'completed' and reservation_row.provider = 'openrouter' then ceil(provider_cost_usd * 1000000)::bigint
      when status = 'completed' then
        (coalesce(prompt_cache_hit_tokens, 0) * reservation_row.rate_cache_hit_100_picodollars
          + coalesce(prompt_cache_miss_tokens, 0) * reservation_row.rate_cache_miss_100_picodollars
          + coalesce(completion_tokens, 0) * reservation_row.rate_output_100_picodollars
          + 9999) / 10000
      when status = 'authorized' then
        (((case when proton_hold.reservation_id is not null then request_bytes::bigint+4096 else ceil(request_bytes / 2.0)::bigint end) * reservation_row.rate_cache_miss_100_picodollars
          + reservation_row.max_aggregate_output_tokens::bigint * reservation_row.rate_output_100_picodollars)
          + 9999) / 10000
      else 0
    end), 0)
    into call_count, accrued
  from atum.owner_managed_provider_attempts
  where reservation_id = reservation_row.id;

  estimate := (((case when proton_hold.reservation_id is not null then target_request_bytes::bigint+4096 else ceil(target_request_bytes / 2.0)::bigint end) * reservation_row.rate_cache_miss_100_picodollars
    + reservation_row.max_aggregate_output_tokens::bigint * reservation_row.rate_output_100_picodollars)
    + 9999) / 10000;

  select coalesce(sum(issued_delta), 0), coalesce(sum(settled_delta), 0), coalesce(sum(held_delta), 0)
    into issued, settled, held
  from atum.owner_managed_allowance_events
  where grant_id = reservation_row.grant_id;

  -- This reservation's own hold is spendable by this turn; other holds are not.
  available := issued - settled - held + reservation_row.quoted_microcredits - accrued;
  if proton_hold.reservation_id is null and available < estimate then
    raise exception 'owner_managed_exhausted' using errcode = '22023';
  end if;

  if proton_hold.reservation_id is not null then
    select balance_protons-atum_private.proton_held(target_subject_id,target_reservation_id)
      into proton_available from atum_private.proton_wallets where user_id=target_subject_id for update;
    proton_quote:=atum_private.proton_charge(accrued+estimate,proton_hold.usd_vnd_rate,proton_hold.markup_bps);
    if proton_available < proton_quote then raise exception 'owner_managed_exhausted' using errcode='22023'; end if;
    update atum_private.proton_usage_holds set held_protons=proton_quote where reservation_id=target_reservation_id;
    available:=floor(proton_available*10000000000/(proton_hold.usd_vnd_rate::bigint*proton_hold.markup_bps))-accrued;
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
    'provider_route', reservation_row.provider_route,
    'provider_price_book_version', reservation_row.provider_price_book_version,
    'rate_cache_miss_100_picodollars', reservation_row.rate_cache_miss_100_picodollars,
    'rate_output_100_picodollars', reservation_row.rate_output_100_picodollars,
    'max_output_tokens', reservation_row.max_aggregate_output_tokens,
    'expires_at', new_expiry,
    'accrued_microcredits', accrued,
    'estimate_microcredits', estimate,
    'available_microcredits', available
  );
end;
$$;

create or replace function atum.record_owner_managed_provider_usage(target_attempt_id uuid, payload jsonb)
returns void language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare
  a atum.owner_managed_provider_attempts%rowtype;
  r atum.owner_managed_reservations%rowtype;
  target_reservation uuid;
  gateway boolean;
  prompt_count bigint; hit_count bigint; miss_count bigint;
  output_count bigint; reasoning_count bigint; total_count bigint;
  cost numeric;
begin
  -- Same control -> grant -> reservation -> attempt ordering as financial
  -- authorization/settlement. No lock is held across provider HTTP.
  perform 1 from atum.owner_managed_model_control where singleton for update;
  select reservation_id into target_reservation from atum.owner_managed_provider_attempts where id=target_attempt_id;
  perform 1 from atum.owner_managed_grants where id=(select grant_id from atum.owner_managed_reservations where id=target_reservation) for update;
  select * into r from atum.owner_managed_reservations where id=target_reservation for update;
  select * into a from atum.owner_managed_provider_attempts where id=target_attempt_id for update;
  if a.id is null or a.status <> 'authorized' then
    raise exception 'owner_managed_provider_attempt_invalid' using errcode='22023';
  end if;
  if r.id is null or r.status <> 'dispatched' then
    raise exception 'owner_managed_reservation_invalid' using errcode='22023';
  end if;
  gateway := r.provider = 'openrouter';
  if payload is null or jsonb_typeof(payload) <> 'object' then
    raise exception 'owner_managed_provider_usage_invalid' using errcode='22023';
  end if;
  if exists(select 1 from jsonb_object_keys(payload) key where key<>all(array[
      'provider_request_id','provider_model','prompt_tokens','prompt_cache_hit_tokens',
      'prompt_cache_miss_tokens','completion_tokens','reasoning_tokens','total_tokens',
      'provider_cost_usd'
    ])) or (select count(*) from jsonb_object_keys(payload)) <> (case when gateway then 9 else 8 end)
    or (payload ? 'provider_cost_usd') <> gateway then
    raise exception 'owner_managed_provider_usage_invalid' using errcode='22023';
  end if;
  begin
    prompt_count := (payload->>'prompt_tokens')::bigint;
    hit_count := (payload->>'prompt_cache_hit_tokens')::bigint;
    miss_count := (payload->>'prompt_cache_miss_tokens')::bigint;
    output_count := (payload->>'completion_tokens')::bigint;
    reasoning_count := (payload->>'reasoning_tokens')::bigint;
    total_count := (payload->>'total_tokens')::bigint;
    if gateway then
      if jsonb_typeof(payload->'provider_cost_usd') <> 'string'
        or char_length(payload->>'provider_cost_usd') > 100
        or (payload->>'provider_cost_usd') !~ '^[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$' then
        raise exception 'invalid cost';
      end if;
      cost := (payload->>'provider_cost_usd')::numeric;
    end if;
  exception when others then
    raise exception 'owner_managed_provider_usage_invalid' using errcode='22023';
  end;
  if prompt_count is null or output_count is null or reasoning_count is null or total_count is null
    or least(prompt_count,output_count,reasoning_count,total_count)<0
    or greatest(prompt_count,output_count,reasoning_count,total_count)>1000000000
    or total_count<>prompt_count+output_count or reasoning_count>output_count
    or (gateway and (cost is null or cost < 0 or cost > 10000))
    or (not gateway and (hit_count is null or miss_count is null))
    or ((hit_count is null) <> (miss_count is null))
    or (hit_count is not null and (hit_count<0 or miss_count<0 or prompt_count<>hit_count+miss_count))
    or coalesce(char_length(payload->>'provider_request_id'),0) not between 1 and 200
    or payload->>'provider_model' is distinct from r.provider_model then
    raise exception 'owner_managed_provider_usage_invalid' using errcode='22023';
  end if;
  update atum.owner_managed_provider_attempts set status='completed',
    provider_request_id=payload->>'provider_request_id', provider_model=r.provider_model,
    prompt_tokens=prompt_count,prompt_cache_hit_tokens=hit_count,prompt_cache_miss_tokens=miss_count,
    completion_tokens=output_count,reasoning_tokens=reasoning_count,total_tokens=total_count,
    provider_cost_usd=cost,completed_at=now() where id=a.id;
end; $$;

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
  gateway_cost numeric;
  cost_count integer;
begin
  perform 1 from atum.owner_managed_model_control where singleton for update;
  perform 1 from atum.owner_managed_grants where id=(select grant_id from atum.owner_managed_reservations where id=target_reservation_id) for update;
  select * into reservation_row from atum.owner_managed_reservations where id = target_reservation_id for update;
  if reservation_row.id is null then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
  if reservation_row.status in ('settled','corrected') then
    return jsonb_build_object('state', 'settled', 'actual_microcredits', reservation_row.actual_microcredits);
  end if;
  if reservation_row.status <> 'dispatched' then
    raise exception 'owner_managed_reservation_invalid' using errcode = '22023';
  end if;
  select count(*) filter (where status = 'completed')::integer,
    count(*) filter (where status = 'authorized')::integer,
    coalesce(sum(completion_tokens) filter (where status = 'completed'), 0),
    coalesce(sum(prompt_cache_hit_tokens) filter (where status = 'completed'), 0),
    coalesce(sum(prompt_cache_miss_tokens) filter (where status = 'completed'), 0),
    sum(provider_cost_usd) filter (where status = 'completed'),
    count(provider_cost_usd) filter (where status = 'completed')::integer
    into completed, authorized, output_count, hit_count, miss_count, gateway_cost, cost_count
  from atum.owner_managed_provider_attempts where reservation_id = reservation_row.id;
  if completed < 1 or authorized > 0 or (reservation_row.provider = 'openrouter' and cost_count <> completed) then
    update atum.owner_managed_reservations set status = 'reconciliation_pending',
      reconciliation_reason = 'provider_attempt_evidence_incomplete' where id = reservation_row.id;
    return jsonb_build_object('state', 'reconciliation_pending', 'reason', 'provider_attempt_evidence_incomplete');
  end if;
  if reservation_row.provider = 'openrouter' then
    -- Round once over the whole tool turn, never once per token or cache class.
    actual := ceil(gateway_cost * 1000000)::bigint;
  else
  actual := ((hit_count * reservation_row.rate_cache_hit_100_picodollars
    + miss_count * reservation_row.rate_cache_miss_100_picodollars
    + output_count * reservation_row.rate_output_100_picodollars) + 9999) / 10000;
  end if;
  update atum.owner_managed_reservations
  set status = 'settled', actual_microcredits = actual, settled_at = now()
  where id = reservation_row.id;
  insert into atum.owner_managed_allowance_events(
    event_key, grant_id, reservation_id, event_type, settled_delta, held_delta, reason
  ) values (
    'settle:' || reservation_row.id, reservation_row.grant_id, reservation_row.id, 'settle', actual,
    -reservation_row.quoted_microcredits, 'authoritative_provider_attempts'
  );
  perform atum_private.debit_proton_reservation(target_reservation_id);
  return jsonb_build_object('state', 'settled', 'actual_microcredits', actual);
end;
$$;
