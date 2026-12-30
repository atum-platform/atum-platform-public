-- Commercial wallet authority layered onto the existing Hermes managed meter.
-- Dark by default. Historical reservations retain their wholesale allowance;
-- only reservations with a pinned Proton hold can debit a wallet.
alter table atum_private.proton_commercial_settings
  add column spending_enabled boolean not null default false,
  add column usd_vnd_rate integer not null default 27000 check(usd_vnd_rate between 1 and 1000000),
  add column ai_markup_bps integer not null default 15000 check(ai_markup_bps between 10000 and 100000),
  add column pricing_version integer not null default 1 check(pricing_version > 0);
alter table atum_private.proton_wallets alter column balance_protons type numeric(30,10);
create table atum_private.proton_trial_grants (
  user_id uuid primary key references atum_private.proton_wallets(user_id),
  amount_protons bigint not null check(amount_protons = 10000),
  subsidy_microcredits bigint not null check(subsidy_microcredits > 0),
  created_at timestamptz not null default now()
);
create table atum_private.proton_usage_holds (
  reservation_id uuid primary key references atum.owner_managed_reservations(id),
  user_id uuid not null references atum_private.proton_wallets(user_id),
  usd_vnd_rate integer not null check(usd_vnd_rate between 1 and 1000000),
  markup_bps integer not null check(markup_bps between 10000 and 100000),
  pricing_version integer not null check(pricing_version > 0),
  held_protons numeric(30,10) not null check(held_protons >= 0),
  created_at timestamptz not null default now()
);
create index proton_usage_holds_user on atum_private.proton_usage_holds(user_id);
create table atum_private.proton_spend_events (
  reservation_id uuid primary key references atum_private.proton_usage_holds(reservation_id),
  user_id uuid not null references atum_private.proton_wallets(user_id),
  actual_microcredits bigint not null check(actual_microcredits >= 0),
  charge_protons numeric(30,10) not null check(charge_protons >= 0),
  shortfall_protons numeric(30,10) not null check(shortfall_protons >= 0),
  source text not null check(source in ('settled','corrected')),
  created_at timestamptz not null default now()
);
create index proton_spend_events_user on atum_private.proton_spend_events(user_id,created_at desc);
-- A support refund can return only an actual debit, once, to its original
-- account. It cannot mint an arbitrary credit or confer paid model access.
create table atum_private.proton_spend_refunds (
  reservation_id uuid primary key references atum_private.proton_spend_events(reservation_id),
  user_id uuid not null references atum_private.proton_wallets(user_id),
  amount_protons numeric(30,10) not null check(amount_protons >= 0),
  reason text not null check(length(btrim(reason)) between 8 and 1000),
  created_at timestamptz not null default now()
);
create trigger proton_spend_refunds_append_only before update or delete on atum_private.proton_spend_refunds
  for each row execute function atum.guard_action_append_only();
alter table atum_private.proton_spend_refunds enable row level security;
revoke all on atum_private.proton_spend_refunds from public,anon,authenticated,service_role;
create trigger proton_trial_grants_append_only before update or delete on atum_private.proton_trial_grants
  for each row execute function atum.guard_action_append_only();
create trigger proton_spend_events_append_only before update or delete on atum_private.proton_spend_events
  for each row execute function atum.guard_action_append_only();
create function atum_private.guard_proton_hold_snapshot()
returns trigger language plpgsql set search_path='' as $$
begin
  if tg_op='DELETE' or (to_jsonb(new)-'held_protons') is distinct from (to_jsonb(old)-'held_protons') then
    raise exception 'proton_price_snapshot_immutable' using errcode='22023';
  end if;
  return new;
end;
$$;
create trigger proton_hold_snapshot_immutable before update or delete on atum_private.proton_usage_holds
  for each row execute function atum_private.guard_proton_hold_snapshot();
