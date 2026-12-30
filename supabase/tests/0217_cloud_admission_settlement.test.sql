begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(34);
create function pg_temp.compute_cost(n integer) returns bigint language sql as $$
 select ledger._usage_price(n,r) from ledger.usage_rates r where revision='cloud_compute@20261102.1'
$$;

select has_function('atum', 'cloud_admission_settle', array['uuid','text','jsonb','integer'],
  'P1b keeps the frozen settlement signature');

insert into atum.cloud_trial_offers(version, disclosure_version, enabled, model_alias, model_micro_protons, compute_seconds, concurrent_tasks)
  values(217, 7, true, 'default', 2000, 120, 1);
select set_config('test.p1b_owner', (atum.matrix_resolve_principal('https://p1b.cloud.test/', 'owner')->>'principal'), true);
select set_config('test.p1b_agent', atum.matrix_assign_agent(current_setting('test.p1b_owner')::uuid,
  'https://p1b.cloud.test/', 'agent-owner', '@agent-owner:p1b.cloud.test')::text, true);
select atum.cloud_trial_decide(current_setting('test.p1b_owner')::uuid,
  '21700000-0000-4000-8000-000000000001', 'accept', 217, 7);

create temporary table p1b_cut on commit drop as
  select atum.cloud_admission_reserve(current_setting('test.p1b_owner')::uuid,
    current_setting('test.p1b_agent')::uuid,
    '{"kind":"turn","roomId":"!cut:p1b.cloud.test","eventId":"$cut"}',
    'turn:p1b:cut:' || current_setting('test.p1b_agent'), 600, 60) result;
select is((select result->>'state' from p1b_cut), 'reserved',
  'the review turn reserves one bounded task');
select set_config('test.p1b_cut_reservation', (select result->>'reservationId' from p1b_cut), true);
select is(atum.cloud_admission_model_reserve(current_setting('test.p1b_cut_reservation')::uuid,
  'model:billed', 'default', 200)->>'state', 'reserved', 'one model call has a finite sub-reservation');
select is(atum.cloud_admission_charge(current_setting('test.p1b_cut_reservation')::uuid,
  'model:billed', 100)->>'chargedMicroProtons', '100', 'a completed call keeps its measured charge');
select is(atum.cloud_admission_model_reserve(current_setting('test.p1b_cut_reservation')::uuid,
  'model:inflight', 'default', 400)->>'state', 'reserved', 'the still-running review holds its full ceiling');

create temporary table p1b_cut_settlement on commit drop as
  select atum.cloud_admission_settle(current_setting('test.p1b_cut_reservation')::uuid, 'complete:p1b:cut',
    '[{"requestKey":"model:billed","chargedMicroProtons":100},{"requestKey":"model:inflight","chargedMicroProtons":null}]', 30) result;
select is((select result->>'state' from p1b_cut_settlement), 'settled',
  'a commit with an in-flight unbilled call settles instead of conflicting');
select is((select (result->>'chargedMicroProtons')::bigint from p1b_cut_settlement), 500+pg_temp.compute_cost(30),
  'settlement books the completed receipt plus the cut call ceiling');
select is((select (result->>'releasedMicroProtons')::bigint from p1b_cut_settlement), 100+pg_temp.compute_cost(60)-pg_temp.compute_cost(30),
  'settlement releases only the task hold left after the conservative charge');
select is((select charged_micro_protons from atum.cloud_admission_model_calls
  where reservation=current_setting('test.p1b_cut_reservation')::uuid and request_key='model:inflight'), 400::bigint,
  'the in-flight call is durably closed at its own held ceiling');
select ok((select sum(charged_micro_protons) <= max(r.ceiling_micro_protons)
  from atum.cloud_admission_model_calls c join atum.cloud_admission_reservations r on r.id=c.reservation
  where c.reservation=current_setting('test.p1b_cut_reservation')::uuid),
  'the total charge never exceeds the reservation ceiling');
select is((select settled_compute_seconds from atum.cloud_admission_reservations where id=current_setting('test.p1b_cut_reservation')::uuid), 30,
  'P1b leaves measured compute settlement unchanged');
select is(atum.cloud_admission_charge(current_setting('test.p1b_cut_reservation')::uuid,
  'model:inflight', 1)->>'reason', 'reservation_closed',
  'a later provider callback is refused with the expected closed code');
