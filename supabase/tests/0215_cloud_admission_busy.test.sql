-- 0215: a cloud admission blocked only by the owner's other running work answers busy (a wait,
-- never stored) instead of budget_exhausted, and its task bound counts per agent. The trial stays
-- first, money already charged is never a wait, and a schedule's busy run waits inside its
-- catch-up window instead of being dropped.
-- Two sessions at once (two agents' admissions serializing on the owner) are proven with real
-- connections in scripts/test-cloud-contention.py, which pgTAP's single session cannot do.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
-- Leave exactly two combined holds available, so contention has a real wallet boundary.
select ledger.hold(current_setting('f.owner')::uuid,
 (ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint+38633202-77326404,
 'usage','busy-fixture-outside-budget');

create function pg_temp.refusal(p_sql text) returns text language plpgsql as $$
declare v_state text; v_message text; v_detail text;
begin
  execute p_sql;
  return 'no refusal';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_message = message_text, v_detail = pg_exception_detail;
  return v_state || ' ' || v_message || coalesce(' ' || nullif(v_detail, ''), '');
end $$;
-- One turn operation through the controller's own entry point, as the Shell calls it.
create function pg_temp.turn(p_executor uuid, p_lease text, p_operation text, p_event text, p_extra jsonb default '{}') returns jsonb
language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001', repeat('c',64), 'invocations', p_executor,
    jsonb_build_object('operation', p_operation, 'executorId', p_executor, 'roomId', '!files:test', 'eventId', p_event,
      'requestHash', repeat('a',64), 'senderDevice', 'OWNER', 'protocol', 3, 'admission', 'automatic', 'leaseToken', p_lease) || p_extra)
$$;
create function pg_temp.complete(p_executor uuid, p_lease text, p_event text, p_invocation text) returns jsonb language sql as $$
  select pg_temp.turn(p_executor, p_lease, 'complete', p_event, jsonb_build_object('invocationId', p_invocation, 'outcome', 'answered',
    'usage', jsonb_build_object('computeSeconds', 1)))
$$;
create function pg_temp.trial_held() returns bigint language sql as $$
  select coalesce(sum(h.amount),0)::bigint from ledger.holds h
    join atum.cloud_admission_reservations r on r.wallet_hold=h.id
    where r.owner=current_setting('f.owner')::uuid and r.state='open'
$$;

-- ── The fixture's agent (A) is answering: its one turn holds a reservation. ───────────
select is((select count(*) from atum.cloud_admission_reservations where owner = current_setting('f.owner')::uuid and state = 'open'),
  1::bigint, 'the fixture''s turn holds one open reservation');

-- A's next message while that turn runs: the agent's own work is in the way, not money.
create temporary table a2_claim on commit drop as
  select pg_temp.turn(current_setting('f.executor')::uuid, (select r->>'leaseToken' from fl), 'claim', '$second') r;
select is((select r->>'state' from a2_claim), 'claimed', 'the agent''s next message is claimed');
select is(pg_temp.refusal(format('select pg_temp.turn(%L, %L, %L, %L, %L)', current_setting('f.executor'), (select r->>'leaseToken' from fl),
    'dispatch', '$second', jsonb_build_object('invocationId', (select r->>'invocationId' from a2_claim)))),
  'P0001 matrix_denied busy', 'its dispatch is refused as busy, not budget_exhausted');
select is((select state from atum.matrix_invocations where event = '$second'), 'claimed',
  'the refused dispatch rolled back: the message stays claimed, ready to dispatch again');
select is((select count(*) from atum.cloud_admission_reservations where idempotency_key like 'turn:!files:test:$second:%'), 0::bigint,
  'busy reserves nothing');
select is((select count(*) from atum.cloud_admission_denials where idempotency_key like 'turn:!files:test:$second:%'), 0::bigint,
  'busy is not stored as a denial');
select is(pg_temp.trial_held(), 38633202::bigint, 'busy adds no wallet hold beyond the running turn');

-- ── A second agent (B) of the same owner answers while A's turn runs. ─────────────────
create function pg_temp.second_agent(p_owner uuid, p_request uuid, p_issuer text, p_name text) returns uuid language plpgsql as $$
declare v_begin jsonb;
begin
  v_begin := atum.matrix_agent_create_begin(p_owner, p_request, p_name);
  return (atum.matrix_agent_create_finish(p_owner, p_request, p_issuer, p_name, '@' || (v_begin->>'username') || ':busy.test')->'agent'->>'principal')::uuid;
end $$;
select set_config('t.b', pg_temp.second_agent(current_setting('f.owner')::uuid, '21500000-0000-4000-8000-000000000001',
  'https://authority.test/', 'second-agent')::text, true);
create temporary table be on commit drop as select atum.cloud_enrollment_create(current_setting('f.owner')::uuid, jsonb_build_object(
  'requestId', gen_random_uuid(), 'kind', 'cloud', 'agentPrincipal', current_setting('t.b'), 'ownerDevice', 'OWNER', 'disclosureVersion', 1)) r;
select set_config('t.b_executor', (select r->'enrollment'->>'executorId' from be), true);
create temporary table bs on commit drop as select atum.cloud_controller_session_begin('16100000-0000-4000-8000-000000000001',
  current_setting('t.b_executor')::uuid, repeat('c',64), 'create') r;
select atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001', current_setting('t.b_executor')::uuid, repeat('c',64),
  (select (r->>'operationId')::uuid from bs), 'SecondSession', clock_timestamp() + interval '30 minutes');
