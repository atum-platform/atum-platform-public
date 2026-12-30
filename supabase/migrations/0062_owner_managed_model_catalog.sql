-- Expand the founder-managed inference authority from the original Bình Minh
-- singleton to a fixed, server-owned three-tier catalog. Existing reservations
-- remain immutable snapshots; no provider credential or client-written price
-- enters the database boundary.

create table atum.owner_managed_model_aliases (
  access_alias text primary key check (access_alias in ('binh-minh','nguyet-thuc','nhat-thuc')),
  display_name text not null check (char_length(display_name) between 3 and 80),
  display_version text not null check (display_version ~ '^[0-9]+\.[0-9]+$'),
  alias_version text not null unique check (char_length(alias_version) between 8 and 128),
  provider text not null check (provider in ('deepseek','moonshot')),
  provider_model text not null check (char_length(provider_model) between 3 and 128),
  provider_price_book_version text not null check (char_length(provider_price_book_version) between 8 and 128),
  rate_cache_hit_100_picodollars bigint not null check (rate_cache_hit_100_picodollars >= 0),
  rate_cache_miss_100_picodollars bigint not null check (rate_cache_miss_100_picodollars >= 0),
  rate_output_100_picodollars bigint not null check (rate_output_100_picodollars >= 0),
  max_aggregate_input_tokens bigint not null check (max_aggregate_input_tokens between 1 and 500000),
  max_aggregate_output_tokens integer not null check (max_aggregate_output_tokens between 1 and 8192),
  max_provider_calls integer not null default 5 check (max_provider_calls between 1 and 5),
  max_aggregate_request_bytes integer not null default 400000 check (max_aggregate_request_bytes between 1 and 400000),
  reservation_ttl_seconds integer not null default 300 check (reservation_ttl_seconds = 300),
  enabled boolean not null default true,
  sort_order integer not null unique check (sort_order between 1 and 3),
  updated_at timestamptz not null default now(),
  updated_reason text not null check (char_length(updated_reason) between 3 and 500)
);

insert into atum.owner_managed_model_aliases(
  access_alias,display_name,display_version,alias_version,provider,provider_model,
  provider_price_book_version,rate_cache_hit_100_picodollars,
  rate_cache_miss_100_picodollars,rate_output_100_picodollars,
  max_aggregate_input_tokens,max_aggregate_output_tokens,sort_order,updated_reason
) values
  ('binh-minh','Bình Minh','1.1','binh-minh-2026-08-27.1','deepseek','deepseek-v4-flash',
   'deepseek-v4-flash-2026-08-20-usd',28,1400,2800,500000,8192,1,'owner_three_tier_catalog'),
  ('nguyet-thuc','Nguyệt Thực','1.0','nguyet-thuc-2026-08-27.1','deepseek','deepseek-v4-pro',
   'deepseek-v4-pro-2026-08-20-usd',37,4350,8700,500000,8192,2,'owner_three_tier_catalog'),
  ('nhat-thuc','Nhật Thực','1.0','nhat-thuc-2026-08-27.1','moonshot','kimi-k3',
   'kimi-k3-2026-08-27-usd',3000,30000,150000,250000,8192,3,'owner_three_tier_catalog');

alter table atum.owner_managed_model_aliases enable row level security;
revoke all on atum.owner_managed_model_aliases from public,anon,authenticated,service_role;

alter table atum.owner_managed_dispatch_claims
  drop constraint owner_managed_dispatch_claims_audience_check;
alter table atum.owner_managed_dispatch_claims
  add constraint owner_managed_dispatch_claims_audience_check
  check (audience in ('atum_deepseek_edge','atum_managed_model_edge'));

