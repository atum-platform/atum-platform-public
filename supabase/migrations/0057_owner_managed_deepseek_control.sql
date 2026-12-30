-- Owner-only managed DeepSeek allowance and dispatch authority. The migration
-- starts blocked, seeds no grant, and exposes no direct table authority.

create table atum.owner_managed_model_control (
  singleton boolean primary key default true check (singleton),
  dispatch_enabled boolean not null default false,
  owner_subject_id uuid unique,
  access_alias text not null default 'binh-minh' check (access_alias = 'binh-minh'),
  alias_version text not null default 'binh-minh-2026-08-20.1',
  provider text not null default 'deepseek' check (provider = 'deepseek'),
  provider_model text not null default 'deepseek-v4-flash',
  provider_price_book_version text not null default 'deepseek-v4-flash-2026-08-20-usd',
  rate_cache_hit_100_picodollars bigint not null default 28 check (rate_cache_hit_100_picodollars >= 0),
  rate_cache_miss_100_picodollars bigint not null default 1400 check (rate_cache_miss_100_picodollars >= 0),
  rate_output_100_picodollars bigint not null default 2800 check (rate_output_100_picodollars >= 0),
  max_aggregate_input_tokens bigint not null default 500000 check (max_aggregate_input_tokens between 1 and 500000),
  max_aggregate_output_tokens integer not null default 8192 check (max_aggregate_output_tokens between 1 and 8192),
  max_provider_calls integer not null default 5 check (max_provider_calls between 1 and 5),
  max_aggregate_request_bytes integer not null default 400000 check (max_aggregate_request_bytes between 1 and 400000),
  reservation_ttl_seconds integer not null default 300 check (reservation_ttl_seconds = 300),
  updated_at timestamptz not null default now(),
  updated_reason text not null default 'migration_default_blocked' check (char_length(updated_reason) between 3 and 500)
);

insert into atum.owner_managed_model_control(singleton) values (true);

create table atum.owner_managed_grants (
  id uuid primary key default gen_random_uuid(),
  subject_id uuid not null unique,
  issued_microcredits bigint not null check (issued_microcredits = 5000000),
  status text not null default 'active' check (status in ('active','revoked')),
  created_at timestamptz not null default now()
);

create table atum.owner_managed_reservations (
  id uuid primary key default gen_random_uuid(),
  grant_id uuid not null references atum.owner_managed_grants(id),
  subject_id uuid not null,
  status text not null check (status in (
    'reserved','dispatched','settled','reconciliation_pending','expired','corrected','revoked'
  )),
  quoted_microcredits bigint not null check (quoted_microcredits between 1 and 1000000),
  access_alias text not null,
  alias_version text not null,
  provider text not null,
  provider_model text not null,
  provider_price_book_version text not null,
  rate_cache_hit_100_picodollars bigint not null,
  rate_cache_miss_100_picodollars bigint not null,
  rate_output_100_picodollars bigint not null,
  max_aggregate_input_tokens bigint not null,
  max_aggregate_output_tokens integer not null,
  max_provider_calls integer not null,
  max_aggregate_request_bytes integer not null,
  expires_at timestamptz not null,
  dispatched_at timestamptz,
  settled_at timestamptz,
  shadow_run_id uuid unique references atum.commercial_shadow_runs(id),
  actual_microcredits bigint check (actual_microcredits >= 0),
  reconciliation_reason text check (reconciliation_reason is null or char_length(reconciliation_reason) between 3 and 500),
  created_at timestamptz not null default now(),
  check ((status = 'reserved' and dispatched_at is null) or status <> 'reserved')
);

create unique index owner_managed_one_live_reservation_idx
  on atum.owner_managed_reservations(grant_id)
  where status in ('reserved','dispatched','reconciliation_pending');

alter table atum.commercial_shadow_runs
  add constraint commercial_shadow_owner_reservation_unique unique(owner_reservation_id),
  add constraint commercial_shadow_owner_reservation_fk foreign key(owner_reservation_id)
    references atum.owner_managed_reservations(id);

