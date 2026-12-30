begin;

create extension if not exists pgtap with schema extensions;
select plan(58);

-- Surface -------------------------------------------------------------------

select has_function('atum', 'set_owner_managed_grant_allowance', array['uuid', 'text', 'bigint', 'text'],
  'operators have one exact per-account allowance setter');
select ok(has_function_privilege('service_role',
  'atum.set_owner_managed_grant_allowance(uuid,text,bigint,text)', 'EXECUTE'),
  'the hosted service may set an account allowance');
select ok(not has_function_privilege('authenticated',
  'atum.set_owner_managed_grant_allowance(uuid,text,bigint,text)', 'EXECUTE'),
  'clients cannot set their own allowance');
select ok(not has_function_privilege('anon',
  'atum.set_owner_managed_grant_allowance(uuid,text,bigint,text)', 'EXECUTE'),
  'anonymous callers cannot set an allowance');

select has_function('atum', 'owner_managed_usage_history', array['integer'],
  'accounts have one caller-bound usage history read');
select ok(has_function_privilege('authenticated', 'atum.owner_managed_usage_history(integer)', 'EXECUTE'),
  'authenticated accounts may read their own turns');
select ok(not has_function_privilege('anon', 'atum.owner_managed_usage_history(integer)', 'EXECUTE'),
  'anonymous callers cannot read usage history');
select ok(not has_function_privilege('service_role', 'atum.owner_managed_usage_history(integer)', 'EXECUTE'),
  'usage history is caller-bound, not a service listing');

select ok(not has_function_privilege('authenticated',
  'atum.owner_managed_turn_hold_microcredits(bigint,bigint,integer)', 'EXECUTE'),
  'the hold estimate helper is internal');
select is(atum.owner_managed_turn_hold_microcredits(1400, 2800, 8192), 6774::bigint,
  'the hold is one conservative single-call estimate at the alias rates');
select ok((select pg_get_constraintdef(oid) from pg_constraint
  where conname = 'owner_managed_provider_attempts_call_index_check') ~ '>= 1',
  'provider attempts are no longer capped at five per reservation');
select ok((select pg_get_constraintdef(oid) from pg_constraint
  where conname = 'owner_managed_allowance_events_check') ~ 'adjust',
  'the allowance ledger accepts append-only adjustments');

