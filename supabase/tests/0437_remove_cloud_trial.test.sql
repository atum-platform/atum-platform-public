begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(21);

select is((select count(*) from atum.cloud_trial_offers where enabled),0::bigint,
  'no cloud trial offer remains enabled');
select ok((select enabled from atum_private.cloud_compute_billing_settings where singleton),
  'compute charging is forced on for wallet-only company funding');
select throws_ok(
  $$update atum_private.cloud_compute_billing_settings set enabled=false where singleton$$,
  '23514',null,'platform-covered compute cannot be re-enabled through the old switch');
select is((select count(*) from cron.job where jobname='atum-cloud-admission-expiry'),0::bigint,
  'the legacy expiry job registration is stopped');
select is((select command from cron.job where jobname='atum-cloud-wallet-admission-expiry'),
  'select atum.cloud_admission_expire(100)','wallet reservation recovery keeps closing finite holds');
select ok(has_function_privilege('service_role','atum.cloud_status(uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_trial_decide(uuid,uuid,text,integer,integer)','EXECUTE')
  and not has_function_privilege('authenticated','atum.cloud_trial_decide(uuid,uuid,text,integer,integer)','EXECUTE')
  and not has_function_privilege('service_role','atum.cloud_trial_decide_pre_0437(uuid,uuid,text,integer,integer)','EXECUTE'),
  'legacy compatibility remains service-only');

select set_config('p437.owner',
  (atum.matrix_resolve_principal('https://wallet-0437.invalid/','owner')->>'principal'),true);
select set_config('p437.agent',atum.matrix_assign_agent(current_setting('p437.owner')::uuid,
  'https://wallet-0437.invalid/','owner-agent','@owner-agent:wallet-0437.invalid')::text,true);
select ledger.grant_promo(current_setting('p437.owner')::uuid,1000000000,
  '0437-starter','0437-starter:'||current_setting('p437.owner'));

set local role service_role;
select is(atum.cloud_entitlement(current_setting('p437.owner')::uuid)->>'effective','paid',
  'a service read sees automatic wallet-backed access without a trial');
select is(atum.cloud_status(current_setting('p437.owner')::uuid)->'trial','null'::jsonb,
  'status advertises no trial card');
select is(atum.cloud_status(current_setting('p437.owner')::uuid)#>>'{funding,wallet,usableForCloud}','true',
  'status says the Proton wallet is usable automatically');
select is(atum.cloud_trial_decide(current_setting('p437.owner')::uuid,gen_random_uuid(),
  'accept',1,1)#>>'{trial,status}','active',
  'an old desktop trial acceptance receives a harmless successful compatibility answer');
reset role;
select is((select count(*) from atum.cloud_trial_requests where owner=current_setting('p437.owner')::uuid),0::bigint,
  'the compatibility answer writes no trial request history');
set local role service_role;
select is(atum.cloud_wallet_funding_set(current_setting('p437.owner')::uuid,gen_random_uuid(),false)
  #>>'{wallet,walletForCloud}','true',
  'an old desktop cannot turn off the automatic wallet path');
reset role;
select is((select count(*) from atum.cloud_funding_requests where owner=current_setting('p437.owner')::uuid),0::bigint,
  'the compatibility funding answer writes no request history');

create temporary table p437_balance on commit drop as
select (ledger._balances(current_setting('p437.owner')::uuid)->>'available')::bigint available;
set local role service_role;
create temporary table p437_reservation on commit drop as
select atum.cloud_admission_reserve(current_setting('p437.owner')::uuid,
  current_setting('p437.agent')::uuid,
  '{"kind":"turn","roomId":"!wallet:0437","eventId":"$wallet"}',
  'turn:0437:wallet',600,60) result;
select is((select (result->>'state')||':'||(result->>'funding') from p437_reservation),
  'reserved:wallet','a new service-role cloud turn reserves the personal wallet');
reset role;
select ok((select r.trial_grant is null and r.wallet_hold is not null and r.compute_funding='wallet'
  from atum.cloud_admission_reservations r
  where r.id=(select (result->>'reservationId')::uuid from p437_reservation)),
  'model and compute share the wallet hold and no trial grant');
select is((select h.amount from ledger.holds h join atum.cloud_admission_reservations r on r.wallet_hold=h.id
  where r.id=(select (result->>'reservationId')::uuid from p437_reservation)),38633202::bigint,
  'the hold is the 600 model ceiling plus 60 seconds of compute at cost');
set local role service_role;
select is(atum.cloud_admission_reserve(current_setting('p437.owner')::uuid,
  current_setting('p437.agent')::uuid,
  '{"kind":"turn","roomId":"!wallet:0437","eventId":"$wallet"}',
  'turn:0437:wallet',600,60)->>'reservationId',
  (select result->>'reservationId' from p437_reservation),
  'the wallet reservation remains idempotent');
reset role;
select is((select count(*) from atum.cloud_trials where owner=current_setting('p437.owner')::uuid),0::bigint,
  'wallet admission writes no trial row');

set local role service_role;
create temporary table p437_settlement on commit drop as
select atum.cloud_admission_settle(
  (select (result->>'reservationId')::uuid from p437_reservation),
  'complete:0437:wallet','[]'::jsonb,10) result;
reset role;
select is((select (result->>'chargedMicroProtons')::bigint from p437_settlement),6438767::bigint,
  'post-migration settlement charges ten measured compute seconds to the wallet');
select is((select l.funding||':'||l.charged_micro_protons||':'||l.covered_micro_protons
  from ledger.usage_lines l join atum.cloud_admission_reservations r
    on l.source_reference='cloud_turn:'||r.id::text
  where r.id=(select (result->>'reservationId')::uuid from p437_reservation)),
  'wallet:6438767:0','the usage line contains no retired trial or included coverage');
select is((ledger._balances(current_setting('p437.owner')::uuid)->>'available')::bigint,
  (select available from p437_balance)-6438767::bigint,'the combined hold settles as exactly one wallet debit');

select * from finish();
rollback;