create table atum.owner_managed_dispatch_claims (
  id uuid primary key default gen_random_uuid(),
  reservation_id uuid not null unique references atum.owner_managed_reservations(id),
  subject_id uuid not null,
  purpose text not null check (purpose = 'owner_managed_model_dispatch'),
  audience text not null check (audience = 'atum_deepseek_edge'),
  access_alias text not null,
  alias_version text not null,
  provider_model text not null,
  provider_price_book_version text not null,
  max_aggregate_input_tokens bigint not null,
  max_aggregate_output_tokens integer not null,
  max_provider_calls integer not null,
  max_aggregate_request_bytes integer not null,
  expires_at timestamptz not null,
  consumed_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz not null default now()
);

create table atum.owner_managed_provider_attempts (
  id uuid primary key default gen_random_uuid(),
  reservation_id uuid not null references atum.owner_managed_reservations(id),
  call_index integer not null check (call_index between 1 and 5),
  request_bytes integer not null check (request_bytes between 1 and 400000),
  status text not null check (status in ('authorized','completed','voided')),
  provider_request_id text,
  provider_model text,
  prompt_tokens bigint,
  prompt_cache_hit_tokens bigint,
  prompt_cache_miss_tokens bigint,
  completion_tokens bigint,
  reasoning_tokens bigint,
  total_tokens bigint,
  created_at timestamptz not null default now(),
  completed_at timestamptz,
  voided_at timestamptz,
  void_reason text check (void_reason is null or char_length(void_reason) between 3 and 500),
  unique(reservation_id,call_index),
  check (
    (status='authorized' and completed_at is null and voided_at is null and void_reason is null)
    or (status='completed' and completed_at is not null and voided_at is null and void_reason is null)
    or (status='voided' and completed_at is null and voided_at is not null and void_reason is not null)
  )
);

create table atum.owner_managed_allowance_events (
  id bigint generated always as identity primary key,
  event_key text not null unique check (char_length(event_key) between 8 and 200),
  grant_id uuid not null references atum.owner_managed_grants(id),
  reservation_id uuid references atum.owner_managed_reservations(id),
  event_type text not null check (event_type in ('issue','hold','settle','release','correction')),
  issued_delta bigint not null default 0,
  settled_delta bigint not null default 0,
  held_delta bigint not null default 0,
  reason text not null check (char_length(reason) between 3 and 500),
  created_at timestamptz not null default now(),
  check (
    (event_type = 'issue' and issued_delta = 5000000 and settled_delta = 0 and held_delta = 0 and reservation_id is null)
    or (event_type = 'hold' and issued_delta = 0 and settled_delta = 0 and held_delta > 0 and reservation_id is not null)
    or (event_type = 'settle' and issued_delta = 0 and settled_delta >= 0 and held_delta < 0 and reservation_id is not null)
    or (event_type = 'release' and issued_delta = 0 and settled_delta = 0 and held_delta < 0 and reservation_id is not null)
    or (event_type = 'correction' and issued_delta = 0 and settled_delta >= 0 and held_delta < 0 and reservation_id is not null)
  )
);

create table atum.owner_managed_control_events (
  id bigint generated always as identity primary key,
  event_type text not null check (event_type in ('configure','enable','disable')),
  owner_subject_id uuid,
  reason text not null check (char_length(reason) between 3 and 500),
  created_at timestamptz not null default now()
);

alter table atum.owner_managed_model_control enable row level security;
alter table atum.owner_managed_grants enable row level security;
alter table atum.owner_managed_reservations enable row level security;
alter table atum.owner_managed_dispatch_claims enable row level security;
alter table atum.owner_managed_provider_attempts enable row level security;
alter table atum.owner_managed_allowance_events enable row level security;
alter table atum.owner_managed_control_events enable row level security;

revoke all on atum.owner_managed_model_control, atum.owner_managed_grants,
  atum.owner_managed_reservations, atum.owner_managed_dispatch_claims,
  atum.owner_managed_provider_attempts, atum.owner_managed_allowance_events, atum.owner_managed_control_events
  from public,anon,authenticated,service_role;

create trigger owner_managed_allowance_events_append_only
  before update or delete on atum.owner_managed_allowance_events
  for each row execute function atum.guard_action_append_only();
create trigger owner_managed_control_events_append_only
  before update or delete on atum.owner_managed_control_events
  for each row execute function atum.guard_action_append_only();

