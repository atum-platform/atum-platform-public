select (to_regprocedure('atum.cloud_entitlement_pre_0437(uuid)') is not null)::int as trial_retired \gset
\if :trial_retired
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(11);

select set_config('p183.owner',
  (atum.matrix_resolve_principal('https://wallet-0183.invalid/','owner')->>'principal'),true);
select set_config('p183.agent',atum.matrix_assign_agent(current_setting('p183.owner')::uuid,
  'https://wallet-0183.invalid/','owner-agent','@owner-agent:wallet-0183.invalid')::text,true);
select ledger.grant_promo(current_setting('p183.owner')::uuid,1000000000,
  '0183-wallet','0183-wallet:'||current_setting('p183.owner'));
create temporary table p183_reservation on commit drop as
select atum.cloud_admission_reserve(current_setting('p183.owner')::uuid,
  current_setting('p183.agent')::uuid,
  '{"kind":"turn","roomId":"!wallet:0183","eventId":"$expiry"}',
  'turn:0183:expiry',600,60) result;
select is((select (result->>'state')||':'||(result->>'funding') from p183_reservation),
  'reserved:wallet','the expiry path starts from a wallet reservation');
select ok((select r.trial_grant is null and r.wallet_hold is not null and r.compute_funding='wallet'
  from atum.cloud_admission_reservations r
  where r.id=(select (result->>'reservationId')::uuid from p183_reservation)),
  'the reservation carries no retired trial funding');
update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second'
  where id=(select (result->>'reservationId')::uuid from p183_reservation);
select is(atum.cloud_admission_expire(10),1,'the recovery sweep closes the expired reservation');
select is((select state from atum.cloud_admission_reservations
  where id=(select (result->>'reservationId')::uuid from p183_reservation)),'settled',
  'expiry leaves no open hold');
select ok((select settled_model_micro_protons=0 and settled_compute_seconds=60
  from atum.cloud_admission_reservations
  where id=(select (result->>'reservationId')::uuid from p183_reservation)),
  'expiry charges no unallocated model spend and the conservative compute ceiling');
select is((ledger._balances(current_setting('p183.owner')::uuid)->>'available')::bigint,
  1000000000-38632602::bigint,'expiry debits the compute ceiling once');
select is(atum.cloud_admission_expire(10),0,'recovery replay cannot charge twice');
select throws_ok($$select atum.cloud_admission_settle(
  (select (result->>'reservationId')::uuid from p183_reservation),
  'complete:late','[]'::jsonb,60)$$,'P0001','cloud_request_conflict',
  'a late settlement cannot replace the expiry fence');
create temporary table p183_credit on commit drop as
select atum_private.cloud_requeue_credit(
  (select (result->>'reservationId')::uuid from p183_reservation)) result;
select is((select (result->>'creditedMicroProtons')::bigint||':'||(result->>'creditedComputeSeconds')
  from p183_credit),'38632602:60','requeue reverses the full expiry debit and measured seconds');
select ok((ledger._balances(current_setting('p183.owner')::uuid)->>'available')::bigint=1000000000
  and exists(select 1 from ledger.usage_lines l join atum.cloud_admission_reservations r
    on l.source_reference='cloud_turn:'||r.id::text
    where r.id=(select (result->>'reservationId')::uuid from p183_reservation)
      and (ledger._usage_line_json(l)->>'reversal') is not null),
  'requeue restores the wallet and links the reversal');
select is(atum_private.cloud_requeue_credit(
  (select (result->>'reservationId')::uuid from p183_reservation)),
  (select result from p183_credit),'requeue credit replay is idempotent');
select * from finish();
rollback;
\else
-- 0183: a cloud trial past its end answers trial_expired from every entry point, keeps its
-- clock, and answers the same on every later call. Two sessions at once (two checks, and the
-- interleavings at the end itself) are proven with real connections in
-- scripts/test-cloud-contention.py, which pgTAP's single session cannot do.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(27);
\ir ../../scripts/cloud-file-test-fixture.sql

insert into atum.cloud_trial_offers(version, disclosure_version, enabled, model_alias, model_micro_protons, compute_seconds, concurrent_tasks)
  values(183, 1, true, 'default', 3000, 120, 1);

-- One owner per entry point, so each is the first to see the end. The trial starts through a
-- real first admission and is then moved eight days back with its length set to exactly seven
-- days. The start writes starts_at and ends_at from two clock_timestamp() calls, which can
-- differ by a microsecond, so shifting both ends would carry that drift into every assertion
-- below that reads ends_at = starts_at + 7 days (or its millisecond form in status).
create function pg_temp.ended_trial(p_name text) returns uuid language plpgsql as $$
declare v_owner uuid; v_agent uuid; v_first jsonb;
begin
  v_owner := (atum.matrix_resolve_principal('https://trial-expiry.test/', p_name)->>'principal')::uuid;
  v_agent := atum.matrix_assign_agent(v_owner, 'https://trial-expiry.test/', p_name || '-agent', '@' || p_name || '-agent:trial-expiry.test');
  perform atum.cloud_trial_decide(v_owner, gen_random_uuid(), 'accept', 183, 1);
  v_first := atum.cloud_admission_reserve(v_owner, v_agent,
    jsonb_build_object('kind', 'turn', 'roomId', '!first:trial-expiry.test', 'eventId', '$' || p_name), 'turn:first:' || p_name, 600, 60);
  perform atum.cloud_admission_settle((v_first->>'reservationId')::uuid, 'complete:' || p_name, '[]', 10);
  update atum.cloud_trials set starts_at = starts_at - interval '8 days', ends_at = starts_at - interval '8 days' + interval '7 days'
    where owner = v_owner and offer_version = 183 and state = 'active';
  return v_owner;