alter table atum_private.proton_trial_grants enable row level security;
alter table atum_private.proton_usage_holds enable row level security;
alter table atum_private.proton_spend_events enable row level security;
revoke all on atum_private.proton_trial_grants,atum_private.proton_usage_holds,atum_private.proton_spend_events
  from public,anon,authenticated,service_role;

-- Eligibility grants remain revocable cost-evidence roots. A commercial grant
-- carries zero legacy allowance; the trial is issued only into the wallet.
alter table atum.owner_managed_grants drop constraint owner_managed_grants_issued_microcredits_check,
  add constraint owner_managed_grants_issued_microcredits_check check(issued_microcredits between 0 and 10000000000);
alter table atum.owner_managed_allowance_events drop constraint owner_managed_allowance_events_check,
  add constraint owner_managed_allowance_events_check check (
    (event_type='issue' and issued_delta between 0 and 10000000000 and settled_delta=0 and held_delta=0 and reservation_id is null)
    or (event_type='adjust' and issued_delta<>0 and issued_delta between -10000000000 and 10000000000 and settled_delta=0 and held_delta=0 and reservation_id is null)
    or (event_type='hold' and issued_delta=0 and settled_delta=0 and held_delta>0 and reservation_id is not null)
    or (event_type in ('settle','correction') and issued_delta=0 and settled_delta>=0 and held_delta<0 and reservation_id is not null)
    or (event_type='release' and issued_delta=0 and settled_delta=0 and held_delta<0 and reservation_id is not null)
  );

create function atum_private.proton_charge(cost_microcredits bigint, fx integer, markup integer)
returns numeric language sql immutable strict set search_path='' as $$
  select cost_microcredits::numeric * fx * markup / 10000000000;
$$;
create function atum_private.proton_held(target_user_id uuid, excluding_reservation uuid default null)
returns numeric language sql stable set search_path='' as $$
  select coalesce(sum(h.held_protons),0) from atum_private.proton_usage_holds h
  join atum.owner_managed_reservations r on r.id=h.reservation_id
  where h.user_id=target_user_id and (excluding_reservation is null or h.reservation_id<>excluding_reservation)
    and r.status in ('reserved','dispatched','reconciliation_pending');
$$;

-- Control -> grant/reservation -> wallet is the accounting lock order. The
-- control lock also serializes trial issuance limits across different users.
-- Hitting a trial limit never disables a funded account's dispatch.
create function atum_private.ensure_proton_wallet(target_user_id uuid)
returns void language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare settings atum_private.proton_commercial_settings%rowtype;
  control atum.owner_managed_model_control%rowtype; subsidy bigint;
begin
  if not atum.public_managed_subject_eligible(target_user_id) then raise exception 'denied' using errcode='42501'; end if;
  -- Polling an existing wallet must not queue behind unrelated spending.
  select * into settings from atum_private.proton_commercial_settings where singleton;
  if not settings.spending_enabled or exists(
    select 1 from atum_private.proton_trial_grants where user_id=target_user_id
  ) then return; end if;
  select * into control from atum.owner_managed_model_control where singleton for update;
  select * into settings from atum_private.proton_commercial_settings where singleton;
  if not settings.spending_enabled then return; end if;
  if exists(select 1 from atum.owner_managed_grants where subject_id=target_user_id and status='revoked') then return; end if;
  insert into atum_private.proton_wallets(user_id) values(target_user_id) on conflict do nothing;
  perform 1 from atum_private.proton_wallets where user_id=target_user_id for update;
  if exists(select 1 from atum_private.proton_trial_grants where user_id=target_user_id) then return; end if;
  subsidy := ceil(10000::numeric * 10000000000 / (settings.usd_vnd_rate::bigint * settings.ai_markup_bps));
  if (select count(*) from atum_private.proton_trial_grants where created_at>=date_trunc('day',now())) >= control.daily_new_grant_limit
    or (select coalesce(sum(subsidy_microcredits),0) from atum_private.proton_trial_grants) + subsidy > control.issuance_ceiling_microcredits then
    return;
  end if;
  insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits)
    values(target_user_id,10000,subsidy);
  update atum_private.proton_wallets set balance_protons=balance_protons+10000 where user_id=target_user_id;
