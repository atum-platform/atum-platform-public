-- Proton funding replaces free-model allowances. Historical tables/rows retain
-- their identities for reconciliation; no old allowance can authorize dispatch.
-- Five provider attempts per account, durable FIFO admission, idempotent request
-- identities and response recovery. No capacity lock spans provider HTTP.

comment on table atum.owner_managed_grants is
  'Account managed-usage contexts. Legacy table/IDs retained for financial history; issued_microcredits is historical, never spend authority.';
comment on table atum.owner_managed_allowance_events is
  'Immutable historical usage ledger; new hold/settlement events describe provider cost, not a free allowance. Proton wallet is sole funding authority.';
drop index atum.owner_managed_one_live_reservation_idx;
create index managed_live_reservations_by_subject on atum.owner_managed_reservations(subject_id,status);
create index managed_authorized_attempts on atum.owner_managed_provider_attempts(reservation_id) where status='authorized';
alter table atum.owner_managed_reservations add column client_request_id uuid, add column cancel_requested_at timestamptz;
create unique index managed_turn_request_once on atum.owner_managed_reservations(subject_id,client_request_id) where client_request_id is not null;

create function atum_private.ensure_managed_usage_context()
returns uuid language plpgsql security definer set search_path='' as $$
declare caller uuid:=auth.uid(); context atum.owner_managed_grants%rowtype;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  if not atum.public_managed_subject_eligible(caller) then return null; end if;
  -- Steady display reads never queue behind another account's spending.
  -- Dispatch rechecks authorization and funds under its own transaction locks.
  select * into context from atum.owner_managed_grants where subject_id=caller;
  if context.id is not null then
    if context.status<>'active' then return null; end if;
    perform atum_private.ensure_proton_wallet(caller);
    return context.id;
  end if;
  perform 1 from atum.owner_managed_model_control where singleton for update;
  select * into context from atum.owner_managed_grants where subject_id=caller for update;
  if context.id is null then
    insert into atum.owner_managed_grants(subject_id,issued_microcredits) values(caller,0) returning * into context;
  end if;
  if context.status <> 'active' then return null; end if;
  perform atum_private.ensure_proton_wallet(caller);
  return context.id;
end; $$;

create or replace function atum_private.reserve_proton_managed_turn(target_access_alias text)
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
  if not control.dispatch_enabled or not (select spending_enabled from atum_private.proton_commercial_settings where singleton) then
    raise exception 'owner_managed_kill_switch' using errcode = '55000';
  end if;

  grant_id := atum_private.ensure_managed_usage_context();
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

  -- Other turns keep independent holds. Reconciliation never freezes the account.
  quote := atum.owner_managed_turn_hold_microcredits(
    alias_row.rate_cache_miss_100_picodollars,
    alias_row.rate_output_100_picodollars,
    alias_row.max_aggregate_output_tokens
  );
  if quote > 1000000 then
    raise exception 'owner_managed_quote_too_large' using errcode = '22023';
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

  -- Queueing reserves identity, not money. The first admitted provider call
  -- atomically funds its bounded estimate. Waiting employees hold zero Protons.
  perform 1 from atum_private.proton_wallets where user_id=caller for update;
  if not found then raise exception 'insufficient_protons' using errcode='22023'; end if;
  if (select w.balance_protons-atum_private.proton_held(caller) <
      atum_private.proton_charge(quote,s.usd_vnd_rate,s.ai_markup_bps)
    from atum_private.proton_wallets w cross join atum_private.proton_commercial_settings s
    where w.user_id=caller and s.singleton) then
    raise exception 'insufficient_protons' using errcode='22023';
  end if;
  insert into atum_private.proton_usage_holds(reservation_id,user_id,usd_vnd_rate,markup_bps,pricing_version,held_protons)
    select reservation_id,caller,usd_vnd_rate,ai_markup_bps,pricing_version,
      0
    from atum_private.proton_commercial_settings where singleton;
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