select atum.cloud_enrollment_handoff(current_setting('f.owner')::uuid, (select (r->'enrollment'->>'enrollmentId')::uuid from be), 'OWNER');
select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001', current_setting('t.b_executor')::uuid,
  '{"report":"trusted","crossSigned":true,"backupReadable":true}');
select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid, current_setting('t.b')::uuid, 'cloud', 'local');
create temporary table bl on commit drop as select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001', repeat('c',64), 'lease',
  current_setting('t.b_executor')::uuid, jsonb_build_object('operation', 'acquire', 'executorId', current_setting('t.b_executor'), 'protocol', 3,
    'readiness', jsonb_build_object('runtimeRevision', '64d4840438', 'capabilities', '["browser","files","models","shell"]'::jsonb, 'definitionRevision', 7))) r;
select is((select r->>'held' from bl), 'true', 'the second agent''s cloud executor holds its own lease');
create temporary table b_claim on commit drop as
  select pg_temp.turn(current_setting('t.b_executor')::uuid, (select r->>'leaseToken' from bl), 'claim', '$b-turn') r;
create temporary table b_dispatch on commit drop as
  select pg_temp.turn(current_setting('t.b_executor')::uuid, (select r->>'leaseToken' from bl), 'dispatch', '$b-turn',
    jsonb_build_object('invocationId', (select r->>'invocationId' from b_claim))) r;
select is((select r->>'state' from b_dispatch), 'dispatched',
  'a second agent''s turn dispatches while the first agent''s turn runs: the bound counts per agent');
select ok((select r->'budget'->>'funding' = 'wallet' and (r->'budget'->>'ceilingMicroProtons')::bigint = 600 from b_dispatch),
  'it is funded by its own full combined wallet hold');
select is(pg_temp.trial_held(), (select sum(ceiling_micro_protons+compute_ceiling_micro_protons)::bigint from atum.cloud_admission_reservations where owner=current_setting('f.owner')::uuid and state='open'), 'two turns at once hold two full ceilings: money is bounded by holds, not by a count');