create function atum.owner_managed_access_state_for_alias(target_access_alias text)
returns jsonb language plpgsql stable security definer set search_path = '' set timezone = 'UTC' as $$
declare caller uuid := (select auth.uid()); control atum.owner_managed_model_control%rowtype;
  alias_row atum.owner_managed_model_aliases%rowtype; grant_row atum.owner_managed_grants%rowtype;
  issued bigint; settled bigint; held bigint; high_water bigint; remaining bigint; quote bigint; state text;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  select * into alias_row from atum.owner_managed_model_aliases
    where access_alias=target_access_alias and enabled;
  if alias_row.access_alias is null then raise exception 'owner_managed_alias_unavailable' using errcode='22023'; end if;
  select * into control from atum.owner_managed_model_control where singleton;
  if control.owner_subject_id is null or caller<>control.owner_subject_id then
    return jsonb_build_object('state','denied','access_alias',alias_row.access_alias);
  end if;
  select * into grant_row from atum.owner_managed_grants where subject_id=caller and status='active';
  if grant_row.id is null then return jsonb_build_object('state','no_grant','access_alias',alias_row.access_alias); end if;
  select coalesce(sum(issued_delta),0),coalesce(sum(settled_delta),0),coalesce(sum(held_delta),0)
    into issued,settled,held from atum.owner_managed_allowance_events where grant_id=grant_row.id;
  select coalesce(max(running_used),0) into high_water from (
    select sum(settled_delta+held_delta) over(order by id) running_used
    from atum.owner_managed_allowance_events where grant_id=grant_row.id
  ) history;
  remaining := issued-settled-held;
  quote := ((alias_row.max_aggregate_input_tokens*alias_row.rate_cache_miss_100_picodollars
    + alias_row.max_aggregate_output_tokens::bigint*alias_row.rate_output_100_picodollars)+9999)/10000;
  if not control.dispatch_enabled then state := 'kill_switch';
  elsif exists(select 1 from atum.owner_managed_reservations where grant_id=grant_row.id and status='reconciliation_pending') then state := 'reconciliation_pending';
  elsif remaining<quote then state := 'exhausted';
  elsif high_water*100>=issued*90 then state := 'urgent';
  elsif high_water*100>=issued*70 then state := 'warning';
  else state := 'ready'; end if;
  return jsonb_build_object('state',state,'access_alias',alias_row.access_alias,
    'display_name',alias_row.display_name,'display_version',alias_row.display_version,
    'alias_version',alias_row.alias_version,'issued_microcredits',issued,
    'settled_microcredits',settled,'held_microcredits',held,'remaining_microcredits',remaining,
    'high_water_microcredits',high_water,'next_quote_microcredits',quote,
    'warning_percent',70,'urgent_percent',90);
end; $$;