select is(atum.cloud_admission_settle(current_setting('test.p1b_cut_reservation')::uuid, 'complete:p1b:cut',
  '[{"requestKey":"model:billed","chargedMicroProtons":100},{"requestKey":"model:inflight","chargedMicroProtons":400}]', 30),
  (select result from p1b_cut_settlement),
  'a retry built from the post-close rows replays the canonical settlement');
select is(atum.cloud_admission_settle(current_setting('test.p1b_cut_reservation')::uuid, 'complete:p1b:cut',
  '[{"requestKey":"model:billed","chargedMicroProtons":100},{"requestKey":"model:inflight","chargedMicroProtons":null}]', 30),
  (select result from p1b_cut_settlement),
  'the exact pre-close request body also replays after its null is durably closed');
select throws_ok($$select atum.cloud_admission_settle(current_setting('test.p1b_cut_reservation')::uuid, 'complete:p1b:cut',
  '[{"requestKey":"model:billed","chargedMicroProtons":100},{"requestKey":"model:inflight","chargedMicroProtons":399}]', 30)$$,
  'P0001', 'cloud_request_conflict', 'a noncanonical receipt cannot replay the close');

create temporary table p1b_billed on commit drop as
  select atum.cloud_admission_reserve(current_setting('test.p1b_owner')::uuid,
    current_setting('test.p1b_agent')::uuid,
    '{"kind":"turn","roomId":"!billed:p1b.cloud.test","eventId":"$billed"}',
    'turn:p1b:billed:' || current_setting('test.p1b_agent'), 500, 40) result;
select is((select result->>'state' from p1b_billed), 'reserved',
  'a later fully billed turn reserves normally');
select set_config('test.p1b_billed_reservation', (select result->>'reservationId' from p1b_billed), true);
select is(atum.cloud_admission_model_reserve(current_setting('test.p1b_billed_reservation')::uuid,
  'model:complete', 'default', 500)->>'state', 'reserved', 'the fully billed call is allocated normally');
select is(atum.cloud_admission_charge(current_setting('test.p1b_billed_reservation')::uuid,
  'model:complete', 125)->>'chargedMicroProtons', '125', 'the fully billed call records its actual receipt');
create temporary table p1b_billed_settlement on commit drop as
  select atum.cloud_admission_settle(current_setting('test.p1b_billed_reservation')::uuid, 'complete:p1b:billed',
    '[{"requestKey":"model:complete","chargedMicroProtons":125}]', 20) result;
select is((select (result->>'chargedMicroProtons')::bigint from p1b_billed_settlement), 125+pg_temp.compute_cost(20),
  'a fully billed commit keeps its actual model charge unchanged');
select is((select (result->>'releasedMicroProtons')::bigint from p1b_billed_settlement), 375+pg_temp.compute_cost(40)-pg_temp.compute_cost(20),
  'a fully billed commit releases the same unused amount as before P1b');
select is((select charged_micro_protons from atum.cloud_admission_model_calls
  where reservation=current_setting('test.p1b_billed_reservation')::uuid and request_key='model:complete'), 125::bigint,
  'settlement never overwrites an existing actual receipt');
select is((select sum(settled_model_micro_protons)::bigint from atum.cloud_admission_reservations
  where owner=current_setting('test.p1b_owner')::uuid),625::bigint,
  'model receipts total the conservative cut plus the measured call');

create temporary table p1b_expired on commit drop as
  select atum.cloud_admission_reserve(current_setting('test.p1b_owner')::uuid,
    current_setting('test.p1b_agent')::uuid,
    '{"kind":"turn","roomId":"!expired:p1b.cloud.test","eventId":"$expired"}',
    'turn:p1b:expired:' || current_setting('test.p1b_agent'), 300, 20) result;
select is((select result->>'state' from p1b_expired), 'reserved',
  'the expiry regression starts from an open bounded reservation');
select set_config('test.p1b_expired_reservation', (select result->>'reservationId' from p1b_expired), true);
select is(atum.cloud_admission_model_reserve(current_setting('test.p1b_expired_reservation')::uuid,
  'model:expired', 'default', 200)->>'state', 'reserved', 'the expiring turn has an unbilled model call');
update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second'
  where id=current_setting('test.p1b_expired_reservation')::uuid;
create temporary table p1b_expired_settlement on commit drop as
  select atum.cloud_admission_settle(current_setting('test.p1b_expired_reservation')::uuid,
    'complete:p1b:expired', '[]', 0) result;
select is((select (result->>'chargedMicroProtons')::bigint from p1b_expired_settlement), 200+pg_temp.compute_cost(20),
  'expiry wins over a stale receipt snapshot and conservatively closes the call');