end;
$$;

alter function atum.ensure_public_managed_grant() rename to ensure_public_managed_grant_v0108;
revoke all on function atum.ensure_public_managed_grant_v0108() from public,anon,authenticated,service_role;
create function atum.ensure_public_managed_grant()
returns uuid language plpgsql security definer set search_path='' as $$
declare caller uuid:=auth.uid(); grant_row atum.owner_managed_grants%rowtype;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  if not atum.public_managed_subject_eligible(caller) then return null; end if;
  select * into grant_row from atum.owner_managed_grants where subject_id=caller;
  if grant_row.id is not null then
    if grant_row.status<>'active' then return null; end if;
    perform atum_private.ensure_proton_wallet(caller);
    return grant_row.id;
  end if;
  -- First-use creation still serializes, then rechecks the missing row. Keep
  -- control first: reserve already holds it before calling this helper.
  perform 1 from atum.owner_managed_model_control where singleton for update;
  if not (select spending_enabled from atum_private.proton_commercial_settings where singleton) then
    return atum.ensure_public_managed_grant_v0108();
  end if;
  select * into grant_row from atum.owner_managed_grants where subject_id=caller for update;
  if grant_row.id is null then
    insert into atum.owner_managed_grants(subject_id,issued_microcredits) values(caller,0) returning * into grant_row;
    insert into atum.owner_managed_allowance_events(event_key,grant_id,event_type,issued_delta,reason)
      values('issue:'||grant_row.id,grant_row.id,'issue',0,'proton_wallet_eligibility');
  end if;
  if grant_row.status<>'active' then return null; end if;
  perform atum_private.ensure_proton_wallet(caller);
  return grant_row.id;
end;
$$;

-- The final debit and cost-ledger settlement share one transaction. A provider
-- overrun can spend only this turn's held funds: no debt or other-hold theft.
create function atum_private.debit_proton_reservation(target_reservation_id uuid)
returns void language plpgsql security definer set search_path='' as $$
declare h atum_private.proton_usage_holds%rowtype; r atum.owner_managed_reservations%rowtype;
  balance numeric; amount numeric; charged numeric;
begin
  select * into h from atum_private.proton_usage_holds where reservation_id=target_reservation_id;
  if h.reservation_id is null then return; end if;
  select * into r from atum.owner_managed_reservations where id=target_reservation_id;
  if r.status not in ('settled','corrected') or r.actual_microcredits is null then return; end if;
  select balance_protons into balance from atum_private.proton_wallets where user_id=h.user_id for update;
  if exists(select 1 from atum_private.proton_spend_events where reservation_id=r.id) then return; end if;
  amount:=atum_private.proton_charge(r.actual_microcredits,h.usd_vnd_rate,h.markup_bps);
  charged:=least(amount,h.held_protons,greatest(0,balance-atum_private.proton_held(h.user_id,r.id)));
  insert into atum_private.proton_spend_events(reservation_id,user_id,actual_microcredits,charge_protons,shortfall_protons,source)
    values(r.id,h.user_id,r.actual_microcredits,charged,amount-charged,r.status);
  update atum_private.proton_wallets set balance_protons=balance_protons-charged where user_id=h.user_id;
end;
$$;

