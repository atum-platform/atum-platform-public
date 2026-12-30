-- Finalize a managed-model reservation immediately when the edge has durable
-- proof that no provider call remains billable. Ambiguous dispatch evidence
-- stays held for reconciliation; completed evidence is delegated to the
-- existing authoritative settlement function.

create function atum.finalize_owner_managed_unbilled_reservation(
  target_reservation_id uuid,
  target_subject_id uuid,
  reason text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  reservation_row atum.owner_managed_reservations%rowtype;
  attempt_count integer;
  authorized_count integer;
  completed_count integer;
begin
  if target_reservation_id is null
    or target_subject_id is null
    or reason is null
    or char_length(reason) not between 3 and 500 then
    raise exception 'owner_managed_finalization_invalid' using errcode = '22023';
  end if;

  select * into reservation_row
  from atum.owner_managed_reservations
  where id = target_reservation_id
  for update;

  if reservation_row.id is null or reservation_row.subject_id <> target_subject_id then
    raise exception 'owner_managed_reservation_invalid' using errcode = '22023';
  end if;

  if reservation_row.status in ('expired', 'revoked') then
    return jsonb_build_object('state', 'released');
  elsif reservation_row.status in ('settled', 'corrected') then
    return jsonb_build_object(
      'state', 'settled',
      'actual_microcredits', reservation_row.actual_microcredits
    );
  elsif reservation_row.status = 'reconciliation_pending' then
    return jsonb_build_object('state', 'reconciliation_pending');
  elsif reservation_row.status not in ('reserved', 'dispatched') then
    raise exception 'owner_managed_reservation_invalid' using errcode = '22023';
  end if;

  select count(*)::integer,
    count(*) filter (where status = 'authorized')::integer,
    count(*) filter (where status = 'completed')::integer
  into attempt_count, authorized_count, completed_count
  from atum.owner_managed_provider_attempts
  where reservation_id = reservation_row.id;

  if authorized_count > 0 then
    return jsonb_build_object(
      'state', 'in_flight',
      'reason', 'authorized_provider_attempt'
    );
  end if;

  if completed_count > 0 then
    return jsonb_build_object('state', 'settlement_required');
  end if;

  if reservation_row.status = 'reserved' and attempt_count > 0 then
    -- Provider attempts can only be authorized after dispatch, so this branch
    -- is defensive evidence handling for an otherwise unreachable state.
    update atum.owner_managed_reservations
    set status = 'reconciliation_pending',
      reconciliation_reason = 'attempt_on_reserved_state'
    where id = reservation_row.id;
    return jsonb_build_object(
      'state', 'reconciliation_pending',
      'reason', 'attempt_on_reserved_state'
    );
  end if;

  -- The only remaining dispatched evidence is zero attempts or attempts that
  -- have all been explicitly voided. Neither can be billed.
  insert into atum.owner_managed_allowance_events(
    event_key, grant_id, reservation_id, event_type, held_delta, reason
  ) values (
    (case when reservation_row.status = 'reserved'
      then 'release:'
      else 'release-unbilled:'
    end) || reservation_row.id,
    reservation_row.grant_id,
    reservation_row.id,
    'release',
    -reservation_row.quoted_microcredits,
    reason
  ) on conflict (event_key) do nothing;

  update atum.owner_managed_dispatch_claims
  set revoked_at = coalesce(revoked_at, now())
  where reservation_id = reservation_row.id;

  update atum.owner_managed_reservations
  set status = 'revoked',
    actual_microcredits = 0,
    reconciliation_reason = reason
  where id = reservation_row.id;

  return jsonb_build_object('state', 'released');
end;
$$;

revoke all on function atum.finalize_owner_managed_unbilled_reservation(uuid, uuid, text)
  from public, anon, authenticated, service_role;
grant execute on function atum.finalize_owner_managed_unbilled_reservation(uuid, uuid, text)
  to service_role;
