select (to_regprocedure('atum.cloud_entitlement_pre_0437(uuid)') is not null)::int as trial_retired \gset
\if :trial_retired
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(15);

select has_function('atum','cloud_admission_reserve',array['uuid','uuid','jsonb','text','bigint','integer'],
  'wallet admission keeps the frozen DA signature');
select has_function('atum','cloud_admission_settle',array['uuid','text','jsonb','integer'],
  'wallet settlement keeps the frozen DA signature');
select ok(has_function_privilege('service_role',
    'atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)','EXECUTE')
  and has_function_privilege('service_role',
    'atum.cloud_admission_settle(uuid,text,jsonb,integer)','EXECUTE')
  and not has_function_privilege('authenticated',
    'atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)','EXECUTE'),
  'the service boundary for moving cloud money is unchanged');

select set_config('p158.owner',
  (atum.matrix_resolve_principal('https://wallet-0158.invalid/','owner')->>'principal'),true);
select set_config('p158.agent',atum.matrix_assign_agent(current_setting('p158.owner')::uuid,
  'https://wallet-0158.invalid/','owner-agent','@owner-agent:wallet-0158.invalid')::text,true);
select ledger.grant_promo(current_setting('p158.owner')::uuid,1000000000,
  '0158-wallet','0158-wallet:'||current_setting('p158.owner'));
create temporary table p158_reservation on commit drop as
select atum.cloud_admission_reserve(current_setting('p158.owner')::uuid,
  current_setting('p158.agent')::uuid,
  '{"kind":"turn","roomId":"!wallet:0158","eventId":"$wallet"}',
  'turn:0158:wallet',600,60) result;
select is((select (result->>'state')||':'||(result->>'funding')||':'||(result->>'firstAdmission')
  from p158_reservation),'reserved:wallet:false','wallet admission never starts a trial');
select ok((select r.wallet_hold is not null and r.trial_grant is null
    and r.compute_funding='wallet' and h.amount=38633202
  from atum.cloud_admission_reservations r join ledger.holds h on h.id=r.wallet_hold
  where r.id=(select (result->>'reservationId')::uuid from p158_reservation)),
  'one finite hold contains the model and compute ceilings');
select is((select count(*)::text||':'||(select count(*) from ledger.cloud_trial_grants)::text
  from atum.cloud_trials where owner=current_setting('p158.owner')::uuid),'0:0',
  'wallet admission creates no trial or trial grant');
select is(atum.cloud_admission_reserve(current_setting('p158.owner')::uuid,
  current_setting('p158.agent')::uuid,
  '{"kind":"turn","roomId":"!wallet:0158","eventId":"$wallet"}',
  'turn:0158:wallet',600,60)->>'reservationId',
  (select result->>'reservationId' from p158_reservation),'an identical admission replays');
select throws_ok($$select atum.cloud_admission_reserve(current_setting('p158.owner')::uuid,
  current_setting('p158.agent')::uuid,
  '{"kind":"turn","roomId":"!wallet:0158","eventId":"$wallet"}',
  'turn:0158:wallet',601,60)$$,'P0001','cloud_request_conflict',
  'a changed admission cannot create a second hold');
select set_config('p158.reservation',(select result->>'reservationId' from p158_reservation),true);
select is(atum.cloud_admission_model_reserve(current_setting('p158.reservation')::uuid,
  'model:0158','default',400)->>'state','reserved','model spend remains bounded inside the task hold');
select throws_ok($$select atum.cloud_admission_charge(current_setting('p158.reservation')::uuid,
  'model:0158',401)$$,'P0001','cloud_invalid','a receipt cannot exceed its model reservation');
select is(atum.cloud_admission_charge(current_setting('p158.reservation')::uuid,
  'model:0158',250)->>'chargedMicroProtons','250','the immutable model receipt is recorded');
create temporary table p158_settlement on commit drop as
select atum.cloud_admission_settle(current_setting('p158.reservation')::uuid,'complete:0158',
  '[{"requestKey":"model:0158","chargedMicroProtons":250}]'::jsonb,30) result;
