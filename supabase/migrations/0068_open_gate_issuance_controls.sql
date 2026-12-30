-- Bound public starter-grant issuance before the closed-beta gate opens.
-- Existing grants and ledger events remain untouched; only new public grants
-- use the configurable starter amount.

alter table atum.owner_managed_model_control
  add column issuance_ceiling_microcredits bigint not null default 50000000
    check (issuance_ceiling_microcredits between 500000 and 10000000000),
  add column daily_new_grant_limit integer not null default 100
    check (daily_new_grant_limit between 1 and 100000),
  add column starter_grant_microcredits bigint not null default 500000
    check (starter_grant_microcredits between 1 and 5000000),
  add column issuance_stop_reason text
    check (issuance_stop_reason is null or issuance_stop_reason in ('issuance_ceiling','daily_grant_limit'));

alter table atum.owner_managed_grants
  drop constraint owner_managed_grants_issued_microcredits_check,
  add constraint owner_managed_grants_issued_microcredits_check
    check (issued_microcredits between 1 and 5000000);

alter table atum.owner_managed_allowance_events
  drop constraint owner_managed_allowance_events_check,
  add constraint owner_managed_allowance_events_check check (
    (event_type = 'issue' and issued_delta between 1 and 5000000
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

create or replace function atum.ensure_public_managed_grant()
returns uuid
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  caller uuid := (select auth.uid());
  control atum.owner_managed_model_control%rowtype;
  grant_row atum.owner_managed_grants%rowtype;
  total_issued bigint;
  grants_today integer;
  refusal_reason text;
begin
  if caller is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  if not atum.public_managed_subject_eligible(caller) then return null; end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('atum.public-managed-grant:global-issuance', 0));
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('atum.public-managed-grant:' || caller::text, 0));

  select * into grant_row from atum.owner_managed_grants where subject_id = caller;
  if grant_row.id is not null then
    return case when grant_row.status = 'active' then grant_row.id else null end;
  end if;

  select * into control from atum.owner_managed_model_control where singleton for update;
  select coalesce(sum(issued_microcredits), 0) into total_issued from atum.owner_managed_grants;
  select count(*)::integer into grants_today from atum.owner_managed_grants
    where created_at >= date_trunc('day', now());

  if total_issued + control.starter_grant_microcredits > control.issuance_ceiling_microcredits then
    refusal_reason := 'issuance_ceiling';
  elsif grants_today >= control.daily_new_grant_limit then
    refusal_reason := 'daily_grant_limit';
  end if;

  if refusal_reason is not null then
    -- Write the disable exactly once per stop episode; later blocked callers
    -- during the same storm must not spam the control row or the event ledger.
    if control.dispatch_enabled or control.issuance_stop_reason is distinct from refusal_reason then
      update atum.owner_managed_model_control
      set dispatch_enabled = false, issuance_stop_reason = refusal_reason,
        updated_at = now(), updated_reason = refusal_reason where singleton;
      insert into atum.owner_managed_control_events(event_type, owner_subject_id, reason)
      values ('disable', caller, refusal_reason);
    end if;
    return null;
  end if;

  insert into atum.owner_managed_grants(subject_id, issued_microcredits)
  values (caller, control.starter_grant_microcredits) returning * into grant_row;
  insert into atum.owner_managed_allowance_events(
    event_key, grant_id, event_type, issued_delta, reason
  ) values ('issue:' || grant_row.id, grant_row.id, 'issue',
    control.starter_grant_microcredits, 'public_starter_allowance_v2');
  return grant_row.id;
end;
$$;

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
  grant_id uuid; issued bigint; settled bigint; held bigint;
  high_water bigint; remaining bigint; quote bigint; state text;
