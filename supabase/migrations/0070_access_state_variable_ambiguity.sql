-- 0068's owner_managed_access_state_for_alias declared a PL/pgSQL variable
-- named grant_id, which collides with the grant_id column referenced in three
-- of its own queries and raises "column reference is ambiguous" the first time
-- the grant-backed path executes (caught by the full pgTAP suite; 0068 was
-- merged dark, so no hosted plane ever ran the broken path). Migrations are
-- immutable once merged, so this recreates the function with the variable
-- renamed and every column reference table-qualified.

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
  quote := ((alias_row.max_aggregate_input_tokens*alias_row.rate_cache_miss_100_picodollars
    + alias_row.max_aggregate_output_tokens::bigint*alias_row.rate_output_100_picodollars)+9999)/10000;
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
    'next_quote_microcredits',quote,'warning_percent',70,'urgent_percent',90);
end;
$$;

revoke all on function atum.owner_managed_access_state_for_alias(text)
  from public, anon, authenticated, service_role;
grant execute on function atum.owner_managed_access_state_for_alias(text) to authenticated;