create function atum.refund_proton_spend(target_reservation_id uuid, reason text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare spend atum_private.proton_spend_events%rowtype;
  refund atum_private.proton_spend_refunds%rowtype;
begin
  if reason is null or length(btrim(reason)) not between 8 and 1000 then
    raise exception 'invalid_refund_reason' using errcode='22023';
  end if;
  select * into spend from atum_private.proton_spend_events where reservation_id=target_reservation_id;
  if not found then raise exception 'proton_spend_not_found' using errcode='P0002'; end if;
  -- No later control/grant/order lock: compatible with every existing wallet writer.
  perform 1 from atum_private.proton_wallets where user_id=spend.user_id for update;
  select * into refund from atum_private.proton_spend_refunds where reservation_id=spend.reservation_id;
  if not found then
    insert into atum_private.proton_spend_refunds(reservation_id,user_id,amount_protons,reason)
      values(spend.reservation_id,spend.user_id,spend.charge_protons,btrim(reason)) returning * into refund;
    update atum_private.proton_wallets set balance_protons=balance_protons+refund.amount_protons where user_id=spend.user_id;
  end if;
  return jsonb_build_object('reservation_id',refund.reservation_id,'user_id',refund.user_id,
    'amount_protons',refund.amount_protons,'reason',refund.reason,'created_at',refund.created_at);
end;
$$;
revoke all on function atum.refund_proton_spend(uuid,text) from public,anon,authenticated,service_role;
grant execute on function atum.refund_proton_spend(uuid,text) to service_role;

-- Existing reservation/recovery body; only its budget authority changes.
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
    'max_output_tokens', reservation_row.max_aggregate_output_tokens,
    'expires_at', new_expiry,
    'accrued_microcredits', accrued,
    'estimate_microcredits', estimate,
    'available_microcredits', available
  );
end;
$$;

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
  perform atum_private.debit_proton_reservation(target_reservation_id);
  return jsonb_build_object('state', 'settled', 'actual_microcredits', actual);
end;
$$;

create or replace function atum.correct_owner_managed_reconciliation(target_reservation_id uuid, p_actual_microcredits bigint, reason text)
returns void language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare reservation_row atum.owner_managed_reservations%rowtype; issued bigint; settled bigint; held bigint;
begin
  perform 1 from atum.owner_managed_model_control where singleton for update;
  perform 1 from atum.owner_managed_grants where id=(select grant_id from atum.owner_managed_reservations where id=target_reservation_id) for update;
  if p_actual_microcredits is null or p_actual_microcredits not between 0 and 10000000000 or reason is null or char_length(reason) not between 3 and 500 then
    raise exception 'owner_managed_correction_invalid' using errcode='22023';
  end if;
  -- Preserve the historical operator typo limit for allowance-backed runs.
  -- Commercial cost evidence may exceed it, but its wallet debit stays capped
  -- by the immutable hold; the excess is recorded as Atum's shortfall.
  if p_actual_microcredits>1000000 and not exists(
    select 1 from atum_private.proton_usage_holds where reservation_id=target_reservation_id
  ) then raise exception 'owner_managed_correction_invalid' using errcode='22023'; end if;
  select * into reservation_row from atum.owner_managed_reservations where id=target_reservation_id for update;
  if reservation_row.status='corrected' and reservation_row.actual_microcredits=p_actual_microcredits then return; end if;
  if reservation_row.id is null or reservation_row.status<>'reconciliation_pending' then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
  perform 1 from atum.owner_managed_grants where id=reservation_row.grant_id for update;
  select coalesce(sum(issued_delta),0),coalesce(sum(settled_delta),0),coalesce(sum(held_delta),0)
    into issued,settled,held from atum.owner_managed_allowance_events where grant_id=reservation_row.grant_id;
  if not exists(select 1 from atum_private.proton_usage_holds where reservation_id=target_reservation_id)
    and issued-settled-(held-reservation_row.quoted_microcredits)<p_actual_microcredits then
    raise exception 'owner_managed_correction_exceeds_allowance' using errcode='22023';
  end if;
  update atum.owner_managed_reservations set status='corrected',actual_microcredits=p_actual_microcredits,
    settled_at=now(),reconciliation_reason=reason where id=reservation_row.id;
  insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,settled_delta,held_delta,reason)
    values('correction:'||reservation_row.id,reservation_row.grant_id,reservation_row.id,'correction',p_actual_microcredits,
      -reservation_row.quoted_microcredits,reason);
  perform atum_private.debit_proton_reservation(target_reservation_id);
end; $$;