create function atum.configure_owner_managed_access(target_subject_id uuid, reason text)
returns void language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
begin
  if target_subject_id is null or char_length(reason) not between 3 and 500 then
    raise exception 'owner_managed_configuration_invalid' using errcode = '22023';
  end if;
  perform 1 from atum.owner_managed_model_control where singleton for update;
  if exists(select 1 from atum.owner_managed_reservations where status in ('dispatched','reconciliation_pending'))
     and target_subject_id is distinct from (
       select owner_subject_id from atum.owner_managed_model_control where singleton
     ) then raise exception 'owner_managed_reconfiguration_blocked' using errcode='55000'; end if;
  insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,held_delta,reason)
    select 'release:'||reservation.id,reservation.grant_id,reservation.id,'release',-reservation.quoted_microcredits,
      'owner_reconfigured:'||reason
    from atum.owner_managed_reservations reservation where reservation.status='reserved'
    on conflict (event_key) do nothing;
  update atum.owner_managed_dispatch_claims claim set revoked_at=now()
    from atum.owner_managed_reservations reservation
    where claim.reservation_id=reservation.id and reservation.status='reserved' and claim.consumed_at is null;
  update atum.owner_managed_reservations set status='revoked' where status='reserved';
  update atum.owner_managed_model_control set owner_subject_id=target_subject_id,
    dispatch_enabled=false,updated_at=now(),updated_reason=reason where singleton;
  insert into atum.owner_managed_control_events(event_type,owner_subject_id,reason)
    values ('configure',target_subject_id,reason);
end; $$;

create function atum.provision_owner_managed_grant(reason text)
returns uuid language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare owner_id uuid; grant_row atum.owner_managed_grants%rowtype;
begin
  if char_length(reason) not between 3 and 500 then raise exception 'owner_managed_reason_invalid' using errcode='22023'; end if;
  select owner_subject_id into owner_id from atum.owner_managed_model_control where singleton for update;
  if owner_id is null then raise exception 'owner_managed_owner_unconfigured' using errcode='55000'; end if;
  select * into grant_row from atum.owner_managed_grants where subject_id=owner_id;
  if grant_row.id is not null then return grant_row.id; end if;
  insert into atum.owner_managed_grants(subject_id,issued_microcredits)
    values(owner_id,5000000) returning * into grant_row;
  insert into atum.owner_managed_allowance_events(event_key,grant_id,event_type,issued_delta,reason)
    values('issue:'||grant_row.id,grant_row.id,'issue',5000000,reason);
  return grant_row.id;
end; $$;

create function atum.set_owner_managed_dispatch_enabled(enable_dispatch boolean, reason text)
returns void language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
begin
  if char_length(reason) not between 3 and 500 then raise exception 'owner_managed_reason_invalid' using errcode='22023'; end if;
  if enable_dispatch and not exists(
    select 1 from atum.owner_managed_model_control control
    join atum.owner_managed_grants grant_row on grant_row.subject_id=control.owner_subject_id and grant_row.status='active'
    where control.singleton
  ) then raise exception 'owner_managed_grant_required' using errcode='55000'; end if;
  update atum.owner_managed_model_control set dispatch_enabled=enable_dispatch,
    updated_at=now(),updated_reason=reason where singleton;
  if not enable_dispatch then
    insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,held_delta,reason)
      select 'release:'||reservation.id,reservation.grant_id,reservation.id,'release',-reservation.quoted_microcredits,
        'kill_switch:'||reason
      from atum.owner_managed_reservations reservation where reservation.status='reserved'
      on conflict (event_key) do nothing;
    update atum.owner_managed_dispatch_claims claim set revoked_at=now()
      from atum.owner_managed_reservations reservation
      where claim.reservation_id=reservation.id and reservation.status='reserved' and claim.consumed_at is null;
    update atum.owner_managed_reservations set status='revoked'
      where status='reserved';
  end if;
  insert into atum.owner_managed_control_events(event_type,owner_subject_id,reason)
    select case when enable_dispatch then 'enable' else 'disable' end,owner_subject_id,reason
    from atum.owner_managed_model_control where singleton;
end; $$;