select is((select (result->>'state')||':'||(result->>'funding') from p158_settlement),
  'settled:wallet','settlement closes the same wallet reservation');
select is((select (result->>'chargedMicroProtons')::bigint from p158_settlement),
  250+(select ledger._usage_price(30,r) from ledger.usage_rates r
    where revision='cloud_compute@20261102.1'),
  'settlement combines model receipts with measured compute');
select is(atum.cloud_admission_settle(current_setting('p158.reservation')::uuid,'complete:0158',
  '[{"requestKey":"model:0158","chargedMicroProtons":250}]'::jsonb,30),
  (select result from p158_settlement),'settlement replay returns the original result');
select ok((select count(*)=1 from ledger.operations o join atum.cloud_admission_reservations r
    on o.reference=r.wallet_hold::text where r.id=current_setting('p158.reservation')::uuid
      and o.kind='settle_usage')
  and (select count(*)=1 from ledger.usage_lines
    where source_reference='cloud_turn:'||current_setting('p158.reservation')),
  'replay leaves one wallet settlement and one compute line');
select * from finish();
rollback;
\else
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(49);

select has_function('atum', 'cloud_entitlement', array['uuid'], 'cloud entitlement is a service authority');
select has_function('atum', 'cloud_admission_reserve', array['uuid','uuid','jsonb','text','bigint','integer'], 'admission has the frozen DA signature');
select has_function('atum', 'cloud_admission_model_reserve', array['uuid','text','text','bigint'], 'gateway model reservation has the frozen signature');
select has_function('atum', 'cloud_admission_charge', array['uuid','text','bigint'], 'gateway receipt charge has the frozen signature');
select has_function('atum', 'cloud_admission_settle', array['uuid','text','jsonb','integer'], 'DA settlement has the frozen signature');
select has_function('atum', 'cloud_status', array['uuid'], 'status projects durable CM funding without an agent roster');
select ok(has_function_privilege('service_role','atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_admission_settle(uuid,text,jsonb,integer)','EXECUTE')
  and has_function_privilege('ledger_service','atum.cloud_admission_model_reserve(uuid,text,text,bigint)','EXECUTE')
  and has_function_privilege('ledger_service','atum.cloud_admission_charge(uuid,text,bigint)','EXECUTE')
  and not has_function_privilege('authenticated','atum.cloud_admission_reserve(uuid,uuid,jsonb,text,bigint,integer)','EXECUTE'),
  'only the service and gateway roles may move cloud funding');

insert into atum.cloud_trial_offers(version, disclosure_version, enabled, model_alias, model_micro_protons, compute_seconds, concurrent_tasks)
  values(1, 7, true, 'default', 1000, 120, 1);
select set_config('test.owner', (atum.matrix_resolve_principal('https://cloud.test/', 'owner')->>'principal'), true);
select set_config('test.agent', atum.matrix_assign_agent(current_setting('test.owner')::uuid, 'https://cloud.test/', 'agent-owner', '@agent-owner:cloud.test')::text, true);
select set_config('test.request', '15800000-0000-4000-8000-000000000001', true);
select is(atum.cloud_trial_decide(current_setting('test.owner')::uuid, current_setting('test.request')::uuid, 'accept', 1, 7)->'trial'->>'status',
  'preparing', 'accepting is preparing and does not start the trial');
select is((select count(*) from ledger.cloud_trial_grants where owner=current_setting('test.owner')::uuid), 0::bigint,
  'accepting did not mint a tagged grant');
select is(atum.cloud_status(current_setting('test.owner')::uuid)->'funding'->'trialModel', 'null'::jsonb,
  'preparing has no grant or trial balance to present as funded');

-- DA calls reserve inside its durable dispatch transaction.  If that transaction later
-- fails, neither the clock nor a tagged grant survives its rollback.
savepoint failed_dispatch;
select atum.cloud_admission_reserve(current_setting('test.owner')::uuid, current_setting('test.agent')::uuid,
  '{"kind":"turn","roomId":"!rollback:cloud.test","eventId":"$rollback"}', 'turn:rollback:' || current_setting('test.agent'), 600, 60);