-- Additive desktop contract. Keep the legacy integer balance projection so
-- older installed clients remain able to parse wallet/top-up responses.
create or replace function atum.desktop_proton_wallet(target_user_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  perform atum_private.ensure_proton_wallet(target_user_id);
  -- One statement snapshot keeps balance, holds, funding and settings coherent
  -- without locking the wallet or the platform control row on steady reads.
  select jsonb_build_object(
    'balance_protons',floor(coalesce(w.balance_protons,0)),
    'funded',coalesce(w.funded,false),'checkout_enabled',s.checkout_enabled,
    'spending_enabled',s.spending_enabled,
    'available_protons',greatest(0,coalesce(w.balance_protons,0)-atum_private.proton_held(target_user_id)),
    'held_protons',atum_private.proton_held(target_user_id),
    'trial_protons',coalesce(t.amount_protons,0),
    'ai_protons_per_usd',s.usd_vnd_rate::numeric*s.ai_markup_bps/10000,
    'packages',(select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'amount_vnd',p.amount_vnd,
      'paid_protons',p.paid_protons,'bonus_protons',p.bonus_protons,'total_protons',p.paid_protons+p.bonus_protons)
      order by p.amount_vnd),'[]') from atum_private.proton_packages p where p.active),
    'orders',(select coalesce(jsonb_agg(atum_private.proton_order_projection(o) order by o.created_at desc),'[]')
      from (select * from atum_private.proton_orders where user_id=target_user_id order by created_at desc limit 20) o))
  into result from atum_private.proton_commercial_settings s
  left join atum_private.proton_wallets w on w.user_id=target_user_id
  left join atum_private.proton_trial_grants t on t.user_id=target_user_id
  where s.singleton;
  return result;
end;
$$;

create or replace function atum.owner_managed_access_state_for_alias(target_access_alias text)
returns jsonb language plpgsql volatile security definer set search_path='' as $$
declare caller uuid:=auth.uid(); denial text; result jsonb; wallet jsonb;
  next_protons numeric; state text;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  if target_access_alias is null or target_access_alias not in ('binh-minh','nguyet-thuc','nhat-thuc') then
    raise exception 'owner_managed_alias_unavailable' using errcode='22023';
  end if;
  if not atum.public_managed_subject_eligible(caller) then return jsonb_build_object('state','denied','access_alias',target_access_alias); end if;
  denial:=atum_private.managed_funding_denial(caller,target_access_alias);
  if denial is not null then return jsonb_build_object('state','denied','access_alias',target_access_alias,'reason',denial); end if;
  result:=atum.owner_managed_access_state_for_alias_v0104(target_access_alias);
  if not (select spending_enabled from atum_private.proton_commercial_settings where singleton) then return result; end if;
  wallet:=atum.desktop_proton_wallet(caller);
  next_protons:=(result->>'next_quote_microcredits')::numeric*(wallet->>'ai_protons_per_usd')::numeric/1000000;
  state:=result->>'state';
  if state in ('ready','warning','urgent','exhausted') then
    state:=case when (wallet->>'available_protons')::numeric < next_protons then 'exhausted' else 'ready' end;
  end if;
  return result || jsonb_build_object('state',state,'spending_enabled',true,'billing_currency','protons',
    'available_protons',wallet->'available_protons','held_protons',wallet->'held_protons',
    'trial_protons',wallet->'trial_protons','ai_protons_per_usd',wallet->'ai_protons_per_usd',
    'next_quote_protons',next_protons);
end;
$$;

revoke all on function atum_private.guard_proton_hold_snapshot(),
  atum_private.proton_charge(bigint,integer,integer),atum_private.proton_held(uuid,uuid),
  atum_private.ensure_proton_wallet(uuid),atum_private.debit_proton_reservation(uuid),
  atum.ensure_public_managed_grant(),atum.desktop_proton_wallet(uuid)
  from public,anon,authenticated,service_role;
grant execute on function atum.desktop_proton_wallet(uuid) to service_role;