-- ── A's first turn ends. Its next message now waits on B's held compute, not on money. ─
select pg_temp.complete(current_setting('f.executor')::uuid, (select r->>'leaseToken' from fl), '$files', current_setting('f.invocation'));
select cmp_ok((ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint,'<',38633202::bigint,
 'the remaining wallet cannot fund another combined hold until B closes');
select is(pg_temp.refusal(format('select pg_temp.turn(%L, %L, %L, %L, %L)', current_setting('f.executor'), (select r->>'leaseToken' from fl),
    'dispatch', '$second', jsonb_build_object('invocationId', (select r->>'invocationId' from a2_claim)))),
  'P0001 matrix_denied busy', 'funds held by another agent''s running turn make the admission wait, not unfunded');
select is((select count(*) from atum.cloud_admission_denials where idempotency_key like 'turn:!files:test:$second:%'), 0::bigint,
  'that wait is not stored either');

-- ── B's turn ends: the same message, under the same key, now dispatches. ──────────────
select pg_temp.complete(current_setting('t.b_executor')::uuid, (select r->>'leaseToken' from bl), '$b-turn', (select r->>'invocationId' from b_claim));
create temporary table a2_dispatch on commit drop as
  select pg_temp.turn(current_setting('f.executor')::uuid, (select r->>'leaseToken' from fl), 'dispatch', '$second',
    jsonb_build_object('invocationId', (select r->>'invocationId' from a2_claim))) r;
select is((select r->>'state' from a2_dispatch), 'dispatched', 'after waiting, the retried dispatch is admitted under the same key');
select is((select count(*) from atum.cloud_admission_reservations where idempotency_key like 'turn:!files:test:$second:%' and state = 'open'), 1::bigint,
  'exactly one reservation for that message');

-- ── A schedule due during its agent's own turn waits inside its catch-up window, then runs. ─
create function pg_temp.occ(p_executor uuid, p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001', repeat('c',64), p_executor,
    jsonb_build_object('executorId', p_executor, 'protocol', 3) || p_input) $$;
create function pg_temp.occ_claim(p_executor uuid, p_lease text, p_schedule text, p_window integer) returns jsonb language sql as $$
  select pg_temp.occ(p_executor, jsonb_build_object('operation', 'claim', 'leaseToken', p_lease, 'scheduleId', p_schedule,
    'occurrenceAt', floor(extract(epoch from clock_timestamp()) * 1000)::bigint - 500, 'definitionDigest', repeat('9',64),
    'catchupWindowMs', p_window, 'roomId', '!cron:test')) $$;
create function pg_temp.occ_dispatch(p_executor uuid, p_lease text, p_occurrence text) returns jsonb language sql as $$
  select pg_temp.occ(p_executor, jsonb_build_object('operation', 'dispatch', 'leaseToken', p_lease, 'occurrenceId', p_occurrence)) $$;
create temporary table a_occ_claim on commit drop as
  select pg_temp.occ_claim(current_setting('f.executor')::uuid, (select r->>'leaseToken' from fl), 'hourly', 1800000) r;
select is(pg_temp.refusal(format('select pg_temp.occ_dispatch(%L, %L, %L)', current_setting('f.executor'), (select r->>'leaseToken' from fl),
    (select r->>'occurrenceId' from a_occ_claim))),
  'P0001 matrix_denied busy', 'a schedule due while its agent''s turn runs waits as busy: no skip is committed');
select is((select state from atum_private.cloud_occurrences where id = (select (r->>'occurrenceId')::uuid from a_occ_claim)) || ':' ||
    (select count(*) from atum.cloud_admission_reservations where idempotency_key = 'occurrence:' || (select r->>'occurrenceId' from a_occ_claim)) || ':' ||
    (select count(*) from atum.cloud_admission_denials where idempotency_key = 'occurrence:' || (select r->>'occurrenceId' from a_occ_claim)),
  'claimed:0:0', 'it stays claimed, reserves nothing and stores nothing');
-- The wait outlasts the claim's 120 s; then the agent's turn ends.
update atum_private.cloud_occurrences set expires_at = clock_timestamp() - interval '1 second'
  where id = (select (r->>'occurrenceId')::uuid from a_occ_claim);
select pg_temp.complete(current_setting('f.executor')::uuid, (select r->>'leaseToken' from fl), '$second', (select r->>'invocationId' from a2_claim));
create temporary table a_occ on commit drop as
  select pg_temp.occ_dispatch(current_setting('f.executor')::uuid, (select r->>'leaseToken' from fl), (select r->>'occurrenceId' from a_occ_claim)) r;
select is((select r->>'state' || ':' || (r->'budget'->>'funding') from a_occ), 'dispatched:wallet',
  'the same term then dispatches its own claim inside the catch-up window, though the claim''s 120 s have passed');
select is((select count(*) from atum.cloud_admission_reservations where idempotency_key = 'occurrence:' || (select r->>'occurrenceId' from a_occ_claim)),
  1::bigint, 'exactly one reservation for that run');
select pg_temp.occ(current_setting('f.executor')::uuid, jsonb_build_object('operation', 'complete', 'occurrenceId', (select r->>'occurrenceId' from a_occ_claim),
  'outcome', 'answered', 'usage', jsonb_build_object('computeSeconds', 1)));
-- Past its catch-up window, an expired claim is missed, never run late.
create temporary table a_late_claim on commit drop as
  select pg_temp.occ_claim(current_setting('f.executor')::uuid, (select r->>'leaseToken' from fl), 'quarterly', 120000) r;
update atum_private.cloud_occurrences set occurrence_at_ms = occurrence_at_ms - 200000, expires_at = clock_timestamp() - interval '1 second'
  where id = (select (r->>'occurrenceId')::uuid from a_late_claim);
select is(pg_temp.occ_dispatch(current_setting('f.executor')::uuid, (select r->>'leaseToken' from fl), (select r->>'occurrenceId' from a_late_claim))->>'skipReason',
  'missed', 'a claim that expired past its catch-up window is recorded missed at dispatch');
select is((select count(*) from atum.cloud_admission_reservations where idempotency_key = 'occurrence:' || (select r->>'occurrenceId' from a_late_claim)),
  0::bigint, 'a missed run reserves nothing');

-- ── A schedule with no money behind it is still unfunded, and that answer is stored. ──
select ledger.hold(current_setting('f.owner')::uuid,
 (ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint,'usage','schedule-exhaustion');
update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons = 5000;
create temporary table b_occ_claim on commit drop as select pg_temp.occ(current_setting('t.b_executor')::uuid, jsonb_build_object('operation', 'claim',
  'leaseToken', (select r->>'leaseToken' from bl), 'scheduleId', 'morning', 'occurrenceAt', floor(extract(epoch from clock_timestamp()) * 1000)::bigint - 500,
  'definitionDigest', repeat('9',64), 'catchupWindowMs', 1800000, 'roomId', '!cron:test')) r;
create temporary table b_occ on commit drop as select pg_temp.occ(current_setting('t.b_executor')::uuid, jsonb_build_object('operation', 'dispatch',
  'leaseToken', (select r->>'leaseToken' from bl), 'occurrenceId', (select r->>'occurrenceId' from b_occ_claim))) r;
select is((select r->>'state' || ':' || (r->>'skipReason') from b_occ), 'skipped:unfunded',
  'a schedule no release could fund (ceiling above the whole trial) is a committed unfunded skip');
select is((select result from atum.cloud_admission_denials where idempotency_key = 'occurrence:' || (select r->>'occurrenceId' from b_occ)),
  '{"state":"denied","reason":"budget_exhausted"}'::jsonb, 'a real funding denial is still stored under the occurrence''s key');
update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons = 600;

-- Direct wallet contention, including already charged money and per-agent bounds.
create function pg_temp.wallet_owner(p_name text,p_amount bigint) returns jsonb language plpgsql as $$
declare o uuid; x uuid; y uuid;
begin
 o:=(atum.matrix_resolve_principal('https://busy.test/',p_name)->>'principal')::uuid;
 x:=atum.matrix_assign_agent(o,'https://busy.test/',p_name||'-x','@'||p_name||'-x:busy.test');
 y:=pg_temp.second_agent(o,gen_random_uuid(),'https://busy.test/',p_name||'-y');
 perform ledger.grant_promo(o,p_amount,'busy-wallet',p_name);
 return jsonb_build_object('owner',o,'x',x,'y',y);
end $$;
create function pg_temp.reserve(w jsonb,a text,k text,c bigint) returns jsonb language sql as $$
 select atum.cloud_admission_reserve((w->>'owner')::uuid,(w->>a)::uuid,
 jsonb_build_object('kind','turn','roomId','!busy:test','eventId','$'||k),'turn:'||k,c,60)
$$;
select set_config('t.wallet',pg_temp.wallet_owner('wallet-owner',38633602)::text,true);
create temporary table wx as select pg_temp.reserve(current_setting('t.wallet')::jsonb,'x','wx',600) r;
select is((select r->>'funding' from wx),'wallet','first agent uses a combined wallet hold');
select is(pg_temp.reserve(current_setting('t.wallet')::jsonb,'y','wy',600),
 '{"state":"denied","reason":"busy"}'::jsonb,'another agent waits on releasable wallet money');
select is(pg_temp.reserve(current_setting('t.wallet')::jsonb,'y','too-big',1100),
 '{"state":"denied","reason":"budget_exhausted"}'::jsonb,'a hold no release could fund is exhausted');
select is((select count(*) from atum.cloud_admission_denials where idempotency_key in ('turn:wy','turn:too-big')),1::bigint,
 'only exhaustion is stored; busy remains retryable');
select is(pg_temp.reserve(current_setting('t.wallet')::jsonb,'x','wx2',100),
 '{"state":"denied","reason":"busy"}'::jsonb,'per-agent concurrency stays bounded');
select is(atum.cloud_admission_model_reserve((select (r->>'reservationId')::uuid from wx),'model:busy','default',500)->>'state',
 'reserved','model spend reserves inside the same hold');
select is(atum.cloud_admission_charge((select (r->>'reservationId')::uuid from wx),'model:busy',500)->>'state',
 'charged','model receipt records money that cannot come back');
select is(pg_temp.reserve(current_setting('t.wallet')::jsonb,'y','wy500',500),
 '{"state":"denied","reason":"busy"}'::jsonb,'uncharged hold plus free money can fund 500 after release');
select is(pg_temp.reserve(current_setting('t.wallet')::jsonb,'y','wy600',600),
 '{"state":"denied","reason":"budget_exhausted"}'::jsonb,'charged money is excluded from releasable funds');
select is(atum.cloud_admission_settle((select (r->>'reservationId')::uuid from wx),'complete:wx',
 '[{"requestKey":"model:busy","chargedMicroProtons":500}]',0)->>'state','settled','first hold closes');
select is(pg_temp.reserve(current_setting('t.wallet')::jsonb,'y','wy500',500)->>'state','reserved',
 'the waiting key is admitted after the hold closes');
select is((select count(*) from ledger.check_invariants() where not ok),0::bigint,'ledger invariants hold');
select * from finish();
rollback;