end $$;
create function pg_temp.refusal(p_sql text) returns text language plpgsql as $$
declare v_state text; v_message text; v_detail text;
begin
  execute p_sql;
  return 'no refusal';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_message = message_text, v_detail = pg_exception_detail;
  return v_state || ' ' || v_message || coalesce(' ' || nullif(v_detail, ''), '');
end $$;

-- Entitlement first.
select set_config('t.a', pg_temp.ended_trial('expiry-a')::text, true);
create temporary table clock_a on commit drop as
  select starts_at, ends_at, extended_by_ms, accepted_at from atum.cloud_trials where owner = current_setting('t.a')::uuid;
create temporary table operations_a on commit drop as
  select count(*) n from ledger.operations where principal = current_setting('t.a')::uuid;
select is(atum.cloud_entitlement(current_setting('t.a')::uuid), '{"effective":"none","reason":"trial_expired"}'::jsonb,
  'entitlement answers trial_expired for a trial past its end, not a check violation');
-- 0235: entitlement is a read. It answers trial_expired for a trial past its end and writes nothing;
-- status and admission record the end (below). Before 0235 (a rollback proof runs this file on both) the
-- first check recorded the end itself.
select is((select state from atum.cloud_trials where owner = current_setting('t.a')::uuid),
  case when to_regprocedure('atum_private.cloud_trial_expire_ended(uuid)') is null then 'expired' else 'active' end,
  'the first check only reads when 0235 is applied: it leaves the ended trial for status or admission to record');
select ok((select t.starts_at = c.starts_at and t.ends_at = c.ends_at and t.extended_by_ms = c.extended_by_ms and t.accepted_at = c.accepted_at
  from atum.cloud_trials t, clock_a c where t.owner = current_setting('t.a')::uuid),
  'the expired trial keeps its start, end, extension and acceptance');
create temporary table recorded_a on commit drop as select updated_at from atum.cloud_trials where owner = current_setting('t.a')::uuid;
select is(atum.cloud_entitlement(current_setting('t.a')::uuid), '{"effective":"none","reason":"trial_expired"}'::jsonb,
  'a second check answers the same');
select is((select updated_at from atum.cloud_trials where owner = current_setting('t.a')::uuid), (select updated_at from recorded_a),
  'a later check reads the expired row without rewriting it');
select is((select count(*) from ledger.operations where principal = current_setting('t.a')::uuid), (select n from operations_a),
  'recording the end moves no money');

-- Status first.
select set_config('t.b', pg_temp.ended_trial('expiry-b')::text, true);
create temporary table status_b on commit drop as select atum.cloud_status(current_setting('t.b')::uuid) s;
select is((select s->'access' from status_b), '{"effective":"none","reason":"trial_expired"}'::jsonb,
  'status reports cloud access ended by the trial');
select is((select s->'trial'->>'status' from status_b), 'expired', 'status reports the offer as expired');
select is((select (s->'trial'->>'endsAt')::bigint - (s->'trial'->>'startsAt')::bigint - (s->'trial'->>'extendedByMs')::bigint from status_b),
  604800000::bigint, 'the expired trial still shows endsAt = startsAt + seven days + extension');
select is((select (s->'trial'->>'startsAt')::bigint from status_b),
  (select floor(extract(epoch from starts_at) * 1000)::bigint from atum.cloud_trials where owner = current_setting('t.b')::uuid),
  'status shows the recorded start of the ended trial');
select is(atum.cloud_status(current_setting('t.b')::uuid) - 'asOf', (select s - 'asOf' from status_b),
  'a second status read answers the same');
insert into atum.cloud_paid_access(owner, paid_through) values(current_setting('t.b')::uuid, clock_timestamp() + interval '30 days');
select is(atum.cloud_status(current_setting('t.b')::uuid)->'access'->>'effective', 'paid',
  'an expired trial never disables paid access');
select is(atum.cloud_status(current_setting('t.b')::uuid)->'trial'->>'status', 'expired',
  'with paid access the offer still reads expired');

-- Admission first, by an owner who has also allowed and funded the wallet.
select set_config('t.c', pg_temp.ended_trial('expiry-c')::text, true);
select set_config('t.c_agent', (select principal::text from atum.matrix_agents where owner = current_setting('t.c')::uuid), true);
create temporary table clock_c on commit drop as
  select starts_at, ends_at, extended_by_ms from atum.cloud_trials where owner = current_setting('t.c')::uuid;