rollback to savepoint failed_dispatch;
select is((select state from atum.cloud_trials where owner=current_setting('test.owner')::uuid and offer_version=1), 'preparing',
  'a failed DA dispatch rolls back the first-admission clock');
select is((select count(*) from ledger.cloud_trial_grants where owner=current_setting('test.owner')::uuid), 0::bigint,
  'a failed DA dispatch rolls back the tagged grant');

create temporary table first_reservation on commit drop as
  select atum.cloud_admission_reserve(current_setting('test.owner')::uuid, current_setting('test.agent')::uuid,
    '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$event"}', 'turn:room:event:' || current_setting('test.agent'), 600, 60) result;
select is((select result->>'state' from first_reservation), 'reserved', 'first dispatch reserves a trial budget');
select is((select (result->>'firstAdmission')::boolean from first_reservation), true, 'only this reservation starts the trial');
select is((select state from atum.cloud_trials where owner=current_setting('test.owner')::uuid and offer_version=1), 'active',
  'first reservation atomically activates the trial');
select is((select count(*) from ledger.cloud_trial_grants where owner=current_setting('test.owner')::uuid), 1::bigint,
  'first reservation minted exactly one tagged grant');
select is(atum.cloud_status(current_setting('test.owner')::uuid)->'funding'->'trialModel'->>'grantedMicroProtons', '1000',
  'status exposes the tagged grant rather than the ordinary wallet balance');
select is((select count(*) from ledger.operations where principal=current_setting('test.owner')::uuid and kind='grant_promo'
  and idempotency_key like 'starter:%'), 0::bigint, 'trial funding does not relabel or mint ordinary starter promo');
select is(atum.cloud_admission_reserve(current_setting('test.owner')::uuid, current_setting('test.agent')::uuid,
  '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$event"}', 'turn:room:event:' || current_setting('test.agent'), 600, 60)->>'reservationId',
  (select result->>'reservationId' from first_reservation), 'an identical dispatch replay returns the same reservation');
select throws_ok($$select atum.cloud_admission_reserve(current_setting('test.owner')::uuid, current_setting('test.agent')::uuid,
  '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$event"}', 'turn:room:event:' || current_setting('test.agent'), 601, 60)$$,
  'P0001', 'cloud_request_conflict', 'a changed idempotency body never creates a second hold');
select throws_ok($$select atum.cloud_admission_reserve('15800000-0000-4000-8000-000000000099', current_setting('test.agent')::uuid,
  '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$event"}', 'turn:room:event:' || current_setting('test.agent'), 600, 60)$$,
  'P0001', 'cloud_request_conflict', 'a changed owner under the dispatch key conflicts before funding');
select throws_ok($$select atum.cloud_admission_reserve(current_setting('test.owner')::uuid, current_setting('test.agent')::uuid,
  '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$other"}', 'turn:room:event:' || current_setting('test.agent'), 600, 60)$$,
  'P0001', 'cloud_request_conflict', 'a changed structured subject under the dispatch key conflicts');

select set_config('test.reservation', (select result->>'reservationId' from first_reservation), true);
select is(atum.cloud_admission_model_reserve(current_setting('test.reservation')::uuid, 'model:1', 'default', 400)->>'state', 'reserved',
  'gateway allocates a bounded model call inside the task reservation');
select throws_ok($$select atum.cloud_admission_charge(current_setting('test.reservation')::uuid, 'model:1', 401)$$,
  'P0001', 'cloud_invalid', 'a receipt can never exceed its model sub-reservation');
select is(atum.cloud_admission_charge(current_setting('test.reservation')::uuid, 'model:1', 250)->>'chargedMicroProtons', '250',
  'gateway stores an immutable actual receipt');
select is(atum.cloud_admission_model_reserve(current_setting('test.reservation')::uuid, 'model:unknown', 'default', 100)->>'state', 'reserved',
  'an uncertain upstream request has a finite retained allocation');
