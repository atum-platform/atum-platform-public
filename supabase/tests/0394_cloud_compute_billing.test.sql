begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select ok((select enabled from atum_private.cloud_compute_billing_settings where singleton),
  'wallet-only compute charging is enabled');
select is((select supplier_micro_usd||'/'||per_units||'/'||markup_bps from ledger.usage_rates
  where revision='cloud_compute@20261102.1'),'188012000/7884000/10000',
  'the published rate is the exact $188.012 monthly cost over 730h and three slots');
select is((select ledger._usage_price(3600,r) from ledger.usage_rates r
  where revision='cloud_compute@20261102.1'),2317956164::bigint,
  'one measured slot-hour costs 2,317.956164 P at cost');

insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,
  model_micro_protons,compute_seconds,concurrent_tasks)
values(394,1,true,'default',5000000000,3600,2);

create function pg_temp.owner(p_name text,p_wallet bigint,p_paid boolean,p_trial boolean) returns jsonb
language plpgsql as $$
declare v_owner uuid;v_agent uuid;v_who jsonb;
begin
  v_owner:=(atum.matrix_resolve_principal('https://compute-0394.invalid/',p_name)->>'principal')::uuid;
  v_agent:=atum.matrix_assign_agent(v_owner,'https://compute-0394.invalid/',p_name||'-agent',
    '@'||p_name||':compute-0394.invalid');
  v_who:=jsonb_build_object('owner',v_owner,'agent',v_agent);
  if p_wallet>0 then perform ledger.grant_promo(v_owner,p_wallet,'0394-wallet','0394-wallet:'||p_name);end if;
  perform atum.cloud_wallet_funding_set(v_owner,gen_random_uuid(),true);
  if p_paid then insert into atum.cloud_paid_access(owner,paid_through)
    values(v_owner,clock_timestamp()+interval '30 days');end if;
  if p_trial then perform atum.cloud_trial_decide(v_owner,gen_random_uuid(),'accept',394,1);end if;
  return v_who;
end $$;
create function pg_temp.reserve(p_who jsonb,p_key text,p_model bigint default 600,p_seconds integer default 60)
returns jsonb language sql as $$
  select atum.cloud_admission_reserve((p_who->>'owner')::uuid,(p_who->>'agent')::uuid,
    jsonb_build_object('kind','turn','roomId','!0394:test','eventId','$'||p_key),
    'turn:'||p_key,p_model,p_seconds)
$$;
create function pg_temp.settle(p_key text,p_seconds integer,p_outcome text default 'answered')
returns jsonb language sql as $$
  select atum_private.cloud_admission_settle_outcome(
    (select id from atum.cloud_admission_reservations where idempotency_key='turn:'||p_key),
    'complete:'||p_key,'[]'::jsonb,p_seconds,p_outcome)
$$;
create function pg_temp.available(p_who jsonb) returns bigint language sql as $$
  select (ledger._balances((p_who->>'owner')::uuid)->>'available')::bigint
$$;

-- Personal wallet: one combined hold, one settle, one exact compute line.
select set_config('p394.personal',pg_temp.owner('personal',1000000000,false,false)::text,true);
select is(atum.cloud_entitlement((current_setting('p394.personal')::jsonb->>'owner')::uuid)->>'effective','paid',
  'wallet opt-in keeps cloud access after the trial/paid-access cliff without adding a wire enum');
create temporary table personal_res on commit drop as
  select pg_temp.reserve(current_setting('p394.personal')::jsonb,'personal') r;
select is((select (r->>'state')||':'||(r->>'funding') from personal_res),'reserved:wallet',
  'personal wallet work reserves through the existing admission seam');
select is((select h.amount from ledger.holds h join atum.cloud_admission_reservations r on r.wallet_hold=h.id
  where r.idempotency_key='turn:personal'),38633202::bigint,
  'the one hold is model ceiling 600 plus the 60-second compute ceiling 38,632,602');
select is((select compute_funding||':'||compute_rate_revision from atum.cloud_admission_reservations
  where idempotency_key='turn:personal'),'wallet:cloud_compute@20261102.1',
  'the admission freezes wallet funding and the published rate revision');
create temporary table personal_settle on commit drop as select pg_temp.settle('personal',10) r;
select is((select (r->>'chargedMicroProtons')::bigint from personal_settle),6438767::bigint,
  'settlement charges exactly the measured ten slot-seconds and zero model spend');
select is((select count(*) from ledger.operations o join atum.cloud_admission_reservations r
  on o.reference=r.wallet_hold::text where r.idempotency_key='turn:personal' and o.kind='settle_usage'),1::bigint,
  'model plus compute closes with one settle_usage operation');