create function atum.owner_managed_access_state()
returns jsonb language plpgsql stable security definer set search_path = '' set timezone = 'UTC' as $$
declare caller uuid := (select auth.uid()); control atum.owner_managed_model_control%rowtype;
  grant_row atum.owner_managed_grants%rowtype; issued bigint; settled bigint; held bigint;
  high_water bigint; remaining bigint; quote bigint; state text;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  select * into control from atum.owner_managed_model_control where singleton;
  if control.owner_subject_id is null or caller <> control.owner_subject_id then
    return jsonb_build_object('state','denied','access_alias','binh-minh');
  end if;
  select * into grant_row from atum.owner_managed_grants where subject_id=caller and status='active';
  if grant_row.id is null then return jsonb_build_object('state','no_grant','access_alias',control.access_alias); end if;
  select coalesce(sum(issued_delta),0),coalesce(sum(settled_delta),0),coalesce(sum(held_delta),0)
    into issued,settled,held from atum.owner_managed_allowance_events where grant_id=grant_row.id;
  select coalesce(max(running_used),0) into high_water from (
    select sum(settled_delta+held_delta) over(order by id) running_used
    from atum.owner_managed_allowance_events where grant_id=grant_row.id
  ) history;
  remaining := issued-settled-held;
  quote := ((control.max_aggregate_input_tokens*control.rate_cache_miss_100_picodollars
    + control.max_aggregate_output_tokens::bigint*control.rate_output_100_picodollars)+9999)/10000;
  if not control.dispatch_enabled then state := 'kill_switch';
  elsif exists(select 1 from atum.owner_managed_reservations where grant_id=grant_row.id and status='reconciliation_pending') then state := 'reconciliation_pending';
  elsif remaining < quote then state := 'exhausted';
  elsif high_water*100 >= issued*90 then state := 'urgent';
  elsif high_water*100 >= issued*70 then state := 'warning';
  else state := 'ready'; end if;
  return jsonb_build_object('state',state,'access_alias',control.access_alias,'alias_version',control.alias_version,
    'issued_microcredits',issued,'settled_microcredits',settled,'held_microcredits',held,
    'remaining_microcredits',remaining,'high_water_microcredits',high_water,'next_quote_microcredits',quote,
    'warning_percent',70,'urgent_percent',90);
end; $$;

create function atum.reserve_owner_managed_run()
returns jsonb language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare caller uuid := (select auth.uid()); control atum.owner_managed_model_control%rowtype;
  grant_row atum.owner_managed_grants%rowtype; reservation_id uuid := gen_random_uuid(); claim_id uuid := gen_random_uuid();
  issued bigint; settled bigint; held bigint; quote bigint; expiry timestamptz; stale record;