-- Fixtures ------------------------------------------------------------------

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('76000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'm76-owner@example.test', '', now(), '{}', '{}', now(), now()),
  ('76000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'm76-member@example.test', '', now(), '{}', '{}', now(), now());
insert into atum.account_memberships(user_id, status, email_verified) values
  ('76000000-0000-4000-8000-000000000001', 'active', true),
  ('76000000-0000-4000-8000-000000000002', 'active', true);
update atum_private.beta_access_settings set enforced = false where singleton;

select atum.configure_owner_managed_access('76000000-0000-4000-8000-000000000001', '0076 owner fixture');
select atum.provision_owner_managed_grant('0076 owner allowance');
select atum.set_owner_managed_dispatch_enabled(true, '0076 dispatch fixture');

-- Operator allowance ---------------------------------------------------------

select throws_ok($$select atum.set_owner_managed_grant_allowance(null, null, 2000000, '0076 no target')$$,
  '22023', 'owner_managed_allowance_target_invalid', 'exactly one of subject or email is required');
select throws_ok($$select atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000002', 'm76-member@example.test', 2000000, '0076 two targets')$$,
  '22023', 'owner_managed_allowance_target_invalid', 'subject and email together are rejected');
select throws_ok($$select atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000002', null, 0, '0076 zero')$$,
  '22023', 'owner_managed_allowance_invalid', 'an allowance must be at least one microcredit');
select throws_ok($$select atum.set_owner_managed_grant_allowance(
  null, 'nobody@example.test', 2000000, '0076 unknown email')$$,
  '22023', 'owner_managed_subject_unknown', 'an unknown email fails closed');

select is((atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000002', null, 2000000, '0076 member two dollars')->>'issued_microcredits')::bigint,
  2000000::bigint, 'a first allowance creates the grant at the exact amount');
select is((select issued_microcredits from atum.owner_managed_grants
  where subject_id = '76000000-0000-4000-8000-000000000002'), 2000000::bigint,
  'the grant row records the exact allowance');
select is((select count(*)::integer from atum.owner_managed_allowance_events events
  join atum.owner_managed_grants grants on grants.id = events.grant_id
  where grants.subject_id = '76000000-0000-4000-8000-000000000002'
    and events.event_type = 'issue' and events.issued_delta = 2000000), 1,
  'a first allowance is one append-only issue event');

select is((atum.set_owner_managed_grant_allowance(
  null, ' M76-Member@Example.Test ', 1500000, '0076 lower by email')->>'remaining_microcredits')::bigint,
  1500000::bigint, 'an email target resolves case-insensitively and lowers the allowance');
select is((select issued_delta from atum.owner_managed_allowance_events events
  join atum.owner_managed_grants grants on grants.id = events.grant_id
  where grants.subject_id = '76000000-0000-4000-8000-000000000002' and events.event_type = 'adjust'),
  -500000::bigint, 'lowering appends one negative adjust event');
select is((select issued_microcredits from atum.owner_managed_grants
  where subject_id = '76000000-0000-4000-8000-000000000002'), 1500000::bigint,
  'the grant row follows the adjusted allowance');
select atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000002', null, 1500000, '0076 no-op');
select is((select count(*)::integer from atum.owner_managed_allowance_events events
  join atum.owner_managed_grants grants on grants.id = events.grant_id
  where grants.subject_id = '76000000-0000-4000-8000-000000000002' and events.event_type = 'adjust'), 1,
  'setting the same allowance again appends nothing');
select is((atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000001', null, 2000000, '0076 owner two dollars')->>'remaining_microcredits')::bigint,
  2000000::bigint, 'an existing five-dollar owner grant can be lowered to two dollars');

-- Access state ----------------------------------------------------------------

select set_config('request.jwt.claim.sub', '76000000-0000-4000-8000-000000000002', true);
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'ready',
  'a funded member is ready');
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'next_quote_microcredits')::bigint,
  6774::bigint, 'the projected next hold is the single-call estimate');
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'last_turn_microcredits')::bigint,
  0::bigint, 'no settled turn projects a zero last-turn cost');
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'last_24h_microcredits')::bigint,
  0::bigint, 'no settled turn projects zero recent spend');
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'issued_microcredits')::bigint,
  1500000::bigint, 'the projected allowance follows the ledger');

-- A seven-call tool turn -------------------------------------------------------

select set_config('test.long_turn', (atum.reserve_owner_managed_alias('binh-minh')->>'reservation_id'), true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id = current_setting('test.long_turn')::uuid));
update atum.owner_managed_reservations set expires_at = now() + interval '10 seconds'
  where id = current_setting('test.long_turn')::uuid;

do $$
declare call integer; attempt uuid;
begin
  for call in 1..7 loop
    attempt := (atum.authorize_owner_managed_provider_call(
      current_setting('test.long_turn')::uuid, '76000000-0000-4000-8000-000000000002', 3000)->>'attempt_id')::uuid;
    perform atum.record_owner_managed_provider_usage(attempt, jsonb_build_object(
      'provider_request_id', 'long-turn-' || call, 'provider_model', 'deepseek-v4-flash',
      'prompt_tokens', 1000, 'prompt_cache_hit_tokens', 0, 'prompt_cache_miss_tokens', 1000,
      'completion_tokens', 100, 'reasoning_tokens', 0, 'total_tokens', 1100));
  end loop;
end $$;

select is((select count(*)::integer from atum.owner_managed_provider_attempts
  where reservation_id = current_setting('test.long_turn')::uuid and status = 'completed'), 7,
  'seven provider calls complete inside one reservation');
select is((select max(call_index) from atum.owner_managed_provider_attempts
  where reservation_id = current_setting('test.long_turn')::uuid), 7,
  'call indexes run past the retired ceiling');