select is((select l.quantity||':'||l.funding||':'||l.charged_micro_protons from ledger.usage_lines l
  join atum.cloud_admission_reservations r on l.source_reference='cloud_turn:'||r.id::text
  where r.idempotency_key='turn:personal'),'10:wallet:6438767','the personal compute line is charged to the personal wallet');
select is(pg_temp.settle('personal',10),(select r from personal_settle),'an exact settlement replay returns the same result');
select is((select count(*) from ledger.usage_lines l join atum.cloud_admission_reservations r
  on l.source_reference='cloud_turn:'||r.id::text where r.idempotency_key='turn:personal'),1::bigint,
  'the replay records exactly one compute line');
select is(pg_temp.available(current_setting('p394.personal')::jsonb),1000000000-6438767::bigint,
  'the replay produces exactly one debit');

-- Retained paid rows and old-client trial acceptance do not bypass the wallet.
select set_config('p394.paid',pg_temp.owner('paid',1000000000,true,false)::text,true);
select pg_temp.reserve(current_setting('p394.paid')::jsonb,'paid');
select is((select r.funding||':'||r.compute_funding||':'||h.amount
  from atum.cloud_admission_reservations r join ledger.holds h on h.id=r.wallet_hold
  where r.idempotency_key='turn:paid'),'wallet:wallet:38633202',
  'a retained paid-access row still creates one combined wallet hold');
select pg_temp.settle('paid',10);
select is((select l.funding||':'||l.charged_micro_protons||':'||l.covered_micro_protons from ledger.usage_lines l
  join atum.cloud_admission_reservations r on l.source_reference='cloud_turn:'||r.id::text
  where r.idempotency_key='turn:paid'),'wallet:6438767:0',
  'retained paid access records do not cover newly admitted compute');
select is(pg_temp.available(current_setting('p394.paid')::jsonb),1000000000-6438767::bigint,
  'the paid-row case produces exactly one wallet debit');

select set_config('p394.legacy',pg_temp.owner('legacy',1000000000,false,true)::text,true);
create temporary table legacy_before on commit drop as
  select pg_temp.available(current_setting('p394.legacy')::jsonb) available;
select pg_temp.reserve(current_setting('p394.legacy')::jsonb,'legacy');
select is((select r.funding||':'||r.compute_funding||':'||h.amount
  from atum.cloud_admission_reservations r join ledger.holds h on h.id=r.wallet_hold
  where r.idempotency_key='turn:legacy'),'wallet:wallet:38633202',
  'old-client acceptance reaches the same combined wallet hold');
select pg_temp.settle('legacy',10);
select is((select l.funding||':'||l.charged_micro_protons||':'||l.covered_micro_protons from ledger.usage_lines l
  join atum.cloud_admission_reservations r on l.source_reference='cloud_turn:'||r.id::text
  where r.idempotency_key='turn:legacy'),'wallet:6438767:0',
  'old-client acceptance creates no new trial-funded compute');
select is(pg_temp.available(current_setting('p394.legacy')::jsonb),
  (select available from legacy_before)-6438767::bigint,
  'the old-client case produces exactly one wallet debit');