begin
  if caller is null then raise exception 'authentication_required' using errcode='42501'; end if;
  select * into control from atum.owner_managed_model_control where singleton for update;
  if control.owner_subject_id is null or caller <> control.owner_subject_id then raise exception 'owner_managed_denied' using errcode='42501'; end if;
  if not control.dispatch_enabled then raise exception 'owner_managed_kill_switch' using errcode='55000'; end if;
  select * into grant_row from atum.owner_managed_grants where subject_id=caller and status='active' for update;
  if grant_row.id is null then raise exception 'owner_managed_no_grant' using errcode='42501'; end if;
  insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,held_delta,reason)
    select 'release:'||reservation.id,reservation.grant_id,reservation.id,'release',-reservation.quoted_microcredits,
      'undispatched_reservation_expired'
    from atum.owner_managed_reservations reservation
    where reservation.grant_id=grant_row.id and reservation.status='reserved' and reservation.expires_at<=now()
    on conflict (event_key) do nothing;
  update atum.owner_managed_dispatch_claims claim set revoked_at=now()
    from atum.owner_managed_reservations reservation
    where claim.reservation_id=reservation.id and reservation.grant_id=grant_row.id
      and reservation.status='reserved' and reservation.expires_at<=now() and claim.consumed_at is null;
  update atum.owner_managed_reservations set status='expired'
    where grant_id=grant_row.id and status='reserved' and expires_at<=now();
  for stale in
    select reservation.id from atum.owner_managed_reservations reservation
      where reservation.grant_id=grant_row.id and reservation.status='dispatched'
        and reservation.expires_at<=now() for update
  loop
    if exists(select 1 from atum.owner_managed_provider_attempts attempt
         where attempt.reservation_id=stale.id and attempt.status='completed')
       and not exists(select 1 from atum.owner_managed_provider_attempts attempt
         where attempt.reservation_id=stale.id and attempt.status='authorized') then
      perform atum.settle_owner_managed_provider_run(stale.id);
    elsif exists(select 1 from atum.owner_managed_provider_attempts attempt
         where attempt.reservation_id=stale.id)
       and not exists(select 1 from atum.owner_managed_provider_attempts attempt
         where attempt.reservation_id=stale.id and attempt.status<>'voided') then
      insert into atum.owner_managed_allowance_events(
        event_key,grant_id,reservation_id,event_type,held_delta,reason
      ) select 'release-unbilled:'||reservation.id,reservation.grant_id,reservation.id,'release',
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
  quote := ((control.max_aggregate_input_tokens*control.rate_cache_miss_100_picodollars
    + control.max_aggregate_output_tokens::bigint*control.rate_output_100_picodollars)+9999)/10000;
  if quote > 1000000 then raise exception 'owner_managed_quote_too_large' using errcode='22023'; end if;
  select coalesce(sum(issued_delta),0),coalesce(sum(settled_delta),0),coalesce(sum(held_delta),0)
    into issued,settled,held from atum.owner_managed_allowance_events where grant_id=grant_row.id;
  if issued-settled-held < quote then raise exception 'owner_managed_exhausted' using errcode='22023'; end if;
  expiry := now()+make_interval(secs=>control.reservation_ttl_seconds);
  insert into atum.owner_managed_reservations(id,grant_id,subject_id,status,quoted_microcredits,
    access_alias,alias_version,provider,provider_model,provider_price_book_version,
    rate_cache_hit_100_picodollars,rate_cache_miss_100_picodollars,rate_output_100_picodollars,
    max_aggregate_input_tokens,max_aggregate_output_tokens,max_provider_calls,max_aggregate_request_bytes,expires_at)
  values(reservation_id,grant_row.id,caller,'reserved',quote,control.access_alias,control.alias_version,
    control.provider,control.provider_model,control.provider_price_book_version,
    control.rate_cache_hit_100_picodollars,control.rate_cache_miss_100_picodollars,
    control.rate_output_100_picodollars,
    control.max_aggregate_input_tokens,control.max_aggregate_output_tokens,control.max_provider_calls,
    control.max_aggregate_request_bytes,expiry);
  insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,held_delta,reason)
    values('hold:'||reservation_id,grant_row.id,reservation_id,'hold',quote,'pre_dispatch_reservation');
  insert into atum.owner_managed_dispatch_claims(id,reservation_id,subject_id,purpose,audience,
    access_alias,alias_version,provider_model,provider_price_book_version,max_aggregate_input_tokens,
    max_aggregate_output_tokens,max_provider_calls,max_aggregate_request_bytes,expires_at)
  values(claim_id,reservation_id,caller,'owner_managed_model_dispatch','atum_deepseek_edge',
    control.access_alias,control.alias_version,control.provider_model,control.provider_price_book_version,
    control.max_aggregate_input_tokens,control.max_aggregate_output_tokens,control.max_provider_calls,
    control.max_aggregate_request_bytes,expiry);
  return jsonb_build_object('reservation_id',reservation_id,'claim_id',claim_id,'expires_at',expiry,
    'access_alias',control.access_alias,'alias_version',control.alias_version,'provider_model',control.provider_model,
    'provider_price_book_version',control.provider_price_book_version,'quoted_microcredits',quote,
    'max_aggregate_input_tokens',control.max_aggregate_input_tokens,
    'max_aggregate_output_tokens',control.max_aggregate_output_tokens,'max_provider_calls',control.max_provider_calls,
    'max_aggregate_request_bytes',control.max_aggregate_request_bytes);
end; $$;