select ok((select expires_at from atum.owner_managed_reservations
  where id = current_setting('test.long_turn')::uuid) > now() + interval '200 seconds',
  'each authorized call slides the reservation expiry forward');
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'held_microcredits')::bigint,
  6774::bigint, 'the turn holds only the single-call estimate while running');
select is(atum.settle_owner_managed_provider_run(current_setting('test.long_turn')::uuid)->>'state', 'settled',
  'a seven-call turn settles');
select is((select actual_microcredits from atum.owner_managed_reservations
  where id = current_setting('test.long_turn')::uuid), 1176::bigint,
  'settlement bills the authoritative token sums at the pinned rates');
select ok(exists(select 1 from atum.owner_managed_allowance_events
  where reservation_id = current_setting('test.long_turn')::uuid
    and event_type = 'settle' and settled_delta = 1176 and held_delta = -6774),
  'the settle event bills actual usage and releases exactly the hold');
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'remaining_microcredits')::bigint,
  1498824::bigint, 'remaining allowance reflects actual spend, not the hold');
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'last_turn_microcredits')::bigint,
  1176::bigint, 'the access state projects the last settled turn cost');
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'last_turn_provider_calls')::integer,
  7, 'the access state projects the last turn call count');
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'last_24h_microcredits')::bigint,
  1176::bigint, 'the access state projects recent spend');
select is(jsonb_array_length(atum.owner_managed_usage_history(20)), 1,
  'usage history lists the account turns');
select is((atum.owner_managed_usage_history(20)->0->>'provider_calls')::integer, 7,
  'usage history reports calls per turn');
select is((atum.owner_managed_usage_history(20)->0->>'actual_microcredits')::bigint, 1176::bigint,
  'usage history reports the settled cost');
select is((atum.owner_managed_usage_history(20)->0->>'completion_tokens')::bigint, 700::bigint,
  'usage history reports token sums');
select set_config('request.jwt.claim.sub', '76000000-0000-4000-8000-000000000001', true);
select is(jsonb_array_length(atum.owner_managed_usage_history(20)), 0,
  'usage history is bound to the caller');
select set_config('request.jwt.claim.sub', '', true);
select throws_ok($$select atum.owner_managed_usage_history(20)$$, '42501', 'authentication_required',
  'unauthenticated callers cannot read usage history');

-- Mid-turn exhaustion --------------------------------------------------------

select set_config('request.jwt.claim.sub', '76000000-0000-4000-8000-000000000002', true);
select atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000002', null, 1176 + 7000, '0076 nearly exhausted');
select set_config('test.tight_turn', (atum.reserve_owner_managed_alias('binh-minh')->>'reservation_id'), true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id = current_setting('test.tight_turn')::uuid));
select throws_ok(format('select atum.authorize_owner_managed_provider_call(%L::uuid,%L::uuid,300000)',
  current_setting('test.tight_turn'), '76000000-0000-4000-8000-000000000002'),
  '22023', 'owner_managed_exhausted', 'a call the remaining allowance cannot fund is refused');
select set_config('test.tight_attempt', (atum.authorize_owner_managed_provider_call(
  current_setting('test.tight_turn')::uuid, '76000000-0000-4000-8000-000000000002', 3)->>'attempt_id'), true);
select ok(current_setting('test.tight_attempt') <> '', 'a call the allowance can fund proceeds');
select atum.record_owner_managed_provider_usage(current_setting('test.tight_attempt')::uuid, jsonb_build_object(
  'provider_request_id', 'tight-1', 'provider_model', 'deepseek-v4-flash',
  'prompt_tokens', 40000, 'prompt_cache_hit_tokens', 0, 'prompt_cache_miss_tokens', 40000,
  'completion_tokens', 0, 'reasoning_tokens', 0, 'total_tokens', 40000));
select throws_ok(format('select atum.authorize_owner_managed_provider_call(%L::uuid,%L::uuid,3)',
  current_setting('test.tight_turn'), '76000000-0000-4000-8000-000000000002'),
  '22023', 'owner_managed_exhausted', 'accrued cost inside the turn counts against the allowance');