select is((select result->>'computeSeconds' from p1b_expired_settlement), '20',
  'expiry still consumes the task compute ceiling instead of the stale completion value');

create temporary table p1b_invalid on commit drop as
  select atum.cloud_admission_reserve(current_setting('test.p1b_owner')::uuid,
    current_setting('test.p1b_agent')::uuid,
    '{"kind":"turn","roomId":"!invalid:p1b.cloud.test","eventId":"$invalid"}',
    'turn:p1b:invalid:' || current_setting('test.p1b_agent'), 200, 10) result;
select is((select result->>'state' from p1b_invalid), 'reserved',
  'the error-precedence regression starts from an open reservation');
select set_config('test.p1b_invalid_reservation', (select result->>'reservationId' from p1b_invalid), true);
select is(atum.cloud_admission_model_reserve(current_setting('test.p1b_invalid_reservation')::uuid,
  'model:invalid', 'default', 100)->>'state', 'reserved', 'the invalid-settlement probe has a receipt to mismatch');
select throws_ok($$select atum.cloud_admission_settle(current_setting('test.p1b_invalid_reservation')::uuid,
  'complete:p1b:invalid', '[]', 11)$$,
  'P0001', 'cloud_invalid', 'an excessive compute claim keeps its pre-0217 error precedence');

select set_config('test.p1b_wallet_owner',
  (atum.matrix_resolve_principal('https://p1b-wallet.cloud.test/', 'owner')->>'principal'), true);
select set_config('test.p1b_wallet_agent', atum.matrix_assign_agent(current_setting('test.p1b_wallet_owner')::uuid,
  'https://p1b-wallet.cloud.test/', 'agent-owner', '@agent-owner:p1b-wallet.cloud.test')::text, true);
insert into atum.cloud_paid_access(owner, paid_through)
  values(current_setting('test.p1b_wallet_owner')::uuid, clock_timestamp()+interval '30 days');
select ledger.grant_promo(current_setting('test.p1b_wallet_owner')::uuid, 1000000000,
  'p1b-wallet', 'p1b-wallet:' || current_setting('test.p1b_wallet_owner'));
insert into atum.cloud_wallet_compute_credits(owner, available_seconds)
  values(current_setting('test.p1b_wallet_owner')::uuid, 120);
select atum.cloud_wallet_funding_set(current_setting('test.p1b_wallet_owner')::uuid,
  '21700000-0000-4000-8000-000000000002', true);
create temporary table p1b_wallet on commit drop as
  select atum.cloud_admission_reserve(current_setting('test.p1b_wallet_owner')::uuid,
    current_setting('test.p1b_wallet_agent')::uuid,
    '{"kind":"turn","roomId":"!wallet:p1b-wallet.cloud.test","eventId":"$wallet"}',
    'turn:p1b:wallet:' || current_setting('test.p1b_wallet_agent'), 600, 60) result;
select is((select (result->>'state') || ':' || (result->>'funding') from p1b_wallet), 'reserved:wallet',
  'a separate wallet opens a real wallet-backed reservation');
select set_config('test.p1b_wallet_reservation', (select result->>'reservationId' from p1b_wallet), true);
select is(atum.cloud_admission_model_reserve(current_setting('test.p1b_wallet_reservation')::uuid,
  'model:wallet-inflight', 'default', 400)->>'state', 'reserved', 'the wallet-backed call holds a finite ceiling');
create temporary table p1b_wallet_settlement on commit drop as
  select atum.cloud_admission_settle(current_setting('test.p1b_wallet_reservation')::uuid,
    'complete:p1b:wallet', '[{"requestKey":"model:wallet-inflight","chargedMicroProtons":null}]', 30) result;
select is((select (result->>'chargedMicroProtons')::bigint from p1b_wallet_settlement), 400+pg_temp.compute_cost(30),
  'wallet settlement closes the unbilled call at the same held ceiling');
select is((select charged from ledger.holds where id=(select wallet_hold from atum.cloud_admission_reservations
  where id=current_setting('test.p1b_wallet_reservation')::uuid)), 400+pg_temp.compute_cost(30),
  'the existing wallet hold is settled once at the conservative amount');
select is((select charged_micro_protons from atum.cloud_admission_model_calls
  where reservation=current_setting('test.p1b_wallet_reservation')::uuid and request_key='model:wallet-inflight'), 400::bigint,
  'the wallet-funded call records the same immutable closure as the first wallet path');

select * from finish();
rollback;