create function atum.consume_owner_managed_dispatch_claim(target_claim_id uuid)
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
    'provider_model',claim_row.provider_model,'provider_price_book_version',claim_row.provider_price_book_version,
    'max_aggregate_input_tokens',claim_row.max_aggregate_input_tokens,
    'max_aggregate_output_tokens',claim_row.max_aggregate_output_tokens,'max_provider_calls',claim_row.max_provider_calls,
    'max_aggregate_request_bytes',claim_row.max_aggregate_request_bytes);
end; $$;

create function atum.authorize_owner_managed_provider_call(
  target_reservation_id uuid, target_subject_id uuid, target_request_bytes integer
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
    into call_count,byte_count,completed_output
    from atum.owner_managed_provider_attempts where reservation_id=reservation_row.id;
  if target_request_bytes not between 1 and reservation_row.max_aggregate_request_bytes
    or call_count>=reservation_row.max_provider_calls
    or byte_count+target_request_bytes>reservation_row.max_aggregate_request_bytes
    or completed_output>=reservation_row.max_aggregate_output_tokens then
    raise exception 'owner_managed_provider_limit_exceeded' using errcode='22023';
  end if;
  insert into atum.owner_managed_provider_attempts(id,reservation_id,call_index,request_bytes,status)
    values(attempt_id,reservation_row.id,call_count+1,target_request_bytes,'authorized');
  return jsonb_build_object('attempt_id',attempt_id,'call_index',call_count+1,
    'provider_model',reservation_row.provider_model,
    'max_output_tokens',reservation_row.max_aggregate_output_tokens-completed_output);
end; $$;

create function atum.record_owner_managed_provider_usage(target_attempt_id uuid, payload jsonb)
returns void language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare attempt_row atum.owner_managed_provider_attempts%rowtype; reservation_row atum.owner_managed_reservations%rowtype;
  prompt_count bigint; hit_count bigint; miss_count bigint; output_count bigint; reasoning_count bigint; total_count bigint;
begin
  if jsonb_typeof(payload)<>'object' or exists(
    select 1 from jsonb_object_keys(payload) key where key<>all(array[
      'provider_request_id','provider_model','prompt_tokens','prompt_cache_hit_tokens',
      'prompt_cache_miss_tokens','completion_tokens','reasoning_tokens','total_tokens'
    ])
  ) or (select count(*) from jsonb_object_keys(payload))<>8 then
    raise exception 'owner_managed_provider_usage_invalid' using errcode='22023';
  end if;
  select * into attempt_row from atum.owner_managed_provider_attempts where id=target_attempt_id for update;
  if attempt_row.status<>'authorized' then raise exception 'owner_managed_provider_attempt_invalid' using errcode='22023'; end if;
  select * into reservation_row from atum.owner_managed_reservations where id=attempt_row.reservation_id;
  if reservation_row.status<>'dispatched' then
    raise exception 'owner_managed_reservation_invalid' using errcode='22023';
  end if;
  begin
    prompt_count := (payload->>'prompt_tokens')::bigint; hit_count := (payload->>'prompt_cache_hit_tokens')::bigint;
    miss_count := (payload->>'prompt_cache_miss_tokens')::bigint; output_count := (payload->>'completion_tokens')::bigint;
    reasoning_count := (payload->>'reasoning_tokens')::bigint; total_count := (payload->>'total_tokens')::bigint;
  exception when others then raise exception 'owner_managed_provider_usage_invalid' using errcode='22023'; end;
  if least(prompt_count,hit_count,miss_count,output_count,reasoning_count,total_count)<0
    or prompt_count<>hit_count+miss_count or total_count<>prompt_count+output_count or reasoning_count>output_count
    or char_length(payload->>'provider_request_id') not between 1 and 200
    or payload->>'provider_model'<>reservation_row.provider_model then
    raise exception 'owner_managed_provider_usage_invalid' using errcode='22023';
  end if;
  update atum.owner_managed_provider_attempts set status='completed',provider_request_id=payload->>'provider_request_id',
    provider_model=payload->>'provider_model',prompt_tokens=prompt_count,prompt_cache_hit_tokens=hit_count,
    prompt_cache_miss_tokens=miss_count,completion_tokens=output_count,reasoning_tokens=reasoning_count,
    total_tokens=total_count,completed_at=now() where id=attempt_row.id;
end; $$;

create function atum.void_owner_managed_provider_attempt(target_attempt_id uuid, reason text)
returns void language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare attempt_row atum.owner_managed_provider_attempts%rowtype;
begin
  if char_length(reason) not between 3 and 500 then raise exception 'owner_managed_reason_invalid' using errcode='22023'; end if;
  select * into attempt_row from atum.owner_managed_provider_attempts where id=target_attempt_id for update;
  if attempt_row.status<>'authorized' or not exists(
    select 1 from atum.owner_managed_reservations reservation
      where reservation.id=attempt_row.reservation_id and reservation.status='dispatched'
  ) then raise exception 'owner_managed_provider_attempt_invalid' using errcode='22023'; end if;
  update atum.owner_managed_provider_attempts set status='voided',voided_at=now(),void_reason=reason
    where id=attempt_row.id;
end; $$;

create function atum.settle_owner_managed_provider_run(target_reservation_id uuid)
returns jsonb language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare reservation_row atum.owner_managed_reservations%rowtype;
  attempts integer; completed integer; authorized integer; prompt_count bigint; output_count bigint;
  hit_count bigint; miss_count bigint; actual bigint;
begin
  select * into reservation_row from atum.owner_managed_reservations where id=target_reservation_id for update;
  if reservation_row.status='settled' then return jsonb_build_object('state','settled','actual_microcredits',reservation_row.actual_microcredits); end if;
  if reservation_row.status<>'dispatched' then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
  select count(*)::integer,count(*) filter(where status='completed')::integer,
    count(*) filter(where status='authorized')::integer,
    coalesce(sum(prompt_tokens),0),coalesce(sum(completion_tokens),0),
    coalesce(sum(prompt_cache_hit_tokens),0),coalesce(sum(prompt_cache_miss_tokens),0)
    into attempts,completed,authorized,prompt_count,output_count,hit_count,miss_count
    from atum.owner_managed_provider_attempts where reservation_id=reservation_row.id;
  if completed<1 or authorized>0 or attempts>reservation_row.max_provider_calls
    or prompt_count>reservation_row.max_aggregate_input_tokens or output_count>reservation_row.max_aggregate_output_tokens then
    update atum.owner_managed_reservations set status='reconciliation_pending',
      reconciliation_reason='provider_attempt_evidence_incomplete_or_over_limit' where id=reservation_row.id;
    return jsonb_build_object('state','reconciliation_pending','reason','provider_attempt_evidence_incomplete_or_over_limit');
  end if;
  actual := ((hit_count*reservation_row.rate_cache_hit_100_picodollars
    + miss_count*reservation_row.rate_cache_miss_100_picodollars
    + output_count*reservation_row.rate_output_100_picodollars)+9999)/10000;
  if actual>reservation_row.quoted_microcredits then
    update atum.owner_managed_reservations set status='reconciliation_pending',actual_microcredits=actual,
      reconciliation_reason='settlement_above_reservation' where id=reservation_row.id;
    return jsonb_build_object('state','reconciliation_pending','reason','settlement_above_reservation');
  end if;
  update atum.owner_managed_reservations set status='settled',actual_microcredits=actual,settled_at=now()
    where id=reservation_row.id;
  insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,settled_delta,held_delta,reason)
    values('settle:'||reservation_row.id,reservation_row.grant_id,reservation_row.id,'settle',actual,
      -reservation_row.quoted_microcredits,'authoritative_provider_attempts');
  return jsonb_build_object('state','settled','actual_microcredits',actual);