begin
  if (select auth.uid()) is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  select * into alias_row from atum.owner_managed_model_aliases
    where access_alias = target_access_alias and enabled;
  if alias_row.access_alias is null then
    raise exception 'owner_managed_alias_unavailable' using errcode = '22023';
  end if;
  grant_id := atum.ensure_public_managed_grant();
  select * into control from atum.owner_managed_model_control where singleton;
  if grant_id is null then
    state := coalesce(control.issuance_stop_reason, 'denied');
    return jsonb_build_object('state', state, 'access_alias', alias_row.access_alias);
  end if;
  select * into grant_row from atum.owner_managed_grants where id = grant_id;
  select coalesce(sum(issued_delta),0), coalesce(sum(settled_delta),0), coalesce(sum(held_delta),0)
    into issued,settled,held from atum.owner_managed_allowance_events where grant_id=grant_row.id;
  select coalesce(max(running_used),0) into high_water from (
    select sum(settled_delta+held_delta) over(order by id) running_used
    from atum.owner_managed_allowance_events where grant_id=grant_row.id
  ) history;
  remaining := issued-settled-held;
  quote := ((alias_row.max_aggregate_input_tokens*alias_row.rate_cache_miss_100_picodollars
    + alias_row.max_aggregate_output_tokens::bigint*alias_row.rate_output_100_picodollars)+9999)/10000;
  if not control.dispatch_enabled then state := coalesce(control.issuance_stop_reason,'kill_switch');
  elsif exists(select 1 from atum.owner_managed_reservations
    where grant_id=grant_row.id and status='reconciliation_pending') then state := 'reconciliation_pending';
  elsif remaining < quote then state := 'exhausted';
  elsif high_water*100 >= issued*90 then state := 'urgent';
  elsif high_water*100 >= issued*70 then state := 'warning';
  else state := 'ready'; end if;
  return jsonb_build_object(
    'state',state,'access_alias',alias_row.access_alias,'display_name',alias_row.display_name,
    'display_version',alias_row.display_version,'alias_version',alias_row.alias_version,
    'issued_microcredits',issued,'settled_microcredits',settled,'held_microcredits',held,
    'remaining_microcredits',remaining,'high_water_microcredits',high_water,
    'next_quote_microcredits',quote,'warning_percent',70,'urgent_percent',90);
end;
$$;

alter function atum.reserve_owner_managed_alias(text) rename to reserve_owner_managed_alias_v0066;
revoke all on function atum.reserve_owner_managed_alias_v0066(text) from public, anon, authenticated, service_role;

create function atum.reserve_owner_managed_alias(target_access_alias text)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare projected jsonb;
begin
  projected := atum.owner_managed_access_state_for_alias(target_access_alias);
  if projected->>'state' in ('issuance_ceiling','daily_grant_limit') then return projected; end if;
  return atum.reserve_owner_managed_alias_v0066(target_access_alias);
end;
$$;

create function atum.owner_managed_dispatch_status()
returns jsonb
language sql
stable
security definer
set search_path = ''
set timezone = 'UTC'
as $$
  select jsonb_build_object(
    'dispatch_enabled', control.dispatch_enabled,
    'issuance_stop_reason', control.issuance_stop_reason,
    'issuance_ceiling_microcredits', control.issuance_ceiling_microcredits,
    'daily_new_grant_limit', control.daily_new_grant_limit,
    'starter_grant_microcredits', control.starter_grant_microcredits,
    'total_issued_microcredits', (select coalesce(sum(issued_microcredits),0) from atum.owner_managed_grants),
    'grants_today', (select count(*) from atum.owner_managed_grants where created_at >= date_trunc('day',now())),
    'updated_at', control.updated_at,
    'updated_reason', control.updated_reason
  ) from atum.owner_managed_model_control control where singleton;
$$;

alter function atum.set_owner_managed_dispatch_enabled(boolean, text)
  rename to set_owner_managed_dispatch_enabled_v0066;
revoke all on function atum.set_owner_managed_dispatch_enabled_v0066(boolean, text)
  from public, anon, authenticated, service_role;

create function atum.set_owner_managed_dispatch_enabled(enable_dispatch boolean, reason text)
returns void
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
begin
  perform atum.set_owner_managed_dispatch_enabled_v0066(enable_dispatch, reason);
  if enable_dispatch then
    update atum.owner_managed_model_control
    set issuance_stop_reason = null where singleton;
  end if;
end;
$$;

revoke all on function atum.reserve_owner_managed_alias(text),
  atum.owner_managed_dispatch_status(),
  atum.set_owner_managed_dispatch_enabled(boolean, text)
  from public, anon, authenticated, service_role;
grant execute on function atum.reserve_owner_managed_alias(text) to authenticated;
grant execute on function atum.owner_managed_dispatch_status(),
  atum.set_owner_managed_dispatch_enabled(boolean, text) to service_role;
revoke execute on function atum.lookup_handle(text) from anon;