select is(atum.cloud_admission_charge(current_setting('test.reservation')::uuid, 'model:unknown', 100)->>'chargedMicroProtons', '100',
  'the conservative maximum is recorded before task settlement when usage is unknown');
select is(atum.cloud_admission_settle(current_setting('test.reservation')::uuid, 'complete:1',
  '[{"requestKey":"model:1","chargedMicroProtons":250},{"requestKey":"model:unknown","chargedMicroProtons":100}]', 30)->>'releasedMicroProtons', '250',
  'settlement charges the receipt and releases the unspent model budget');
select is((select compute_used from ledger.cloud_trial_grants where owner=current_setting('test.owner')::uuid), 30,
  'settlement consumes only measured compute and releases its remainder');
select throws_ok($$select atum.cloud_admission_settle(current_setting('test.reservation')::uuid, 'other-complete',
  '[{"requestKey":"model:1","chargedMicroProtons":250},{"requestKey":"model:unknown","chargedMicroProtons":100}]', 30)$$,
  'P0001', 'cloud_request_conflict', 'a changed settlement key cannot produce a second settlement');

-- Exhausting the tagged source never silently uses ordinary wallet funds.  Only a
-- persisted opt-in plus a separate existing-ledger hold enables the wallet path.
select is(atum.cloud_admission_reserve(current_setting('test.owner')::uuid, current_setting('test.agent')::uuid,
  '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$denied"}', 'turn:denied:' || current_setting('test.agent'), 800, 30)->>'reason',
  'budget_exhausted', 'an exhausted trial without opt-in does not fall through to wallet');
select is(atum.cloud_admission_reserve(current_setting('test.owner')::uuid, current_setting('test.agent')::uuid,
  '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$denied"}', 'turn:denied:' || current_setting('test.agent'), 800, 30),
  '{"state":"denied","reason":"budget_exhausted"}'::jsonb, 'an unchanged denied admission replays its original denial');
select throws_ok($$select atum.cloud_admission_reserve(current_setting('test.owner')::uuid, current_setting('test.agent')::uuid,
  '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$denied"}', 'turn:denied:' || current_setting('test.agent'), 800, 31)$$,
  'P0001', 'cloud_request_conflict', 'a changed compute amount cannot alter a stored denial');
select ledger.grant_promo(current_setting('test.owner')::uuid, 1000, 'test-wallet', 'test-wallet:' || current_setting('test.owner'));
insert into atum.cloud_wallet_compute_credits(owner, available_seconds) values(current_setting('test.owner')::uuid, 60);
select atum.cloud_wallet_funding_set(current_setting('test.owner')::uuid, '15800000-0000-4000-8000-000000000002', true);
create temporary table wallet_reservation on commit drop as select atum.cloud_admission_reserve(current_setting('test.owner')::uuid,
  current_setting('test.agent')::uuid, '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$wallet"}',
  'turn:wallet:' || current_setting('test.agent'), 800, 30) result;
select is((select result->>'funding' from wallet_reservation), 'wallet', 'only persisted opt-in permits the wallet funding path');
select ok((select wallet_hold is not null from atum.cloud_admission_reservations where id=(select (result->>'reservationId')::uuid from wallet_reservation))
  and exists(select 1 from ledger.holds where id=(select wallet_hold from atum.cloud_admission_reservations where id=(select (result->>'reservationId')::uuid from wallet_reservation))),
  'wallet funding is an existing ledger hold, not a second cloud wallet');
create temporary table concurrent_agent_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.owner')::uuid, '15800000-0000-4000-8000-000000000004', 'Concurrent Agent') r;
select set_config('test.agent2', (select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '15800000-0000-4000-8000-000000000004', 'https://cloud.test/', 'agent-owner-two',
  '@' || (r->>'username') || ':cloud.test')->'agent'->>'principal' from concurrent_agent_begin), true);
-- 0215: the measured concurrency bound counts per agent; money is bounded by the full holds.
select is(atum.cloud_admission_reserve(current_setting('test.owner')::uuid, current_setting('test.agent2')::uuid,
  '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$concurrent"}', 'turn:concurrent:' || current_setting('test.agent2'), 100, 10)->>'state',
  'reserved', 'a second agent is admitted while the first agent''s admission is open');