create function atum.reserve_owner_managed_alias(target_access_alias text)
returns jsonb language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare caller uuid := (select auth.uid()); control atum.owner_managed_model_control%rowtype;
  alias_row atum.owner_managed_model_aliases%rowtype; grant_row atum.owner_managed_grants%rowtype;
  reservation_id uuid := gen_random_uuid(); claim_id uuid := gen_random_uuid();
  issued bigint; settled bigint; held bigint; quote bigint; expiry timestamptz; stale record;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  select * into control from atum.owner_managed_model_control where singleton for update;
  if control.owner_subject_id is null or caller<>control.owner_subject_id then raise exception 'owner_managed_denied' using errcode='42501'; end if;
  if not control.dispatch_enabled then raise exception 'owner_managed_kill_switch' using errcode='55000'; end if;
  select * into alias_row from atum.owner_managed_model_aliases
    where access_alias=target_access_alias and enabled for update;
  if alias_row.access_alias is null then raise exception 'owner_managed_alias_unavailable' using errcode='22023'; end if;
  select * into grant_row from atum.owner_managed_grants where subject_id=caller and status='active' for update;
  if grant_row.id is null then raise exception 'owner_managed_no_grant' using errcode='42501'; end if;
  insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,held_delta,reason)
    select 'release:'||reservation.id,reservation.grant_id,reservation.id,'release',-reservation.quoted_microcredits,
      'undispatched_reservation_expired' from atum.owner_managed_reservations reservation
    where reservation.grant_id=grant_row.id and reservation.status='reserved' and reservation.expires_at<=now()
    on conflict (event_key) do nothing;
  update atum.owner_managed_dispatch_claims claim set revoked_at=now()
    from atum.owner_managed_reservations reservation
    where claim.reservation_id=reservation.id and reservation.grant_id=grant_row.id
      and reservation.status='reserved' and reservation.expires_at<=now() and claim.consumed_at is null;
  update atum.owner_managed_reservations set status='expired'
    where grant_id=grant_row.id and status='reserved' and expires_at<=now();
  for stale in select reservation.id from atum.owner_managed_reservations reservation
    where reservation.grant_id=grant_row.id and reservation.status='dispatched'
      and reservation.expires_at<=now() for update
  loop
    if exists(select 1 from atum.owner_managed_provider_attempts attempt
         where attempt.reservation_id=stale.id and attempt.status='completed')
       and not exists(select 1 from atum.owner_managed_provider_attempts attempt
         where attempt.reservation_id=stale.id and attempt.status='authorized') then
      perform atum.settle_owner_managed_provider_run(stale.id);
    elsif exists(select 1 from atum.owner_managed_provider_attempts attempt where attempt.reservation_id=stale.id)
       and not exists(select 1 from atum.owner_managed_provider_attempts attempt
         where attempt.reservation_id=stale.id and attempt.status<>'voided') then
      insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,held_delta,reason)
        select 'release-unbilled:'||reservation.id,reservation.grant_id,reservation.id,'release',
          -reservation.quoted_microcredits,'dispatched_reservation_had_only_unbilled_attempts'
        from atum.owner_managed_reservations reservation where reservation.id=stale.id
        on conflict (event_key) do nothing;
      update atum.owner_managed_reservations set status='expired',actual_microcredits=0,
        reconciliation_reason='dispatched_reservation_had_only_unbilled_attempts' where id=stale.id;
    else
      update atum.owner_managed_reservations set status='reconciliation_pending',
        reconciliation_reason='dispatched_reservation_expired' where id=stale.id;
    end if;
  end loop;
  if exists(select 1 from atum.owner_managed_reservations where grant_id=grant_row.id and status='reconciliation_pending') then
    return jsonb_build_object('state','reconciliation_pending');
  end if;
  if exists(select 1 from atum.owner_managed_reservations where grant_id=grant_row.id and status in ('reserved','dispatched')) then
    raise exception 'owner_managed_reservation_active' using errcode='55000';
  end if;
  quote := ((alias_row.max_aggregate_input_tokens*alias_row.rate_cache_miss_100_picodollars
    + alias_row.max_aggregate_output_tokens::bigint*alias_row.rate_output_100_picodollars)+9999)/10000;
  if quote>1000000 then raise exception 'owner_managed_quote_too_large' using errcode='22023'; end if;
  select coalesce(sum(issued_delta),0),coalesce(sum(settled_delta),0),coalesce(sum(held_delta),0)
    into issued,settled,held from atum.owner_managed_allowance_events where grant_id=grant_row.id;
  if issued-settled-held<quote then raise exception 'owner_managed_exhausted' using errcode='22023'; end if;
  expiry := now()+make_interval(secs=>alias_row.reservation_ttl_seconds);
  insert into atum.owner_managed_reservations(id,grant_id,subject_id,status,quoted_microcredits,
    access_alias,alias_version,provider,provider_model,provider_price_book_version,
    rate_cache_hit_100_picodollars,rate_cache_miss_100_picodollars,rate_output_100_picodollars,
    max_aggregate_input_tokens,max_aggregate_output_tokens,max_provider_calls,max_aggregate_request_bytes,expires_at)
  values(reservation_id,grant_row.id,caller,'reserved',quote,alias_row.access_alias,alias_row.alias_version,
    alias_row.provider,alias_row.provider_model,alias_row.provider_price_book_version,
    alias_row.rate_cache_hit_100_picodollars,alias_row.rate_cache_miss_100_picodollars,
    alias_row.rate_output_100_picodollars,alias_row.max_aggregate_input_tokens,
    alias_row.max_aggregate_output_tokens,alias_row.max_provider_calls,
    alias_row.max_aggregate_request_bytes,expiry);
  insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,held_delta,reason)
    values('hold:'||reservation_id,grant_row.id,reservation_id,'hold',quote,'pre_dispatch_reservation');
  insert into atum.owner_managed_dispatch_claims(id,reservation_id,subject_id,purpose,audience,
    access_alias,alias_version,provider_model,provider_price_book_version,max_aggregate_input_tokens,
    max_aggregate_output_tokens,max_provider_calls,max_aggregate_request_bytes,expires_at)
  values(claim_id,reservation_id,caller,'owner_managed_model_dispatch','atum_managed_model_edge',
    alias_row.access_alias,alias_row.alias_version,alias_row.provider_model,alias_row.provider_price_book_version,
    alias_row.max_aggregate_input_tokens,alias_row.max_aggregate_output_tokens,alias_row.max_provider_calls,
    alias_row.max_aggregate_request_bytes,expiry);
  return jsonb_build_object('reservation_id',reservation_id,'claim_id',claim_id,'expires_at',expiry,
    'access_alias',alias_row.access_alias,'display_name',alias_row.display_name,
    'display_version',alias_row.display_version,'alias_version',alias_row.alias_version,
    'provider',alias_row.provider,'provider_model',alias_row.provider_model,
    'provider_price_book_version',alias_row.provider_price_book_version,'quoted_microcredits',quote,
    'max_aggregate_input_tokens',alias_row.max_aggregate_input_tokens,
    'max_aggregate_output_tokens',alias_row.max_aggregate_output_tokens,
    'max_provider_calls',alias_row.max_provider_calls,
    'max_aggregate_request_bytes',alias_row.max_aggregate_request_bytes);
end; $$;