select is(atum.settle_owner_managed_provider_run(current_setting('test.tight_turn')::uuid)->>'actual_microcredits',
  '5600', 'the exhausted turn settles what was actually used');
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'exhausted',
  'an allowance below one hold is exhausted');
select throws_ok($$select atum.reserve_owner_managed_alias('binh-minh')$$, '22023', 'owner_managed_exhausted',
  'an exhausted account cannot start another turn');

-- In-flight calls count against the allowance -------------------------------------

select atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000002', null, 6776 + 7000, '0076 in-flight rehearsal');
select set_config('test.pipelined_turn', (atum.reserve_owner_managed_alias('binh-minh')->>'reservation_id'), true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id = current_setting('test.pipelined_turn')::uuid));
select atum.authorize_owner_managed_provider_call(current_setting('test.pipelined_turn')::uuid,
  '76000000-0000-4000-8000-000000000002', 3);
select atum.authorize_owner_managed_provider_call(current_setting('test.pipelined_turn')::uuid,
  '76000000-0000-4000-8000-000000000002', 3);
select atum.authorize_owner_managed_provider_call(current_setting('test.pipelined_turn')::uuid,
  '76000000-0000-4000-8000-000000000002', 3);
select throws_ok(format('select atum.authorize_owner_managed_provider_call(%L::uuid,%L::uuid,3)',
  current_setting('test.pipelined_turn'), '76000000-0000-4000-8000-000000000002'),
  '22023', 'owner_managed_exhausted', 'calls still in flight are charged their estimate before another is authorized');
select is((select count(*)::integer from atum.owner_managed_provider_attempts
  where reservation_id = current_setting('test.pipelined_turn')::uuid and status = 'authorized'), 3,
  'only the calls the allowance could fund were authorized');
do $$
declare attempt record;
begin
  for attempt in select id from atum.owner_managed_provider_attempts
    where reservation_id = current_setting('test.pipelined_turn')::uuid loop
    perform atum.void_owner_managed_provider_attempt(attempt.id, '0076 in-flight rehearsal cleanup');
  end loop;
end $$;
select atum.finalize_owner_managed_unbilled_reservation(current_setting('test.pipelined_turn')::uuid,
  '76000000-0000-4000-8000-000000000002', '0076 in-flight rehearsal cleanup');

-- Allowance setter guards ------------------------------------------------------------

select is(atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000002', null, 5000, '0076 below used')->>'below_used', 'true',
  'lowering an allowance below what is already used is reported to the operator');
update atum.owner_managed_grants set status = 'revoked' where subject_id = '76000000-0000-4000-8000-000000000002';
select throws_ok($$select atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000002', null, 2000000, '0076 revoked')$$,
  '55000', 'owner_managed_grant_inactive', 'a revoked grant cannot be re-funded by the allowance setter');
update atum.owner_managed_grants set status = 'active' where subject_id = '76000000-0000-4000-8000-000000000002';

-- Per-call size cap --------------------------------------------------------------

select atum.set_owner_managed_grant_allowance(
  '76000000-0000-4000-8000-000000000002', null, 2000000, '0076 refund for cap rehearsal');
select set_config('test.cap_turn', (atum.reserve_owner_managed_alias('binh-minh')->>'reservation_id'), true);
select atum.consume_owner_managed_dispatch_claim((select id from atum.owner_managed_dispatch_claims
  where reservation_id = current_setting('test.cap_turn')::uuid));
select throws_ok(format('select atum.authorize_owner_managed_provider_call(%L::uuid,%L::uuid,400001)',
  current_setting('test.cap_turn'), '76000000-0000-4000-8000-000000000002'),
  '22023', 'owner_managed_provider_limit_exceeded', 'a single oversized request is the only remaining limit');
select is((atum.authorize_owner_managed_provider_call(
  current_setting('test.cap_turn')::uuid, '76000000-0000-4000-8000-000000000002', 400000)->>'max_output_tokens')::integer,
  8192, 'a maximal request is authorized with the full per-call output cap');

select * from finish();
rollback;