-- Company lineage uses the same one-operation settlement shape and only the
-- company accounts. The full public company reserve/settle route remains covered
-- by 0323's pgTAP suite, which the native P3 harness runs on top of this migration.
select set_config('p394.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('p394.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
values(current_setting('p394.company')::uuid,'https://compute-0394.invalid/','P3 company',
  (current_setting('p394.personal')::jsonb->>'owner')::uuid,
  (current_setting('p394.personal')::jsonb->>'owner')::uuid);
select atum.company_funding_credit(current_setting('p394.company')::uuid,1000000000,
  '0394-company',gen_random_uuid());
select set_config('p394.company_hold',(ledger._hold(current_setting('p394.company')::uuid,38633202,
  'usage','0394-company-hold',atum_private.company_ledger_accounts(current_setting('p394.company')::uuid))->>'hold'),true);
select set_config('p394.company_res',gen_random_uuid()::text,true);
insert into atum.cloud_admission_reservations(id,owner,agent,subject,idempotency_key,fingerprint,funding,
  wallet_hold,ceiling_micro_protons,compute_seconds,expires_at,compute_funding,
  company_funding_reservation,company_task,compute_billing_version,compute_rate_revision,
  compute_ceiling_micro_protons)
values(current_setting('p394.company_res')::uuid,current_setting('p394.company')::uuid,
  (current_setting('p394.personal')::jsonb->>'agent')::uuid,'{"kind":"company_ai"}',
  'company-ai:0394-line',repeat('a',64),'company_wallet',current_setting('p394.company_hold')::uuid,
  600,60,clock_timestamp()+interval '60 seconds','wallet',gen_random_uuid(),gen_random_uuid(),1,
  'cloud_compute@20261102.1',38632602);
create temporary table company_settle on commit drop as select ledger.settle_usage(
  current_setting('p394.company_hold')::uuid,6438767,'0394-company-settle') r;
select atum_private.cloud_compute_record((select r from atum.cloud_admission_reservations r
  where id=current_setting('p394.company_res')::uuid),10,
  (select (r->>'operation')::uuid from company_settle),(select r from company_settle));
select is((select payer_kind||':'||payer::text||':'||charged_micro_protons from ledger.usage_lines
  where source_reference='cloud_turn:'||current_setting('p394.company_res')),
  'company:'||current_setting('p394.company')||':6438767',
  'company compute is charged only to the company wallet');
select is(pg_temp.available(current_setting('p394.personal')::jsonb),1000000000-6438767::bigint,
  'company compute never falls back to the member personal wallet');

-- A platform failure inside the deadline reports zero billable seconds and writes no line.
select set_config('p394.fault',pg_temp.owner('fault',1000000000,false,false)::text,true);
select pg_temp.reserve(current_setting('p394.fault')::jsonb,'fault');
select pg_temp.settle('fault',0,'failed');
select is((select count(*) from ledger.usage_lines l join atum.cloud_admission_reservations r
  on l.source_reference='cloud_turn:'||r.id::text where r.idempotency_key='turn:fault'),0::bigint,
  'platform-fault seconds are excluded rather than billed');
select is(pg_temp.available(current_setting('p394.fault')::jsonb),1000000000::bigint,
  'the platform failure moves no wallet money');

-- An expiry fence charges conservatively, then the existing requeue credit reverses
-- the combined debit once and records the seconds to exclude from the reserve report.
select set_config('p394.requeue',pg_temp.owner('requeue',1000000000,false,false)::text,true);
select pg_temp.reserve(current_setting('p394.requeue')::jsonb,'requeue');
update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second'
  where idempotency_key='turn:requeue';
select ok(atum_private.cloud_admission_expire_one((select id from atum.cloud_admission_reservations
  where idempotency_key='turn:requeue')),'the expiry fence closes the spent reservation');
select is(pg_temp.available(current_setting('p394.requeue')::jsonb),1000000000-38632602::bigint,
  'the fence charged the full 60-second compute ceiling once');
create temporary table requeue_credit on commit drop as select atum_private.cloud_requeue_credit(
  (select id from atum.cloud_admission_reservations where idempotency_key='turn:requeue')) r;
select is((select (r->>'creditedMicroProtons')::bigint||':'||(r->>'creditedComputeSeconds') from requeue_credit),
  '38632602:60','the requeue credits the full combined compute debit and all platform-fault seconds');
select is(pg_temp.available(current_setting('p394.requeue')::jsonb),1000000000::bigint,
  'the requeue restores the wallet exactly');
select ok((select (ledger._usage_line_json(l)->>'reversal') is not null from ledger.usage_lines l
  join atum.cloud_admission_reservations r on l.source_reference='cloud_turn:'||r.id::text
  where r.idempotency_key='turn:requeue'),'the compute line points at the reversal instead of counting as live spend');
select is(atum_private.cloud_requeue_credit((select id from atum.cloud_admission_reservations
  where idempotency_key='turn:requeue')),(select r from requeue_credit),
  'requeue credit replay is idempotent');

-- Zero balance is the admission refusal/suspension seam.
select set_config('p394.zero',pg_temp.owner('zero',0,false,false)::text,true);
select is(pg_temp.reserve(current_setting('p394.zero')::jsonb,'zero'),
  '{"state":"denied","reason":"budget_exhausted"}'::jsonb,
  'zero balance refuses the combined hold with the existing budget_exhausted result');

-- The retired kill switch cannot recreate platform-funded compute.
select throws_ok(
  $$update atum_private.cloud_compute_billing_settings
    set enabled=false,updated_at=clock_timestamp() where singleton$$,
  '23514',null,'the wallet-only constraint rejects disabling compute charging');
select ok((select enabled from atum_private.cloud_compute_billing_settings where singleton),
  'a rejected switch mutation leaves wallet charging enabled');

select * from finish();
rollback;