create or replace function atum_private.authorize_proton_provider_attempt(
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
  available bigint;
  estimate bigint;
  ttl_seconds integer;
  new_expiry timestamptz;
  attempt_id uuid := gen_random_uuid();
begin
  select * into control from atum.owner_managed_model_control where singleton for update;
  if not control.dispatch_enabled or not (select spending_enabled from atum_private.proton_commercial_settings where singleton) then
    raise exception 'owner_managed_kill_switch' using errcode = '55000';
  end if;
  if target_subject_id is null then
    raise exception 'owner_managed_denied' using errcode = '42501';
  end if;
  -- Historical grant IDs are account usage context IDs, never funding authority.
  -- Keep the established control/context/reservation/wallet lock ordering.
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
  -- and the full output cap. Every new dispatch requires a Proton hold.
  select count(*)::integer,
    coalesce(sum(case
      when status = 'completed' and reservation_row.provider = 'openrouter' then ceil(provider_cost_usd * 1000000)::bigint
      when status = 'completed' then
        (coalesce(prompt_cache_hit_tokens, 0) * reservation_row.rate_cache_hit_100_picodollars
          + coalesce(prompt_cache_miss_tokens, 0) * reservation_row.rate_cache_miss_100_picodollars
          + coalesce(completion_tokens, 0) * reservation_row.rate_output_100_picodollars
          + 9999) / 10000
      when status = 'authorized' then
        (((request_bytes::bigint+4096) * reservation_row.rate_cache_miss_100_picodollars
          + reservation_row.max_aggregate_output_tokens::bigint * reservation_row.rate_output_100_picodollars)
          + 9999) / 10000
      else 0
    end), 0)
    into call_count, accrued
  from atum.owner_managed_provider_attempts
  where reservation_id = reservation_row.id;

  estimate := (((target_request_bytes::bigint+4096) * reservation_row.rate_cache_miss_100_picodollars
    + reservation_row.max_aggregate_output_tokens::bigint * reservation_row.rate_output_100_picodollars)
    + 9999) / 10000;

  if proton_hold.reservation_id is null then
    raise exception 'proton_hold_required' using errcode='22023';
  end if;
  -- Only actual dispatched provider attempts occupy the five account slots.
  -- Unknown attempts retain their slot until evidence or an operator correction.
  if (select count(*) from atum.owner_managed_provider_attempts a
      join atum.owner_managed_reservations r on r.id=a.reservation_id
      where r.subject_id=target_subject_id and a.status='authorized'
        and r.status in ('dispatched','reconciliation_pending')) >= 5 then
    raise exception 'managed_capacity_wait' using errcode='55000';
  end if;
  select balance_protons-atum_private.proton_held(target_subject_id,target_reservation_id)
    into proton_available from atum_private.proton_wallets where user_id=target_subject_id for update;
  proton_quote:=atum_private.proton_charge(accrued+estimate,proton_hold.usd_vnd_rate,proton_hold.markup_bps);
  if proton_available is null or proton_available < proton_quote then
    raise exception 'insufficient_protons' using errcode='22023';
  end if;
  update atum_private.proton_usage_holds set held_protons=proton_quote where reservation_id=target_reservation_id;
  available:=floor(proton_available*10000000000/(proton_hold.usd_vnd_rate::bigint*proton_hold.markup_bps))-accrued;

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


create or replace function atum.reserve_owner_managed_alias(target_access_alias text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare caller uuid:=auth.uid(); denial text;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  if not atum.public_managed_subject_eligible(caller) then raise exception 'owner_managed_denied' using errcode='42501'; end if;
  if target_access_alias is null or target_access_alias not in ('binh-minh','nguyet-thuc','nhat-thuc') then
    raise exception 'owner_managed_alias_unavailable' using errcode='22023'; end if;
  denial:=atum_private.managed_funding_denial(caller,target_access_alias);
  if denial is not null then raise exception '%',denial using errcode='42501'; end if;
  return atum_private.reserve_proton_managed_turn(target_access_alias);
end; $$;
create or replace function atum.authorize_owner_managed_provider_call(target_reservation_id uuid,target_subject_id uuid,target_request_bytes integer)
returns jsonb language plpgsql security definer set search_path='' as $$
declare alias text; denial text;
begin
  select r.access_alias into alias from atum.owner_managed_reservations r
    where r.id=target_reservation_id and r.subject_id=target_subject_id and r.cancel_requested_at is null;
  if alias is null then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
  denial:=atum_private.managed_funding_denial(target_subject_id,alias);
  if denial is not null then raise exception '%',denial using errcode='42501'; end if;
  return atum_private.authorize_proton_provider_attempt(target_reservation_id,target_subject_id,target_request_bytes);
end; $$;

create or replace function atum.owner_managed_access_state_for_alias(target_access_alias text)
returns jsonb language plpgsql volatile security definer set search_path='' as $$
declare caller uuid:=auth.uid(); denial text; alias atum.owner_managed_model_aliases%rowtype;
  wallet jsonb; next_protons numeric; state text; context_id uuid;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  if not atum.public_managed_subject_eligible(caller) then
    return jsonb_build_object('state','denied','access_alias',target_access_alias,'billing_currency','protons');
  end if;
  select * into alias from atum.owner_managed_model_aliases where access_alias=target_access_alias and enabled;
  if alias.access_alias is null then
    return jsonb_build_object('state','model_unavailable','access_alias',target_access_alias,'billing_currency','protons');
  end if;
  denial:=atum_private.managed_funding_denial(caller,target_access_alias);
  if denial is not null then return jsonb_build_object('state','denied','access_alias',target_access_alias,'billing_currency','protons','reason',denial); end if;
  context_id:=atum_private.ensure_managed_usage_context();
  if context_id is null then return jsonb_build_object('state','denied','access_alias',target_access_alias,'billing_currency','protons'); end if;
  wallet:=atum.desktop_proton_wallet(caller);
  next_protons:=atum.owner_managed_turn_hold_microcredits(alias.rate_cache_miss_100_picodollars,
    alias.rate_output_100_picodollars,alias.max_aggregate_output_tokens)::numeric*(wallet->>'ai_protons_per_usd')::numeric/1000000;
  state:=case when not (select dispatch_enabled from atum.owner_managed_model_control where singleton)
      or not (wallet->>'spending_enabled')::boolean then 'service_paused'
    when (wallet->>'available_protons')::numeric < next_protons then 'insufficient_funds' else 'ready' end;
  return jsonb_build_object('state',state,'access_alias',target_access_alias,'billing_currency','protons',
    'alias_version',alias.alias_version,'display_name',alias.display_name,'display_version',alias.display_version,
    'available_protons',wallet->'available_protons','held_protons',wallet->'held_protons','next_quote_protons',next_protons);
end; $$;

create function atum_private.managed_turn_projection(r atum.owner_managed_reservations)
returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_build_object('reservation_id',r.id,'claim_id',c.id,'expires_at',r.expires_at,
   'access_alias',r.access_alias,'alias_version',r.alias_version,'provider',r.provider,
   'provider_model',r.provider_model,'provider_price_book_version',r.provider_price_book_version,
   'quoted_microcredits',r.quoted_microcredits,'max_output_tokens_per_call',r.max_aggregate_output_tokens,
   'max_request_bytes_per_call',r.max_aggregate_request_bytes,'state',r.status)
 from atum.owner_managed_dispatch_claims c where c.reservation_id=r.id;
$$;
create table atum_private.managed_turn_cancellations (
 subject_id uuid not null references auth.users(id), request_id uuid not null,
 created_at timestamptz not null default now(), primary key(subject_id,request_id)
);
alter table atum_private.managed_turn_cancellations enable row level security;
revoke all on atum_private.managed_turn_cancellations from public,anon,authenticated,service_role;

create function atum.reserve_managed_turn(target_access_alias text,target_request_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare caller uuid:=auth.uid(); r atum.owner_managed_reservations%rowtype; result jsonb;
begin
 if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
 if target_request_id is null then raise exception 'invalid_request' using errcode='22023'; end if;
 -- Same ordering as cancellation and provider admission; a lost response never
 -- produces another turn, and an early cancellation tombstones its identity.
 perform 1 from atum.owner_managed_model_control where singleton for update;
 if exists(select 1 from atum_private.managed_turn_cancellations where subject_id=caller and request_id=target_request_id) then
  raise exception 'managed_request_cancelled' using errcode='22023';
 end if;
 select * into r from atum.owner_managed_reservations where subject_id=caller and client_request_id=target_request_id;
 if r.id is not null then
  if r.access_alias<>target_access_alias then raise exception 'managed_request_conflict' using errcode='22023'; end if;
  if not atum.public_managed_subject_eligible(caller) then raise exception 'owner_managed_denied' using errcode='42501'; end if;
  return atum_private.managed_turn_projection(r);
 end if;
 result:=atum.reserve_owner_managed_alias(target_access_alias);
 update atum.owner_managed_reservations set client_request_id=target_request_id where id=(result->>'reservation_id')::uuid;
 return result;
end; $$;

create table atum_private.managed_provider_requests (
 subject_id uuid not null references auth.users(id), request_id uuid not null,
 reservation_id uuid not null references atum.owner_managed_reservations(id),
 request_sha256 text not null check(request_sha256 ~ '^[a-f0-9]{64}$'),
 attempt_id uuid references atum.owner_managed_provider_attempts(id),
 enqueued_at timestamptz not null default clock_timestamp(),
 last_seen_at timestamptz not null default clock_timestamp(),
 response_body jsonb, response_headers jsonb,
 completed_at timestamptz, cancelled_at timestamptz,
 primary key(subject_id,request_id),
 check (response_body is null or completed_at is not null)
);
create index managed_request_queue on atum_private.managed_provider_requests(subject_id,enqueued_at) where attempt_id is null and cancelled_at is null;
create index managed_response_retention on atum_private.managed_provider_requests(completed_at) where response_body is not null;
alter table atum_private.managed_provider_requests enable row level security;
revoke all on atum_private.managed_provider_requests from public,anon,authenticated,service_role;

create function atum.authorize_managed_request(target_request_id uuid,target_reservation_id uuid,target_subject_id uuid,
 target_request_bytes integer,target_request_sha256 text,target_claim_id uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare q atum_private.managed_provider_requests%rowtype; r atum.owner_managed_reservations%rowtype;
 a atum.owner_managed_provider_attempts%rowtype; claim atum.owner_managed_dispatch_claims%rowtype;
 active_count integer; waiting_before integer; result jsonb; prior_sub text;
begin
 if target_request_id is null or target_subject_id is null or target_request_sha256 is null
   or target_request_sha256 !~ '^[a-f0-9]{64}$' then raise exception 'invalid_request' using errcode='22023'; end if;
 perform 1 from atum.owner_managed_model_control where singleton for update;
 select * into r from atum.owner_managed_reservations where id=target_reservation_id for update;
 if r.id is null or r.subject_id<>target_subject_id or not atum.public_managed_subject_eligible(target_subject_id)
  or not exists(select 1 from atum.owner_managed_grants where id=r.grant_id and status='active') then
  raise exception 'owner_managed_denied' using errcode='42501'; end if;
 select * into q from atum_private.managed_provider_requests where subject_id=target_subject_id and request_id=target_request_id for update;
 if q.request_id is not null then
  if q.reservation_id<>target_reservation_id or q.request_sha256<>target_request_sha256 then
   raise exception 'managed_request_conflict' using errcode='22023'; end if;
  if r.cancel_requested_at is not null or q.cancelled_at is not null then
   return jsonb_build_object('state','cancelled'); end if;
  if q.response_body is not null then
   return jsonb_build_object('state','replayed','body',q.response_body,'headers',q.response_headers);
  end if;
  if q.completed_at is not null then
   return jsonb_build_object('state','response_expired');
  end if;
 end if;
 if r.cancel_requested_at is not null or q.cancelled_at is not null then
  return jsonb_build_object('state','cancelled'); end if;
 if q.attempt_id is not null then
  select * into a from atum.owner_managed_provider_attempts where id=q.attempt_id;
  if a.status='voided' and a.void_reason='provider_http_429_unbilled' and r.status='dispatched' then
   -- Explicitly unbilled rate limits are the sole automatic provider retry.
   -- Request identity stays stable; each actual attempt has its own cost row.
   if (select count(*) from atum.owner_managed_provider_attempts where reservation_id=r.id and void_reason='provider_http_429_unbilled') >= 3 then
    return jsonb_build_object('state','retry_exhausted'); end if;
   update atum_private.managed_provider_requests set attempt_id=null,enqueued_at=clock_timestamp()
    where subject_id=target_subject_id and request_id=target_request_id returning * into q;
  else
   return jsonb_build_object('state',case when a.status='authorized' and r.status='dispatched'
    and a.created_at>clock_timestamp()-interval '150 seconds' then 'in_progress' else 'outcome_unknown' end);
  end if;
 end if;
 if r.status not in ('reserved','dispatched') or r.expires_at<=clock_timestamp() then
  raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
 if q.request_id is null then
  insert into atum_private.managed_provider_requests(subject_id,request_id,reservation_id,request_sha256)
   values(target_subject_id,target_request_id,target_reservation_id,target_request_sha256) returning * into q;
 end if;
 if r.status='reserved' then
  select * into claim from atum.owner_managed_dispatch_claims where id=target_claim_id;
  if claim.id is null or claim.reservation_id<>r.id or claim.subject_id<>target_subject_id then
   raise exception 'owner_managed_claim_denied' using errcode='42501'; end if;
  prior_sub:=current_setting('request.jwt.claim.sub',true);
  perform set_config('request.jwt.claim.sub',target_subject_id::text,true);
  perform atum.consume_owner_managed_dispatch_claim(target_claim_id);
  perform set_config('request.jwt.claim.sub',coalesce(prior_sub,''),true);
 end if;
 update atum_private.managed_provider_requests set last_seen_at=clock_timestamp()
  where subject_id=target_subject_id and request_id=target_request_id;
 update atum.owner_managed_reservations set expires_at=greatest(expires_at,clock_timestamp()+interval '5 minutes') where id=r.id;
 select count(*) into active_count from atum.owner_managed_provider_attempts running
  join atum.owner_managed_reservations live on live.id=running.reservation_id
  where live.subject_id=target_subject_id and running.status='authorized' and live.status in ('dispatched','reconciliation_pending');
 select count(*) into waiting_before from atum_private.managed_provider_requests pending
  join atum.owner_managed_reservations waiting_turn on waiting_turn.id=pending.reservation_id
  where pending.subject_id=target_subject_id and pending.attempt_id is null and pending.cancelled_at is null
   and pending.last_seen_at>clock_timestamp()-interval '60 seconds'
   and (pending.enqueued_at,pending.request_id)<(q.enqueued_at,q.request_id)
   and waiting_turn.cancel_requested_at is null and waiting_turn.status in ('reserved','dispatched');
 if active_count+waiting_before>=5 then return jsonb_build_object('state','queued','retry_after_seconds',1); end if;
 result:=atum.authorize_owner_managed_provider_call(r.id,target_subject_id,target_request_bytes);
 update atum_private.managed_provider_requests set attempt_id=(result->>'attempt_id')::uuid
  where subject_id=target_subject_id and request_id=target_request_id;
 return result||jsonb_build_object('state','authorized');
end; $$;

create function atum.record_managed_response(target_request_id uuid,target_subject_id uuid,target_attempt_id uuid,
 response_body jsonb,response_headers jsonb)
returns void language plpgsql security definer set search_path='' as $$
declare q atum_private.managed_provider_requests%rowtype;
begin
 select * into q from atum_private.managed_provider_requests where subject_id=target_subject_id and request_id=target_request_id for update;
 if q.request_id is null or q.attempt_id is distinct from target_attempt_id
  or not exists(select 1 from atum.owner_managed_provider_attempts where id=target_attempt_id and status='completed') then
  raise exception 'managed_request_conflict' using errcode='22023'; end if;
 if response_body is null or jsonb_typeof(response_body)<>'object' or octet_length(response_body::text)>1000000
  or response_headers is null or jsonb_typeof(response_headers)<>'object'
  or exists(select 1 from jsonb_object_keys(response_headers) k where k not in
   ('x-atum-reservation-expires-at','x-atum-settlement-state','x-atum-workspace-source-route')) then
  raise exception 'invalid_request' using errcode='22023'; end if;
 if q.response_body is not null then
  if q.response_body is distinct from response_body or q.response_headers is distinct from response_headers then
   raise exception 'managed_request_conflict' using errcode='22023'; end if;
  return;
 end if;
 -- Expired responses remain completed tombstones. A delayed cache writer must
 -- neither retain their content again nor make the original request runnable.
 if q.completed_at is not null then return; end if;
 update atum_private.managed_provider_requests stored set response_body=record_managed_response.response_body,
  response_headers=record_managed_response.response_headers,completed_at=clock_timestamp()
  where stored.subject_id=target_subject_id and stored.request_id=target_request_id;
end; $$;

-- Recovery output has a seven-day retention window. Keep the small operation
-- identity/digest/completion tombstone for the account lifetime: deleting it
-- could turn an old transport retry into a second provider call. Cancellation
-- tombstones and append-only financial evidence follow the same identity rule.
create function atum.prune_managed_response_cache(batch_size integer default 500)
returns integer language plpgsql security definer set search_path='' as $$
declare removed integer;
begin
 if batch_size is null or batch_size not between 1 and 5000 then
  raise exception 'invalid_request' using errcode='22023'; end if;
 with expired as (
  select subject_id,request_id from atum_private.managed_provider_requests
   where completed_at<clock_timestamp()-interval '7 days' and response_body is not null
   order by completed_at limit batch_size for update skip locked
 )
 update atum_private.managed_provider_requests q set response_body=null,response_headers=null
 from expired e where q.subject_id=e.subject_id and q.request_id=e.request_id;
 get diagnostics removed = row_count;
 return removed;
end; $$;
revoke all on function atum.prune_managed_response_cache(integer) from public,anon,authenticated;
grant execute on function atum.prune_managed_response_cache(integer) to service_role;
select cron.schedule('atum-managed-response-retention','15 * * * *',
 'select atum.prune_managed_response_cache()');

create function atum.cancel_managed_turn(target_subject_id uuid,target_reservation_id uuid default null,target_request_id uuid default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r atum.owner_managed_reservations%rowtype; outcome jsonb;
begin
 if target_subject_id is null or (target_reservation_id is null and target_request_id is null) then
  raise exception 'invalid_request' using errcode='22023'; end if;
 perform 1 from atum.owner_managed_model_control where singleton for update;
 if target_request_id is not null then
  insert into atum_private.managed_turn_cancellations(subject_id,request_id) values(target_subject_id,target_request_id) on conflict do nothing;
 end if;
 select * into r from atum.owner_managed_reservations where subject_id=target_subject_id
  and ((target_reservation_id is not null and id=target_reservation_id)
   or (target_reservation_id is null and client_request_id=target_request_id)) for update;
 if r.id is null then return jsonb_build_object('state','cancelled'); end if;
 update atum.owner_managed_reservations set cancel_requested_at=coalesce(cancel_requested_at,clock_timestamp()) where id=r.id;
 update atum_private.managed_provider_requests set cancelled_at=coalesce(cancelled_at,clock_timestamp()) where reservation_id=r.id;
 outcome:=atum.finalize_owner_managed_unbilled_reservation(r.id,target_subject_id,'cancelled_by_account');
 if outcome->>'state'='settlement_required' then outcome:=atum.settle_owner_managed_provider_run(r.id); end if;
 return outcome;
end; $$;

-- Replaced executable allowance issuers/projections are removed. Never alter
-- applied migration files, prior financial events or Proton trial-credit rules.
drop function atum.ensure_public_managed_grant();
drop function atum.ensure_public_managed_grant_v0108();
drop function atum.owner_managed_access_state_for_alias_v0104(text);
drop function atum.reserve_owner_managed_alias_v0104(text);
drop function atum.reserve_owner_managed_alias_v0066(text);
drop function atum.authorize_owner_managed_provider_call_v0104(uuid,uuid,integer);
drop function atum.provision_owner_managed_grant(text);
drop function atum.set_owner_managed_grant_allowance(uuid,text,bigint,text);

revoke all on function atum_private.ensure_managed_usage_context(),atum_private.reserve_proton_managed_turn(text),
 atum_private.authorize_proton_provider_attempt(uuid,uuid,integer),atum_private.managed_turn_projection(atum.owner_managed_reservations),
 atum.reserve_managed_turn(text,uuid),atum.authorize_managed_request(uuid,uuid,uuid,integer,text,uuid),
 atum.record_managed_response(uuid,uuid,uuid,jsonb,jsonb),atum.cancel_managed_turn(uuid,uuid,uuid)
 from public,anon,authenticated,service_role;
grant execute on function atum.reserve_managed_turn(text,uuid) to authenticated;
grant execute on function atum.authorize_managed_request(uuid,uuid,uuid,integer,text,uuid),
 atum.record_managed_response(uuid,uuid,uuid,jsonb,jsonb),atum.cancel_managed_turn(uuid,uuid,uuid) to service_role;

create function atum.reserve_shared_group_model_request(actor uuid,credential bytea,job_id uuid,lease uuid,model_alias text,request_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb; job atum.addressed_turn_jobs%rowtype; prior_sub text; r atum.owner_managed_reservations%rowtype;
begin
 result:=atum_private.shared_group_preflight(actor,credential,job_id,lease);
 if result is null or result->>'state'<>'ready' then raise exception 'shared_execution_denied' using errcode='42501'; end if;
 job:=atum_private.lock_addressed_job(job_id);
 if job.execution_binding->>'model_alias' is distinct from model_alias then raise exception 'shared_execution_denied' using errcode='42501'; end if;
 if job.shared_reservation_id is not null then
  select * into r from atum.owner_managed_reservations where id=job.shared_reservation_id;
  if r.client_request_id is distinct from request_id then raise exception 'managed_request_conflict' using errcode='22023'; end if;
  return atum_private.managed_turn_projection(r);
 end if;
 prior_sub:=current_setting('request.jwt.claim.sub',true);
 perform set_config('request.jwt.claim.sub',actor::text,true);
 result:=atum.reserve_managed_turn(model_alias,request_id);
 perform set_config('request.jwt.claim.sub',coalesce(prior_sub,''),true);
 if result->>'reservation_id' is not null then
  update atum.owner_managed_reservations set shared_job_id=job.id where id=(result->>'reservation_id')::uuid;
  update atum.addressed_turn_jobs set shared_reservation_id=(result->>'reservation_id')::uuid,
   shared_credential_id=(select id from atum.device_credentials where credential_digest=credential and state='active') where id=job.id;
 end if;
 return result;
end; $$;
revoke all on function atum.reserve_shared_group_model_request(uuid,bytea,uuid,uuid,text,uuid) from public,anon,authenticated,service_role;
grant execute on function atum.reserve_shared_group_model_request(uuid,bytea,uuid,uuid,text,uuid) to service_role;

-- Accept late authoritative evidence, including an idempotent lost RPC reply.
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
  if a.id is null or a.status not in ('authorized','completed') then
    raise exception 'owner_managed_provider_attempt_invalid' using errcode='22023';
  end if;
  if r.id is null or (a.status='authorized' and r.status not in ('dispatched','reconciliation_pending')) then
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
  -- Retrying the evidence write is safe only when the entire immutable usage
  -- record agrees; a stale writer cannot replace an already completed attempt.
  if a.status='completed' then
    if a.provider_request_id is distinct from payload->>'provider_request_id'
      or a.provider_model is distinct from r.provider_model
      or a.prompt_tokens is distinct from prompt_count
      or a.prompt_cache_hit_tokens is distinct from hit_count
      or a.prompt_cache_miss_tokens is distinct from miss_count
      or a.completion_tokens is distinct from output_count
      or a.reasoning_tokens is distinct from reasoning_count
      or a.total_tokens is distinct from total_count
      or a.provider_cost_usd is distinct from cost then
      raise exception 'owner_managed_provider_usage_invalid' using errcode='22023';
    end if;
    return;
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
  if reservation_row.status not in ('dispatched','reconciliation_pending') then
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

create or replace function atum.correct_owner_managed_reconciliation(target_reservation_id uuid, p_actual_microcredits bigint, reason text)
returns void language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare reservation_row atum.owner_managed_reservations%rowtype;
begin
  perform 1 from atum.owner_managed_model_control where singleton for update;
  perform 1 from atum.owner_managed_grants where id=(select grant_id from atum.owner_managed_reservations where id=target_reservation_id) for update;
  if p_actual_microcredits is null or p_actual_microcredits not between 0 and 10000000000 or reason is null or char_length(reason) not between 3 and 500 then
    raise exception 'owner_managed_correction_invalid' using errcode='22023';
  end if;
  select * into reservation_row from atum.owner_managed_reservations where id=target_reservation_id for update;
  if reservation_row.status='corrected' and reservation_row.actual_microcredits=p_actual_microcredits then return; end if;
  if reservation_row.id is null or reservation_row.status<>'reconciliation_pending' then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
  perform 1 from atum.owner_managed_grants where id=reservation_row.grant_id for update;
  -- Historical unbacked rows remain reconcilable financial evidence, but an
  -- old allowance balance is never read as funding. Proton debits remain
  -- bounded by their original hold and append-only shortfall evidence.
  update atum.owner_managed_reservations set status='corrected',actual_microcredits=p_actual_microcredits,
    settled_at=now(),reconciliation_reason=reason where id=reservation_row.id;
  insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,settled_delta,held_delta,reason)
    values('correction:'||reservation_row.id,reservation_row.grant_id,reservation_row.id,'correction',p_actual_microcredits,
      -reservation_row.quoted_microcredits,reason);
  perform atum_private.debit_proton_reservation(target_reservation_id);
end; $$;


-- Protocol fence: an older edge that ignores protected-training headers must
-- not bypass durable request admission (or return an untrained fallback).
-- The definer-owned admission function calls this implementation internally.
revoke execute on function atum.authorize_owner_managed_provider_call(uuid,uuid,integer) from service_role;
comment on column atum.owner_managed_model_control.starter_grant_microcredits is
 'Retired free-model setting retained as schema history; no runtime issuer reads it. Proton trials have separate fixed wallet credits.';