create or replace function atum.consume_owner_managed_dispatch_claim(target_claim_id uuid)
returns jsonb language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare caller uuid := (select auth.uid()); claim_row atum.owner_managed_dispatch_claims%rowtype;
  reservation_row atum.owner_managed_reservations%rowtype; enabled boolean; configured_owner uuid;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  select dispatch_enabled,owner_subject_id into enabled,configured_owner
    from atum.owner_managed_model_control where singleton for update;
  if configured_owner is null or caller<>configured_owner then raise exception 'owner_managed_claim_denied' using errcode='42501'; end if;
  if not enabled then raise exception 'owner_managed_kill_switch' using errcode='55000'; end if;
  select * into claim_row from atum.owner_managed_dispatch_claims where id=target_claim_id for update;
  if claim_row.id is null or claim_row.subject_id<>caller then raise exception 'owner_managed_claim_denied' using errcode='42501'; end if;
  if claim_row.revoked_at is not null then raise exception 'owner_managed_claim_revoked' using errcode='22023'; end if;
  if claim_row.consumed_at is not null then raise exception 'owner_managed_claim_replayed' using errcode='22023'; end if;
  if claim_row.expires_at<=now() then raise exception 'owner_managed_claim_expired' using errcode='22023'; end if;
  select * into reservation_row from atum.owner_managed_reservations where id=claim_row.reservation_id for update;
  if reservation_row.status<>'reserved' then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
  update atum.owner_managed_dispatch_claims set consumed_at=now() where id=claim_row.id;
  update atum.owner_managed_reservations set status='dispatched',dispatched_at=now() where id=reservation_row.id;
  return jsonb_build_object('reservation_id',reservation_row.id,'subject_id',caller,'purpose',claim_row.purpose,
    'audience',claim_row.audience,'access_alias',claim_row.access_alias,'alias_version',claim_row.alias_version,
    'provider',reservation_row.provider,'provider_model',claim_row.provider_model,
    'provider_price_book_version',claim_row.provider_price_book_version,
    'max_aggregate_input_tokens',claim_row.max_aggregate_input_tokens,
    'max_aggregate_output_tokens',claim_row.max_aggregate_output_tokens,
    'max_provider_calls',claim_row.max_provider_calls,
    'max_aggregate_request_bytes',claim_row.max_aggregate_request_bytes);
end; $$;

create or replace function atum.authorize_owner_managed_provider_call(
  target_reservation_id uuid,target_subject_id uuid,target_request_bytes integer
)
returns jsonb language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare control atum.owner_managed_model_control%rowtype; reservation_row atum.owner_managed_reservations%rowtype;
  call_count integer; byte_count bigint; completed_output bigint; attempt_id uuid := gen_random_uuid();
begin
  select * into control from atum.owner_managed_model_control where singleton for update;
  if not control.dispatch_enabled then raise exception 'owner_managed_kill_switch' using errcode='55000'; end if;
  if target_subject_id is null or target_subject_id<>control.owner_subject_id then raise exception 'owner_managed_denied' using errcode='42501'; end if;
  select * into reservation_row from atum.owner_managed_reservations where id=target_reservation_id for update;
  if reservation_row.id is null or reservation_row.subject_id<>target_subject_id or reservation_row.status<>'dispatched'
    or reservation_row.expires_at<=now() then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
  select count(*)::integer,coalesce(sum(request_bytes),0),coalesce(sum(completion_tokens),0)
    into call_count,byte_count,completed_output from atum.owner_managed_provider_attempts
    where reservation_id=reservation_row.id;
  if target_request_bytes not between 1 and reservation_row.max_aggregate_request_bytes
    or call_count>=reservation_row.max_provider_calls
    or byte_count+target_request_bytes>reservation_row.max_aggregate_request_bytes
    or completed_output>=reservation_row.max_aggregate_output_tokens then
    raise exception 'owner_managed_provider_limit_exceeded' using errcode='22023';
  end if;
  insert into atum.owner_managed_provider_attempts(id,reservation_id,call_index,request_bytes,status)
    values(attempt_id,reservation_row.id,call_count+1,target_request_bytes,'authorized');
  return jsonb_build_object('attempt_id',attempt_id,'call_index',call_count+1,
    'access_alias',reservation_row.access_alias,'provider',reservation_row.provider,
    'provider_model',reservation_row.provider_model,
    'max_output_tokens',reservation_row.max_aggregate_output_tokens-completed_output);
end; $$;

revoke all on function atum.owner_managed_access_state_for_alias(text),
  atum.reserve_owner_managed_alias(text) from public,anon,authenticated,service_role;
grant execute on function atum.owner_managed_access_state_for_alias(text),
  atum.reserve_owner_managed_alias(text) to authenticated;