select is(atum.cloud_admission_model_reserve((select (result->>'reservationId')::uuid from wallet_reservation), 'model:expiry', 'default', 200)->>'state', 'reserved',
  'an allocated model call has a finite ceiling before recovery');
update atum.cloud_admission_reservations set expires_at = clock_timestamp() - interval '1 second'
  where id = (select (result->>'reservationId')::uuid from wallet_reservation);
select is(atum.cloud_admission_expire(10), 1, 'the service-only recovery sweep closes one expired reservation');
select is((select state from atum.cloud_admission_reservations where id=(select (result->>'reservationId')::uuid from wallet_reservation)), 'settled',
  'expiry settles rather than leaving money or compute held forever');
select is((select settled_model_micro_protons from atum.cloud_admission_reservations where id=(select (result->>'reservationId')::uuid from wallet_reservation)), 200::bigint,
  'expiry conservatively charges the ceiling of an allocated call with no receipt');
select is((select settled_compute_seconds from atum.cloud_admission_reservations where id=(select (result->>'reservationId')::uuid from wallet_reservation)), 30,
  'expiry consumes the task''s full reserved compute amount');
select is((select charged from ledger.holds where id=(select wallet_hold from atum.cloud_admission_reservations where id=(select (result->>'reservationId')::uuid from wallet_reservation))), 200::bigint,
  'expiry settles the existing wallet hold once and does not take a second hold');
select is(atum.cloud_admission_expire(10), 0, 'the expired settlement is a durable replay and cannot charge twice');
select is(atum.cloud_admission_charge((select (result->>'reservationId')::uuid from wallet_reservation), 'model:expiry', 1)->>'reason', 'reservation_closed',
  'a late gateway receipt cannot change conservative expiry accounting');
select is(atum.cloud_admission_model_reserve((select (result->>'reservationId')::uuid from wallet_reservation), 'model:late', 'default', 1)->>'reason', 'reservation_closed',
  'a late gateway allocation is refused after expiry settlement');
select throws_ok($$select atum.cloud_admission_settle((select (result->>'reservationId')::uuid from wallet_reservation), 'complete:late',
  '[{"requestKey":"model:expiry","chargedMicroProtons":200}]', 30)$$,
  'P0001', 'cloud_request_conflict', 'a late DA settlement with a different key cannot replace expiry settlement');
select set_config('test.refused_owner', (atum.matrix_resolve_principal('https://cloud.test/', 'refused-owner')->>'principal'), true);
select set_config('test.refused_agent', atum.matrix_assign_agent(current_setting('test.refused_owner')::uuid, 'https://cloud.test/', 'refused-agent', '@refused-agent:cloud.test')::text, true);
select atum.cloud_trial_decide(current_setting('test.refused_owner')::uuid, '15800000-0000-4000-8000-000000000003', 'accept', 1, 7);
select is(atum.cloud_admission_reserve(current_setting('test.refused_owner')::uuid, current_setting('test.refused_agent')::uuid,
  '{"kind":"turn","roomId":"!room:cloud.test","eventId":"$refused"}', 'turn:refused:' || current_setting('test.refused_agent'), 1001, 30)->>'reason',
  'budget_exhausted', 'a refused first admission returns the frozen financial denial');
select is((select state from atum.cloud_trials where owner=current_setting('test.refused_owner')::uuid and offer_version=1), 'preparing',
  'a refused first admission does not start the trial clock or grant');
insert into atum.principals(id, kind) values('15800000-0000-4000-8000-000000000088', 'human');
insert into atum.cloud_paid_access(owner, paid_through) values('15800000-0000-4000-8000-000000000088', clock_timestamp() - interval '1 second');
select is(atum.cloud_entitlement('15800000-0000-4000-8000-000000000088')->>'reason', 'paid_lapsed',
  'a lapsed paid hosting record is never treated as active or free funding');

select * from finish();
rollback;
\endif