end; $$;

create function atum.mark_owner_managed_reconciliation(target_reservation_id uuid, reason text)
returns void language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
begin
  if char_length(reason) not between 3 and 500 then raise exception 'owner_managed_reason_invalid' using errcode='22023'; end if;
  update atum.owner_managed_reservations set status='reconciliation_pending',reconciliation_reason=reason
    where id=target_reservation_id and status='dispatched';
  if not found then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
end; $$;

create function atum.correct_owner_managed_reconciliation(target_reservation_id uuid, p_actual_microcredits bigint, reason text)
returns void language plpgsql security definer set search_path = '' set timezone = 'UTC' as $$
declare reservation_row atum.owner_managed_reservations%rowtype; issued bigint; settled bigint; held bigint;
begin
  if p_actual_microcredits not between 0 and 1000000 or char_length(reason) not between 3 and 500 then
    raise exception 'owner_managed_correction_invalid' using errcode='22023';
  end if;
  select * into reservation_row from atum.owner_managed_reservations where id=target_reservation_id for update;
  if reservation_row.status<>'reconciliation_pending' then raise exception 'owner_managed_reservation_invalid' using errcode='22023'; end if;
  perform 1 from atum.owner_managed_grants where id=reservation_row.grant_id for update;
  select coalesce(sum(issued_delta),0),coalesce(sum(settled_delta),0),coalesce(sum(held_delta),0)
    into issued,settled,held from atum.owner_managed_allowance_events where grant_id=reservation_row.grant_id;
  if issued-settled-(held-reservation_row.quoted_microcredits)<p_actual_microcredits then
    raise exception 'owner_managed_correction_exceeds_allowance' using errcode='22023';
  end if;
  update atum.owner_managed_reservations set status='corrected',actual_microcredits=p_actual_microcredits,
    settled_at=now(),reconciliation_reason=reason where id=reservation_row.id;
  insert into atum.owner_managed_allowance_events(event_key,grant_id,reservation_id,event_type,settled_delta,held_delta,reason)
    values('correction:'||reservation_row.id,reservation_row.grant_id,reservation_row.id,'correction',p_actual_microcredits,
      -reservation_row.quoted_microcredits,reason);
