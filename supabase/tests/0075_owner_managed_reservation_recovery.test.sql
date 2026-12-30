begin;

create extension if not exists pgtap with schema extensions;
select plan(23);

select has_function(
  'atum',
  'finalize_owner_managed_unbilled_reservation',
  array['uuid', 'uuid', 'text'],
  'managed reservation recovery has one subject-bound service function'
);
select ok((select prosecdef from pg_proc where oid =
  'atum.finalize_owner_managed_unbilled_reservation(uuid,uuid,text)'::regprocedure),
  'recovery uses definer authority over the private allowance ledger');
select ok((select proconfig @> array['search_path=""'] from pg_proc where oid =
  'atum.finalize_owner_managed_unbilled_reservation(uuid,uuid,text)'::regprocedure),
  'recovery pins an empty search path');
select ok(not has_function_privilege('authenticated',
  'atum.finalize_owner_managed_unbilled_reservation(uuid,uuid,text)', 'EXECUTE'),
  'authenticated clients cannot finalize reservations');
select ok(not has_function_privilege('anon',
  'atum.finalize_owner_managed_unbilled_reservation(uuid,uuid,text)', 'EXECUTE'),
  'anonymous clients cannot finalize reservations');
select ok(not has_function_privilege('public',
  'atum.finalize_owner_managed_unbilled_reservation(uuid,uuid,text)', 'EXECUTE'),
  'public callers cannot finalize reservations');
select ok(has_function_privilege('service_role',
  'atum.finalize_owner_managed_unbilled_reservation(uuid,uuid,text)', 'EXECUTE'),
  'only the hosted service may finalize reservations');

insert into atum.owner_managed_grants(id, subject_id, issued_microcredits, status)
values (
  '75000000-0000-4000-8000-000000000001',
  '75000000-0000-4000-8000-000000000002',
  500000,
  'active'
);
insert into atum.owner_managed_allowance_events(
  event_key, grant_id, event_type, issued_delta, reason
) values (
  'issue:75000000-0000-4000-8000-000000000001',
  '75000000-0000-4000-8000-000000000001',
  'issue', 500000, '0075 fixture'
);

create function pg_temp.make_reservation(target_id uuid, target_status text)
returns void
language plpgsql
as $$
begin
  insert into atum.owner_managed_reservations(
    id, grant_id, subject_id, status, quoted_microcredits,
    access_alias, alias_version, provider, provider_model,
    provider_price_book_version, rate_cache_hit_100_picodollars,
    rate_cache_miss_100_picodollars, rate_output_100_picodollars,
    max_aggregate_input_tokens, max_aggregate_output_tokens,
    max_provider_calls, max_aggregate_request_bytes, expires_at, dispatched_at
  ) values (
    target_id,
    '75000000-0000-4000-8000-000000000001',
    '75000000-0000-4000-8000-000000000002',
    target_status,
    1000,
    'binh-minh', 'fixture-v1', 'deepseek', 'deepseek-v4-flash',
    'fixture-price', 28, 1400, 2800, 500000, 8192, 5, 400000,
    now() + interval '5 minutes',
    case when target_status = 'dispatched' then now() else null end
  );
  insert into atum.owner_managed_allowance_events(
    event_key, grant_id, reservation_id, event_type, held_delta, reason
  ) values (
    'hold:' || target_id,
    '75000000-0000-4000-8000-000000000001',
    target_id,
    'hold', 1000, '0075 fixture hold'
  );
end;
$$;

select pg_temp.make_reservation('75000000-0000-4000-8000-000000000010', 'reserved');
select is(
  atum.finalize_owner_managed_unbilled_reservation(
    '75000000-0000-4000-8000-000000000010',
    '75000000-0000-4000-8000-000000000002',
    'invalid_request_before_dispatch'
  )->>'state',
  'released',
  'an undispatched reservation releases immediately'
);
select is((select status from atum.owner_managed_reservations
  where id = '75000000-0000-4000-8000-000000000010'), 'revoked',
  'released reservation becomes terminal');
select is((select coalesce(sum(held_delta), 0)::bigint from atum.owner_managed_allowance_events
  where reservation_id = '75000000-0000-4000-8000-000000000010'), 0::bigint,
  'release exactly reverses the hold');
select is((select event_key from atum.owner_managed_allowance_events
  where reservation_id = '75000000-0000-4000-8000-000000000010'
    and event_type = 'release'),
  'release:75000000-0000-4000-8000-000000000010',
  'reserved recovery shares the existing release idempotency key');