select ledger.grant_promo(current_setting('t.c')::uuid, 5000, 'test-wallet', 'test-wallet:' || current_setting('t.c'));
insert into atum.cloud_wallet_compute_credits(owner, available_seconds) values(current_setting('t.c')::uuid, 600);
select atum.cloud_wallet_funding_set(current_setting('t.c')::uuid, gen_random_uuid(), true);
create temporary table admitted_c on commit drop as select atum.cloud_admission_reserve(
  current_setting('t.c')::uuid,current_setting('t.c_agent')::uuid,
  '{"kind":"turn","roomId":"!late:trial-expiry.test","eventId":"$late"}','turn:late:c',600,60) r;
select is((select (r->>'state')||':'||(r->>'funding') from admitted_c),'reserved:wallet',
  'after the trial, an opted-in wallet is the existing paid-access wire state');
select is(atum.cloud_admission_reserve(current_setting('t.c')::uuid,current_setting('t.c_agent')::uuid,
  '{"kind":"turn","roomId":"!late:trial-expiry.test","eventId":"$late"}','turn:late:c',600,60),
  (select r from admitted_c),'an identical admission replays its reservation');
select is(atum.cloud_admission_reserve(current_setting('t.c')::uuid, current_setting('t.c_agent')::uuid,
  '{"kind":"turn","roomId":"!late:trial-expiry.test","eventId":"$later"}', 'turn:later:c', 600, 60),
  '{"state":"denied","reason":"busy"}'::jsonb,'the one-agent concurrency bound still makes a second turn wait');
select ok((select t.state = 'expired' and t.starts_at = c.starts_at and t.ends_at = c.ends_at and t.extended_by_ms = c.extended_by_ms
    and t.ends_at = t.starts_at + interval '7 days'
  from atum.cloud_trials t, clock_c c where t.owner = current_setting('t.c')::uuid),
  'admission records the end and keeps the clock');
select ok((select count(*)=2 from atum.cloud_admission_reservations where owner=current_setting('t.c')::uuid)
  and (select count(*)=1 from ledger.holds where principal=current_setting('t.c')::uuid and state='open'),
  'the ended trial is not reused; one new wallet reservation and hold are created');
select is((select compute_held from ledger.cloud_trial_grants where owner = current_setting('t.c')::uuid), 0,
  'no trial compute is held after the end');

-- The expired offer is final. Status records the end the entitlement checks above only read.
select atum.cloud_status(current_setting('t.a')::uuid);
select is((select state from atum.cloud_trials where owner = current_setting('t.a')::uuid), 'expired',
  'status records the end that the entitlement checks only read');
select throws_ok($$select atum.cloud_trial_decide(current_setting('t.a')::uuid, gen_random_uuid(), 'accept', 183, 1)$$,
  'P0001', 'cloud_trial_used', 'an expired offer cannot be accepted again');
select throws_ok($$select atum.cloud_trial_decide(current_setting('t.a')::uuid, gen_random_uuid(), 'decline', 183)$$,
  'P0001', 'cloud_trial_used', 'an expired offer cannot be declined');

-- The domain's controller paths read the same entitlement: a funded, trusted, dispatched
-- cloud agent whose trial then ends is refused with the reason, not a database error.
update atum.cloud_trials set starts_at = starts_at - interval '8 days', ends_at = ends_at - interval '8 days'
  where owner = current_setting('f.owner')::uuid and state = 'active';
select ok((select r->'held' = 'false'::jsonb and r->>'reason' in ('trial_expired', 'entitlement_required')
  from (select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001', repeat('c',64), 'lease', current_setting('f.executor')::uuid,
    jsonb_build_object('operation', 'acquire', 'executorId', current_setting('f.executor'), 'protocol', 3, 'readiness',
      jsonb_build_object('runtimeRevision', '64d4840438', 'capabilities', '["browser","files","models","shell"]'::jsonb, 'definitionRevision', 7))) r) lease),
  'a cloud lease after the end is refused for lack of access, not failed');
select is(pg_temp.refusal($$select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001', repeat('c',64), 'invocations',
    current_setting('f.executor')::uuid, jsonb_build_object('operation', 'claim', 'executorId', current_setting('f.executor'), 'roomId', '!files:test',
      'eventId', '$after-end', 'requestHash', repeat('b',64), 'senderDevice', 'OWNER', 'protocol', 3, 'admission', 'automatic',
      'leaseToken', (select r->>'leaseToken' from fl)))$$),
  'P0001 matrix_denied trial_expired', 'a cloud claim after the end is refused as trial_expired');

-- The check gives a clock to exactly the trials that started.
select throws_ok($$update atum.cloud_trials set starts_at = null, ends_at = null where owner = current_setting('t.a')::uuid$$,
  '23514', null, 'an expired trial cannot lose its clock');
select throws_ok($$update atum.cloud_trials set state = 'active', ends_at = null where owner = current_setting('t.a')::uuid$$,
  '23514', null, 'an active trial still needs both ends');
select throws_ok($$update atum.cloud_trials set state = 'declined' where owner = current_setting('t.a')::uuid$$,
  '23514', null, 'a declined offer carries no clock');

select * from finish();
rollback;
\endif