end; $$;

create function atum.owner_managed_reconciliation_snapshot(target_reservation_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' set timezone = 'UTC' as $$
declare reservation_row atum.owner_managed_reservations%rowtype;
  issued bigint; settled bigint; held bigint;
begin
  select * into reservation_row from atum.owner_managed_reservations where id=target_reservation_id;
  if reservation_row.id is null then
    raise exception 'owner_managed_reservation_not_found' using errcode='22023';
  end if;
  select coalesce(sum(issued_delta),0),coalesce(sum(settled_delta),0),coalesce(sum(held_delta),0)
    into issued,settled,held from atum.owner_managed_allowance_events where grant_id=reservation_row.grant_id;
  return jsonb_build_object(
    'reservation_id',reservation_row.id,'status',reservation_row.status,
    'quoted_microcredits',reservation_row.quoted_microcredits,
    'actual_microcredits',reservation_row.actual_microcredits,
    'reconciliation_reason',reservation_row.reconciliation_reason,
    'issued_microcredits',issued,'settled_microcredits',settled,
    'held_microcredits',held,'remaining_microcredits',issued-settled-held
  );
end; $$;

revoke all on function atum.configure_owner_managed_access(uuid,text),
  atum.provision_owner_managed_grant(text),atum.set_owner_managed_dispatch_enabled(boolean,text),
  atum.owner_managed_access_state(),atum.reserve_owner_managed_run(),
  atum.consume_owner_managed_dispatch_claim(uuid),
  atum.authorize_owner_managed_provider_call(uuid,uuid,integer),
  atum.record_owner_managed_provider_usage(uuid,jsonb),atum.void_owner_managed_provider_attempt(uuid,text),
  atum.settle_owner_managed_provider_run(uuid),
  atum.mark_owner_managed_reconciliation(uuid,text),atum.correct_owner_managed_reconciliation(uuid,bigint,text),
  atum.owner_managed_reconciliation_snapshot(uuid)
  from public,anon,authenticated;
grant execute on function atum.configure_owner_managed_access(uuid,text),
  atum.provision_owner_managed_grant(text),atum.set_owner_managed_dispatch_enabled(boolean,text),
  atum.mark_owner_managed_reconciliation(uuid,text),
  atum.correct_owner_managed_reconciliation(uuid,bigint,text),
  atum.owner_managed_reconciliation_snapshot(uuid),
  atum.authorize_owner_managed_provider_call(uuid,uuid,integer),
  atum.record_owner_managed_provider_usage(uuid,jsonb),atum.void_owner_managed_provider_attempt(uuid,text),
  atum.settle_owner_managed_provider_run(uuid) to service_role;
grant execute on function atum.owner_managed_access_state(),atum.reserve_owner_managed_run(),
  atum.consume_owner_managed_dispatch_claim(uuid) to authenticated;