select is(atum.finalize_owner_managed_unbilled_reservation(
  '75000000-0000-4000-8000-000000000010',
  '75000000-0000-4000-8000-000000000002',
  'idempotent_retry'
)->>'state', 'released', 'terminal release is idempotent');
select is((select count(*)::integer from atum.owner_managed_allowance_events
  where reservation_id = '75000000-0000-4000-8000-000000000010'
    and event_type = 'release'), 1, 'idempotent release appends one ledger event');

select pg_temp.make_reservation('75000000-0000-4000-8000-000000000020', 'dispatched');
insert into atum.owner_managed_provider_attempts(
  id, reservation_id, call_index, request_bytes, status, voided_at, void_reason
) values (
  '75000000-0000-4000-8000-000000000021',
  '75000000-0000-4000-8000-000000000020', 1, 100, 'voided', now(), 'clean rejection'
);
select is(atum.finalize_owner_managed_unbilled_reservation(
  '75000000-0000-4000-8000-000000000020',
  '75000000-0000-4000-8000-000000000002',
  'provider_request_rejected'
)->>'state', 'released', 'a dispatched reservation with only voided attempts releases');
select is((select status from atum.owner_managed_reservations
  where id = '75000000-0000-4000-8000-000000000020'), 'revoked',
  'void-only dispatch becomes terminal');

select pg_temp.make_reservation('75000000-0000-4000-8000-000000000030', 'dispatched');
insert into atum.owner_managed_provider_attempts(
  id, reservation_id, call_index, request_bytes, status,
  provider_request_id, provider_model, prompt_tokens,
  prompt_cache_hit_tokens, prompt_cache_miss_tokens, completion_tokens,
  reasoning_tokens, total_tokens, completed_at
) values (
  '75000000-0000-4000-8000-000000000031',
  '75000000-0000-4000-8000-000000000030', 1, 100, 'completed',
  'provider-0075', 'deepseek-v4-flash', 10, 4, 6, 5, 1, 15, now()
);
select is(atum.finalize_owner_managed_unbilled_reservation(
  '75000000-0000-4000-8000-000000000030',
  '75000000-0000-4000-8000-000000000002',
  'provider_call_limit_reached'
)->>'state', 'settlement_required', 'completed evidence is never released');
select is(atum.settle_owner_managed_provider_run(
  '75000000-0000-4000-8000-000000000030'
)->>'state', 'settled', 'existing authoritative settlement finishes completed evidence');

select pg_temp.make_reservation('75000000-0000-4000-8000-000000000040', 'dispatched');
insert into atum.owner_managed_provider_attempts(
  id, reservation_id, call_index, request_bytes, status
) values (
  '75000000-0000-4000-8000-000000000041',
  '75000000-0000-4000-8000-000000000040', 1, 100, 'authorized'
);
select is(atum.finalize_owner_managed_unbilled_reservation(
  '75000000-0000-4000-8000-000000000040',
  '75000000-0000-4000-8000-000000000002',
  'ambiguous_authorized_attempt'
)->>'state', 'in_flight', 'an authorized in-flight attempt is left for its owning request');
select is((select status from atum.owner_managed_reservations
  where id = '75000000-0000-4000-8000-000000000040'), 'dispatched',
  'in-flight finalization does not wedge the owning provider attempt');
select is((select coalesce(sum(held_delta), 0)::bigint from atum.owner_managed_allowance_events
  where reservation_id = '75000000-0000-4000-8000-000000000040'), 1000::bigint,
  'ambiguous evidence never releases its hold');

select throws_ok($$
  select atum.finalize_owner_managed_unbilled_reservation(
    '75000000-0000-4000-8000-000000000040',
    '75000000-0000-4000-8000-000000000099',
    'wrong_subject'
  )
$$, '22023', 'owner_managed_reservation_invalid',
  'service finalization remains bound to the authenticated subject');

select is((select actual_microcredits from atum.owner_managed_reservations
  where id = '75000000-0000-4000-8000-000000000020'), 0::bigint,
  'unbilled terminal records retain explicit zero actual cost');
select is((select reconciliation_reason from atum.owner_managed_reservations
  where id = '75000000-0000-4000-8000-000000000020'),
  'provider_request_rejected', 'terminal record retains the bounded reason');

select * from finish();
rollback;
